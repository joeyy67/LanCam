import Foundation
import Network

final class StreamClient {
    enum Target {
        case endpoint(NWEndpoint, label: String)
        case hostPort(host: String, port: UInt16)

        var label: String {
            switch self {
            case .endpoint(_, let label): return label
            case .hostPort(let h, let p): return "\(h):\(p)"
            }
        }
    }

    var onStateChanged: ((ConnectionState) -> Void)?
    var onPongReceived: ((PongStatsPayload, Double) -> Void)?
    var onTxMetrics: ((Double, Double, Double) -> Void)? // videoMbps, audioKbps, fps
    var onKeyframeRequested: (() -> Void)?

    private static let maxIncomingPayload = 1_048_576

    private let queue = DispatchQueue(label: "io.lancam.stream", qos: .userInteractive)
    private var connection: NWConnection?
    private var pingTimer: DispatchSourceTimer?
    private var currentTarget: Target?
    private var shouldReconnect = false
    private var isConnected = false
    private var generation: UInt64 = 0

    private let lock = NSLock()
    private var inFlightVideo = 0
    private var videoSeq: UInt32 = 0
    private var audioSeq: UInt32 = 0
    private var pingSeq: UInt32 = 0
    private var startMicros: UInt64 = LanCamProtocol.monotonicMicros()

    // Rolling 1s TX stats + smoothed display EMA
    private var statsWinStart: UInt64 = LanCamProtocol.monotonicMicros()
    private var winVideoBytes: UInt64 = 0
    private var winAudioBytes: UInt64 = 0
    private var winVideoFrames: UInt64 = 0
    private var localDroppedFrames: UInt64 = 0
    private var emaVideoMbps: Double = 0.0
    private var emaAudioKbps: Double = 0.0
    private var emaFps: Double = 0.0

    private var pendingHello: HelloConfigPayload?

    func connect(target: Target, hello: HelloConfigPayload?) {
        queue.async { [weak self] in
            guard let self else { return }
            self.shouldReconnect = true
            self.currentTarget = target
            self.pendingHello = hello
            self.openConnection(target: target)
        }
    }

    func disconnect() {
        queue.async { [weak self] in
            guard let self else { return }
            self.shouldReconnect = false
            self.teardownConnection()
            self.onStateChanged?(.disconnected)
        }
    }

