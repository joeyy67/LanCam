import AudioToolbox
import CoreMedia
import Foundation

/// High-bitrate hardware AudioToolbox AAC-LC (128/192/256/320 kbps) + Lossless 48 kHz PCM encoder.
final class AudioEncoder {
    var onEncodedAudio: ((Data, Bool, Bool) -> Void)? // (payload, isPCM, isStereo)
    var onAudioLevel: ((Float) -> Void)?               // dBFS (-60 .. 0)

    private static let noMoreDataStatus: OSStatus = 0x6E6F_6461 // 'noda'

    private var isPCMMode: Bool = false
    private var targetBitrateBps: UInt32 = 256_000
    private var gain: Float = 1.0
    private var converter: AudioConverterRef?
    private var configuredRate: Double = 0
    private var configuredChannels: UInt32 = 0
    private var configuredBitrate: UInt32 = 0

    // Accumulation buffer of interleaved Int16 PCM samples
    private var pcmRing: [Int16] = []
    private var encodeScratch: [Int16] = []
    private var aacOutBuf = [UInt8](repeating: 0, count: 4096)

    private let lock = NSLock()
    private var lastLevelReportUs: UInt64 = 0

    deinit {
        invalidate()
    }

    func configure(isPCM: Bool, bitrateKbps: Int, gain: Double) {
        lock.lock()
        let clampedBps = UInt32(max(128, min(320, bitrateKbps)) * 1000)
        let changed = (self.isPCMMode != isPCM) || (!isPCM && self.targetBitrateBps != clampedBps)
        self.isPCMMode = isPCM
        self.targetBitrateBps = clampedBps
        self.gain = Float(max(0.25, min(3.0, gain)))
        if changed {
            teardownConverterLocked()
            pcmRing.removeAll(keepingCapacity: true)
        }
        lock.unlock()
    }

    func invalidate() {
        lock.lock()
        teardownConverterLocked()
        pcmRing.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    func process(sampleBuffer: CMSampleBuffer) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }
        let asbd = asbdPtr.pointee
        let channels = max(UInt32(1), min(UInt32(2), asbd.mChannelsPerFrame))
        let sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48_000.0

        var blockBuffer: CMBlockBuffer?
        var bufferListSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard bufferListSize > 0 else { return }

        let rawABL = UnsafeMutableRawPointer.allocate(
            byteCount: bufferListSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawABL.deallocate() }
        let ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: bufferListSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        let audioBuffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard !audioBuffers.isEmpty else { return }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bitsPerChannel = asbd.mBitsPerChannel

        lock.lock()
        let currentGain = self.gain
        let currentIsPCM = self.isPCMMode
        let currentTargetBps = self.targetBitrateBps
        lock.unlock()

        var samples: [Int16] = []
        var sumSq: Double = 0