    func updateHello(_ hello: HelloConfigPayload) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingHello = hello
            self.lock.lock()
            let conn = self.isConnected ? self.connection : nil
            self.lock.unlock()
            if let conn {
                self.sendHello(hello, over: conn)
            }
        }
    }

    /// Returns false if backpressure dropped the frame before encoding/sending.
    func canAcceptVideoFrame() -> Bool {
        lock.lock()
        let ok = isConnected && inFlightVideo < 2
        if isConnected && !ok {
            localDroppedFrames += 1
        }
        lock.unlock()
        return ok
    }

    func sendVideoFrame(_ data: Data, isKeyframe: Bool, isHEVC: Bool) {
        lock.lock()
        guard isConnected, let conn = connection else {
            lock.unlock()
            return
        }
        if inFlightVideo >= 2 && !isKeyframe {
            localDroppedFrames += 1
            lock.unlock()
            return
        }
        inFlightVideo += 1
        videoSeq &+= 1
        let seq = videoSeq
        let tsMs = currentTimestampMsLocked()
        lock.unlock()

        var flags: UInt8 = 0
        if isKeyframe { flags |= LanCamFlags.videoKeyframe }
        if isHEVC { flags |= LanCamFlags.videoHEVC }

        let packet = LanCamProtocol.buildPacket(
            type: .videoFrame,
            flags: flags,
            seq: seq,
            timestampMs: tsMs,
            payload: data
        )

        conn.send(content: packet, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            self.lock.lock()
            if self.connection === conn {
                self.inFlightVideo = max(0, self.inFlightVideo - 1)
                if err == nil {
                    self.winVideoBytes += UInt64(packet.count)
                    self.winVideoFrames += 1
                    self.maybeFlushTxMetricsLocked()
                }
            }
            self.lock.unlock()
        })
    }

    func sendAudioFrame(_ data: Data, isPCM: Bool, isStereo: Bool) {
        lock.lock()
        guard isConnected, let conn = connection else {
            lock.unlock()
            return
        }
        audioSeq &+= 1
        let seq = audioSeq
        let tsMs = currentTimestampMsLocked()
        lock.unlock()

        var flags: UInt8 = 0
        if isPCM { flags |= LanCamFlags.audioPCMS16LE }
        if isStereo { flags |= LanCamFlags.audioStereo }

        let packet = LanCamProtocol.buildPacket(
            type: .audioFrame,
            flags: flags,
            seq: seq,
            timestampMs: tsMs,
            payload: data
        )

        conn.send(content: packet, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            if err == nil {
                self.lock.lock()
                if self.connection === conn {
                    self.winAudioBytes += UInt64(packet.count)
                    self.maybeFlushTxMetricsLocked()
                }
                self.lock.unlock()
            }
        })
    }

    // MARK: - Private

    private func isCurrentConnection(_ conn: NWConnection) -> Bool {
        lock.lock()
        let match = (self.connection === conn)
        lock.unlock()
        return match
    }

    private func openConnection(target: Target) {
        teardownConnection()
        generation &+= 1
        onStateChanged?(.connecting(target.label))

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 5
        tcpOptions.keepaliveInterval = 2
        tcpOptions.keepaliveCount = 3
        tcpOptions.connectionTimeout = 5

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.serviceClass = .interactiveVideo

        let conn: NWConnection
        switch target {
        case .endpoint(let ep, _):
            conn = NWConnection(to: ep, using: params)
        case .hostPort(let host, let port):
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                onStateChanged?(.error("Bad port"))
                return
            }
            conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        }

        lock.lock()
        connection = conn
        inFlightVideo = 0
        startMicros = LanCamProtocol.monotonicMicros()
        statsWinStart = startMicros
        winVideoBytes = 0
        winAudioBytes = 0
        winVideoFrames = 0
        lock.unlock()

        conn.stateUpdateHandler = { [weak self] state in
            guard let self, self.isCurrentConnection(conn) else { return }
            switch state {
            case .ready:
                self.lock.lock()
                self.isConnected = true
                self.lock.unlock()
                self.onStateChanged?(.connected(target.label))
                if let hello = self.pendingHello {
                    self.sendHello(hello, over: conn)
                }
                self.onKeyframeRequested?()
                self.startPingTimer()
                self.receiveNextHeader(conn: conn)

            case .waiting(let err):
                self.onStateChanged?(.connecting("\(target.label) (\(err.localizedDescription))"))

            case .failed(let err):
                self.handleDisconnect(errorText: err.localizedDescription, from: conn)

            case .cancelled:
                break

            default:
                break
            }
        }

        conn.start(queue: queue)
    }

    private func teardownConnection() {
        generation &+= 1
        pingTimer?.cancel()
        pingTimer = nil

        lock.lock()
        isConnected = false
        inFlightVideo = 0
        emaVideoMbps = 0.0
        emaAudioKbps = 0.0
        emaFps = 0.0
        let old = connection
        connection = nil
        lock.unlock()

        old?.stateUpdateHandler = nil
        old?.cancel()
    }

    private func handleDisconnect(errorText: String, from conn: NWConnection) {
        guard isCurrentConnection(conn) else { return }
        teardownConnection()
        let gen = generation
        if shouldReconnect, let target = currentTarget {
            onStateChanged?(.connecting("Reconnecting…"))
            queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self, self.shouldReconnect, self.generation == gen else { return }
                self.openConnection(target: target)
            }
        } else {
            onStateChanged?(.error(errorText))
        }
    }

    private func sendHello(_ hello: HelloConfigPayload, over conn: NWConnection) {
        guard let json = try? JSONEncoder().encode(hello) else { return }
        let pkt = LanCamProtocol.buildPacket(
            type: .helloConfig,
            flags: 0,
            seq: 0,
            timestampMs: 0,
            payload: json
        )
        conn.send(content: pkt, completion: .contentProcessed { _ in })
    }

    private func startPingTimer() {
        pingTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.3, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            self?.sendPing()
        }
        timer.resume()
        pingTimer = timer
    }

    private func sendPing() {
        lock.lock()
        guard isConnected, let conn = connection else {
            lock.unlock()
            return
        }
        pingSeq &+= 1
        let seq = pingSeq
        let tsMs = currentTimestampMsLocked()
        lock.unlock()

        var nowBE = LanCamProtocol.monotonicMicros().bigEndian
        let payload = Data(bytes: &nowBE, count: 8)
        let pkt = LanCamProtocol.buildPacket(type: .ping, flags: 0, seq: seq, timestampMs: tsMs, payload: payload)
        conn.send(content: pkt, completion: .contentProcessed { _ in })
    }

    private func receiveNextHeader(conn: NWConnection) {
        conn.receive(minimumIncompleteLength: LanCamProtocol.headerSize,
                     maximumLength: LanCamProtocol.headerSize) { [weak self] data, _, isComplete, err in
            guard let self, self.isCurrentConnection(conn) else { return }
            if err != nil || isComplete {
                self.handleDisconnect(errorText: err?.localizedDescription ?? "Closed", from: conn)
                return
            }
            guard let data, let hdr = LanCamProtocol.parseHeader(data) else {
                self.handleDisconnect(errorText: "Bad frame", from: conn)
                return
            }
            let plen = Int(hdr.payloadLen)
            if plen == 0 {
                self.receiveNextHeader(conn: conn)
                return
            }
            guard plen <= Self.maxIncomingPayload else {
                self.handleDisconnect(errorText: "Oversized frame", from: conn)
                return
            }
            conn.receive(minimumIncompleteLength: plen, maximumLength: plen) { [weak self] body, _, done, err2 in
                guard let self, self.isCurrentConnection(conn) else { return }
                if err2 != nil || done {
                    self.handleDisconnect(errorText: err2?.localizedDescription ?? "Closed", from: conn)
                    return
                }
                if let body, hdr.type == .pongStats {
                    if let pong = try? JSONDecoder().decode(PongStatsPayload.self, from: body) {
                        let nowUs = LanCamProtocol.monotonicMicros()
                        let rttMs = nowUs >= pong.t_send_us ? Double(nowUs - pong.t_send_us) / 1000.0 : 0.0
                        self.onPongReceived?(pong, rttMs)
                    }
                } else if hdr.type == .keyframeReq {
                    self.onKeyframeRequested?()
                }
                self.receiveNextHeader(conn: conn)
            }
        }
    }

    private func currentTimestampMsLocked() -> UInt32 {
        let elapsedUs = LanCamProtocol.monotonicMicros() &- startMicros
        return UInt32((elapsedUs / 1_000) & 0xFFFF_FFFF)
    }

    private func maybeFlushTxMetricsLocked() {
        let now = LanCamProtocol.monotonicMicros()
        let elapsedSec = Double(now &- statsWinStart) / 1_000_000.0
        guard elapsedSec >= 1.0 else { return }

        let rawMbps = (Double(winVideoBytes) * 8.0) / (elapsedSec * 1_000_000.0)
        let rawKbps = (Double(winAudioBytes) * 8.0) / (elapsedSec * 1_000.0)
        let rawFps = Double(winVideoFrames) / elapsedSec

        emaVideoMbps = emaVideoMbps <= 0.01 ? rawMbps : (emaVideoMbps * 0.65 + rawMbps * 0.35)
        emaAudioKbps = emaAudioKbps <= 0.01 ? rawKbps : (emaAudioKbps * 0.65 + rawKbps * 0.35)
        emaFps = emaFps <= 0.1 ? rawFps : (emaFps * 0.70 + rawFps * 0.30)

        let vMbps = emaVideoMbps
        let aKbps = emaAudioKbps
        let fps = emaFps

        statsWinStart = now
        winVideoBytes = 0
        winAudioBytes = 0
        winVideoFrames = 0

        let cb = onTxMetrics
        DispatchQueue.main.async {
            cb?(vMbps, aKbps, fps)
        }
    }
}