        if isNonInterleaved && audioBuffers.count >= Int(channels) && channels == 2 {
            guard let ptr0 = audioBuffers[0].mData,
                  let ptr1 = audioBuffers[1].mData,
                  audioBuffers[0].mDataByteSize > 0,
                  audioBuffers[1].mDataByteSize > 0 else { return }
            let byteCount = Int(min(audioBuffers[0].mDataByteSize, audioBuffers[1].mDataByteSize))
            if isFloat && bitsPerChannel == 32 {
                let frames = byteCount / MemoryLayout<Float>.size
                let f0 = ptr0.assumingMemoryBound(to: Float.self)
                let f1 = ptr1.assumingMemoryBound(to: Float.self)
                samples = [Int16](repeating: 0, count: frames * 2)
                for i in 0..<frames {
                    let v0 = max(-1.0, min(1.0, f0[i] * currentGain))
                    let v1 = max(-1.0, min(1.0, f1[i] * currentGain))
                    sumSq += Double(v0 * v0 + v1 * v1)
                    samples[i * 2] = Int16(v0 * 32767.0)
                    samples[i * 2 + 1] = Int16(v1 * 32767.0)
                }
            } else if bitsPerChannel == 16 {
                let frames = byteCount / MemoryLayout<Int16>.size
                let i0 = ptr0.assumingMemoryBound(to: Int16.self)
                let i1 = ptr1.assumingMemoryBound(to: Int16.self)
                samples = [Int16](repeating: 0, count: frames * 2)
                for i in 0..<frames {
                    let v0 = max(-1.0, min(1.0, (Float(i0[i]) / 32768.0) * currentGain))
                    let v1 = max(-1.0, min(1.0, (Float(i1[i]) / 32768.0) * currentGain))
                    sumSq += Double(v0 * v0 + v1 * v1)
                    samples[i * 2] = Int16(v0 * 32767.0)
                    samples[i * 2 + 1] = Int16(v1 * 32767.0)
                }
            } else {
                return
            }
        } else {
            guard let firstBuf = audioBuffers.first,
                  let dataPtr = firstBuf.mData,
                  firstBuf.mDataByteSize > 0 else {
                return
            }
            if isFloat && bitsPerChannel == 32 {
                let sampleCount = Int(firstBuf.mDataByteSize) / MemoryLayout<Float>.size
                let fPtr = dataPtr.assumingMemoryBound(to: Float.self)
                samples = [Int16](repeating: 0, count: sampleCount)
                for i in 0..<sampleCount {
                    let v = max(-1.0, min(1.0, fPtr[i] * currentGain))
                    sumSq += Double(v * v)
                    samples[i] = Int16(v * 32767.0)
                }
            } else if !isFloat && bitsPerChannel == 32 {
                let sampleCount = Int(firstBuf.mDataByteSize) / MemoryLayout<Int32>.size
                let iPtr = dataPtr.assumingMemoryBound(to: Int32.self)
                samples = [Int16](repeating: 0, count: sampleCount)
                for i in 0..<sampleCount {
                    let v = max(-1.0, min(1.0, (Float(iPtr[i]) / 2_147_483_648.0) * currentGain))
                    sumSq += Double(v * v)
                    samples[i] = Int16(v * 32767.0)
                }
            } else {
                let sampleCount = Int(firstBuf.mDataByteSize) / MemoryLayout<Int16>.size
                let iPtr = dataPtr.assumingMemoryBound(to: Int16.self)
                samples = [Int16](repeating: 0, count: sampleCount)
                for i in 0..<sampleCount {
                    let norm = max(-1.0, min(1.0, (Float(iPtr[i]) / 32768.0) * currentGain))
                    sumSq += Double(norm * norm)
                    samples[i] = Int16(norm * 32767.0)
                }
            }
        }

        guard !samples.isEmpty else { return }
        reportLevelIfDue(rms: sqrt(sumSq / Double(max(1, samples.count))))

        lock.lock()
        pcmRing.append(contentsOf: samples)
        // Bound ring buffer to ~0.5 s max so audio never accumulates stale latency
        let maxRingSamples = Int(sampleRate * 0.5) * Int(channels)
        if pcmRing.count > maxRingSamples {
            pcmRing.removeFirst(pcmRing.count - maxRingSamples)
        }

        if currentIsPCM {
            // Send low-latency 10 ms chunks (480 frames @ 48 kHz)
            let chunkSamples = 480 * Int(channels)
            while pcmRing.count >= chunkSamples {
                let chunk = Array(pcmRing.prefix(chunkSamples))
                pcmRing.removeFirst(chunkSamples)
                let bytes = chunk.withUnsafeBufferPointer { Data(buffer: $0) }
                let cb = onEncodedAudio
                lock.unlock()
                cb?(bytes, true, channels >= 2)
                lock.lock()
            }
            lock.unlock()
            return
        }

        // AAC-LC requires 1024-frame blocks plus lookahead (~1024 frames) for MDCT overlap.
        // Keeping >= 2048 frames buffered avoids spurious EOF/underrun artifacts in AudioConverter.
        ensureAACConverterLocked(sampleRate: sampleRate, channels: channels, bitrate: currentTargetBps)
        let minBufferedSamples = 2048 * Int(channels)
        while pcmRing.count >= minBufferedSamples {
            let chunkCount = min(pcmRing.count, 4096 * Int(channels))
            encodeScratch = Array(pcmRing.prefix(chunkCount))
            let (adts, consumedSamples) = encodeOneAACFrameLocked(sampleRate: sampleRate, channels: channels)
            guard consumedSamples > 0 else { break }
            pcmRing.removeFirst(min(consumedSamples, pcmRing.count))
            if let adts {
                let cb = onEncodedAudio
                lock.unlock()
                cb?(adts, false, channels >= 2)
                lock.lock()
            }
        }
        lock.unlock()
    }

    // MARK: - Private

    private func reportLevelIfDue(rms: Double) {
        let now = LanCamProtocol.monotonicMicros()
        guard now &- lastLevelReportUs >= 60_000 else { return } // ~16 Hz UI update
        lastLevelReportUs = now
        let db: Float = rms > 1e-5 ? max(-60.0, Float(20.0 * log10(rms))) : -60.0
        if let cb = onAudioLevel {
            DispatchQueue.main.async { cb(db) }
        }
    }

    private func teardownConverterLocked() {
        if let c = converter {
            AudioConverterDispose(c)
            converter = nil
        }
        configuredRate = 0
        configuredChannels = 0
        configuredBitrate = 0
    }

    private func ensureAACConverterLocked(sampleRate: Double, channels: UInt32, bitrate: UInt32) {
        if converter != nil &&
            configuredRate == sampleRate &&
            configuredChannels == channels &&
            configuredBitrate == bitrate {
            return
        }
        teardownConverterLocked()

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2 * channels,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2 * channels,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        var outDesc = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue),
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var newConverter: AudioConverterRef?
        guard AudioConverterNew(&inDesc, &outDesc, &newConverter) == noErr, let c = newConverter else {
            return
        }

        // Clamp requested bitrate to the highest supported AAC-LC bitrate for this channel count
        // (e.g. mono 48 kHz supports up to 256 kbps; requesting 320 kbps directly would error and stay at 64 kbps).
        var br = selectSupportedBitrate(converter: c, requested: bitrate)
        AudioConverterSetProperty(c,
                                  kAudioConverterEncodeBitRate,
                                  UInt32(MemoryLayout<UInt32>.size),
                                  &br)

        converter = c
        configuredRate = sampleRate
        configuredChannels = channels
        configuredBitrate = bitrate
    }

    private func selectSupportedBitrate(converter: AudioConverterRef, requested: UInt32) -> UInt32 {
        var size: UInt32 = 0
        guard AudioConverterGetPropertyInfo(converter, kAudioConverterApplicableEncodeBitRates, &size, nil) == noErr,
              size >= UInt32(MemoryLayout<AudioValueRange>.size) else {
            return requested
        }
        let count = Int(size) / MemoryLayout<AudioValueRange>.size
        var ranges = [AudioValueRange](repeating: AudioValueRange(mMinimum: 0, mMaximum: 0), count: count)
        var actualSize = size
        guard AudioConverterGetProperty(converter, kAudioConverterApplicableEncodeBitRates, &actualSize, &ranges) == noErr else {
            return requested
        }

        let target = Double(requested)
        var bestUnder: Double = 0
        var highest: Double = 0
        for r in ranges {
            if r.mMaximum > highest { highest = r.mMaximum }
            if target >= r.mMinimum && target <= r.mMaximum {
                return requested
            }
            if r.mMaximum <= target && r.mMaximum > bestUnder {
                bestUnder = r.mMaximum
            }
        }
        if bestUnder > 0 { return UInt32(bestUnder) }
        if highest > 0 { return UInt32(highest) }
        return requested
    }

    private final class InputContext {
        let ptr: UnsafeMutableRawPointer
        let totalFrames: UInt32
        let channels: UInt32
        var consumedFrames: UInt32 = 0
        init(ptr: UnsafeMutableRawPointer, totalFrames: UInt32, channels: UInt32) {
            self.ptr = ptr
            self.totalFrames = totalFrames
            self.channels = channels
        }
    }

    private func encodeOneAACFrameLocked(sampleRate: Double, channels: UInt32) -> (Data?, Int) {
        guard let converter else { return (nil, 0) }

        let totalFrames = UInt32(encodeScratch.count) / max(1, channels)
        guard totalFrames > 0 else { return (nil, 0) }

        var outPacketCount: UInt32 = 1
        var outPacketDesc = AudioStreamPacketDescription()
        let outByteCount = aacOutBuf.count
        var encodedLen = 0
        var consumedFrames: UInt32 = 0

        let status: OSStatus = encodeScratch.withUnsafeMutableBytes { rawIn in
            guard let inBase = rawIn.baseAddress else { return -1 }
            let ctx = InputContext(ptr: inBase, totalFrames: totalFrames, channels: channels)

            return withExtendedLifetime(ctx) {
                let ctxPtr = Unmanaged.passUnretained(ctx).toOpaque()
                let st = aacOutBuf.withUnsafeMutableBytes { rawOut in
                    var outList = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(
                            mNumberChannels: channels,
                            mDataByteSize: UInt32(outByteCount),
                            mData: rawOut.baseAddress
                        )
                    )

                    let fillStatus = AudioConverterFillComplexBuffer(
                        converter,
                        { _, ioNumberDataPackets, ioData, _, inUserData -> OSStatus in
                            guard let inUserData else {
                                ioNumberDataPackets.pointee = 0
                                return AudioEncoder.noMoreDataStatus
                            }
                            let c = Unmanaged<InputContext>.fromOpaque(inUserData).takeUnretainedValue()
                            let avail = c.totalFrames > c.consumedFrames ? (c.totalFrames - c.consumedFrames) : 0
                            if avail == 0 {
                                ioNumberDataPackets.pointee = 0
                                return AudioEncoder.noMoreDataStatus
                            }
                            let requested = ioNumberDataPackets.pointee
                            let toGive = requested > 0 ? min(avail, requested) : avail
                            let bytesPerFrame = UInt32(MemoryLayout<Int16>.size) * c.channels
                            let byteOffset = Int(c.consumedFrames * bytesPerFrame)
                            let byteCount = toGive * bytesPerFrame
                            c.consumedFrames += toGive

                            ioNumberDataPackets.pointee = toGive
                            ioData.pointee.mNumberBuffers = 1
                            ioData.pointee.mBuffers.mNumberChannels = c.channels
                            ioData.pointee.mBuffers.mDataByteSize = byteCount
                            ioData.pointee.mBuffers.mData = c.ptr.advanced(by: byteOffset)
                            return noErr
                        },
                        ctxPtr,
                        &outPacketCount,
                        &outList,
                        &outPacketDesc
                    )
                    encodedLen = Int(outList.mBuffers.mDataByteSize)
                    return fillStatus
                }
                consumedFrames = ctx.consumedFrames
                return st
            }
        }

        let consumedSamples = Int(consumedFrames) * Int(channels)
        guard (status == noErr || status == Self.noMoreDataStatus),
              outPacketCount > 0,
              encodedLen > 0,
              encodedLen <= aacOutBuf.count else {
            return (nil, consumedSamples)
        }

        // Prepend 7-byte ADTS header so libavcodec decodes each packet independently
        let adtsHeader = Self.makeADTSHeader(payloadLength: encodedLen, sampleRate: Int(sampleRate), channels: Int(channels))
        var result = Data(capacity: 7 + encodedLen)
        result.append(contentsOf: adtsHeader)
        result.append(contentsOf: aacOutBuf.prefix(encodedLen))
        return (result, consumedSamples)
    }

    private static func makeADTSHeader(payloadLength: Int, sampleRate: Int, channels: Int) -> [UInt8] {
        let freqIdx: UInt8
        switch sampleRate {
        case 96000: freqIdx = 0
        case 88200: freqIdx = 1
        case 64000: freqIdx = 2
        case 48000: freqIdx = 3
        case 44100: freqIdx = 4
        case 32000: freqIdx = 5
        case 24000: freqIdx = 6
        case 22050: freqIdx = 7
        case 16000: freqIdx = 8
        default:    freqIdx = 3 // 48 kHz
        }

        let profile: UInt8 = 2 // AAC-LC (encoded as profile - 1 = 1)
        let chanCfg = UInt8(max(1, min(7, channels)))
        let fullLen = payloadLength + 7

        return [
            0xFF,
            0xF1, // MPEG-4, Layer 0, no CRC
            ((profile - 1) << 6) | (freqIdx << 2) | (chanCfg >> 2),
            ((chanCfg & 0x03) << 6) | UInt8((fullLen >> 11) & 0x03),
            UInt8((fullLen >> 3) & 0xFF),
            UInt8(((fullLen & 0x07) << 5) | 0x1F),
            0xFC
        ]
    }
}
