import AudioToolbox
import CoreMedia
import Foundation

/// Studio-grade 48 kHz AudioToolbox AAC-LC (128–320 kbps) + Lossless PCM encoder.
/// Guarantees exact 48,000 Hz output (with mastering-grade CoreAudio resampling if iOS
/// hardware ever delivers another rate), transparent DC blocking, and soft-knee peak limiting.
final class AudioEncoder {
    var onEncodedAudio: ((Data, Bool, Bool) -> Void)? // (payload, isPCM, isStereo)
    var onAudioLevel: ((Float) -> Void)?               // dBFS (-60 .. 0)

    static let outputSampleRate: Double = 48_000.0
    private static let noMoreDataStatus: OSStatus = 0x6E6F_6461 // 'noda'

    private var isPCMMode: Bool = true
    private var targetBitrateBps: UInt32 = 256_000
    private var gain: Float = 1.0

    // Optional mastering-grade Float32 resampler (only active if hardware capture != 48 kHz)
    private var resampler: AudioConverterRef?
    private var resamplerSrcRate: Double = 0
    private var resamplerChannels: UInt32 = 0
    private var resampleOutBuf: [Float] = []

    // AAC-LC hardware encoder (always configured at exact 48,000 Hz)
    private var converter: AudioConverterRef?
    private var configuredRate: Double = 0
    private var configuredChannels: UInt32 = 0
    private var configuredBitrate: UInt32 = 0

    // Per-channel 20 Hz DC-blocking high-pass filter state (at 48 kHz)
    private var dcPrevIn: [Float] = [0, 0]
    private var dcPrevOut: [Float] = [0, 0]

    // Accumulation buffer of interleaved 48 kHz Int16 PCM samples
    private var pcmRing: [Int16] = []
    private var encodeScratch: [Int16] = []
    private var aacOutBuf = [UInt8](repeating: 0, count: 4096)

    private var lastObservedInputRate: Double = 48_000.0
    private let lock = NSLock()
    private var lastLevelReportUs: UInt64 = 0

    var actualInputSampleRate: Int {
        lock.lock()
        let r = Int(lastObservedInputRate.rounded())
        lock.unlock()
        return r
    }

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
            teardownAACLocked()
            pcmRing.removeAll(keepingCapacity: true)
        }
        lock.unlock()
    }

    func invalidate() {
        lock.lock()
        teardownAACLocked()
        teardownResamplerLocked()
        pcmRing.removeAll(keepingCapacity: false)
        dcPrevIn = [0, 0]
        dcPrevOut = [0, 0]
        lock.unlock()
    }

    func process(sampleBuffer: CMSampleBuffer) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }
        let asbd = asbdPtr.pointee
        let channels = max(UInt32(1), min(UInt32(2), asbd.mChannelsPerFrame))
        let sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : Self.outputSampleRate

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

        // Step 1: Decode raw capture buffer into interleaved normalized Float32 [-1, 1]
        var floatSamples: [Float] = []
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
                floatSamples = [Float](repeating: 0, count: frames * 2)
                for i in 0..<frames {
                    floatSamples[i * 2] = f0[i]
                    floatSamples[i * 2 + 1] = f1[i]
                }
            } else if bitsPerChannel == 16 {
                let frames = byteCount / MemoryLayout<Int16>.size
                let i0 = ptr0.assumingMemoryBound(to: Int16.self)
                let i1 = ptr1.assumingMemoryBound(to: Int16.self)
                floatSamples = [Float](repeating: 0, count: frames * 2)
                for i in 0..<frames {
                    floatSamples[i * 2] = Float(i0[i]) / 32768.0
                    floatSamples[i * 2 + 1] = Float(i1[i]) / 32768.0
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
                let count = Int(firstBuf.mDataByteSize) / MemoryLayout<Float>.size
                let fPtr = dataPtr.assumingMemoryBound(to: Float.self)
                floatSamples = Array(UnsafeBufferPointer(start: fPtr, count: count))
            } else if !isFloat && bitsPerChannel == 32 {
                let count = Int(firstBuf.mDataByteSize) / MemoryLayout<Int32>.size
                let iPtr = dataPtr.assumingMemoryBound(to: Int32.self)
                floatSamples = [Float](repeating: 0, count: count)
                for i in 0..<count {
                    floatSamples[i] = Float(iPtr[i]) / 2_147_483_648.0
                }
            } else {
                let count = Int(firstBuf.mDataByteSize) / MemoryLayout<Int16>.size
                let iPtr = dataPtr.assumingMemoryBound(to: Int16.self)
                floatSamples = [Float](repeating: 0, count: count)
                for i in 0..<count {
                    floatSamples[i] = Float(iPtr[i]) / 32768.0
                }
            }
        }
        guard !floatSamples.isEmpty else { return }

        lock.lock()
        lastObservedInputRate = sampleRate
        let currentGain = self.gain
        let currentIsPCM = self.isPCMMode
        let currentTargetBps = self.targetBitrateBps

        // Step 2: Guarantee exact 48,000 Hz output (zero-cost passthrough if already 48 kHz;
        // mastering-grade CoreAudio polyphase resampling if iOS ever captures at 44.1 kHz, etc.)
        let float48k: [Float]
        if abs(sampleRate - Self.outputSampleRate) > 1.0 {
            float48k = resampleTo48kLocked(floatSamples, srcRate: sampleRate, channels: channels)
        } else {
            teardownResamplerLocked()
            float48k = floatSamples
        }

        guard !float48k.isEmpty else {
            lock.unlock()
            return
        }

        // Step 3: Transparent 20 Hz DC blocker + gain + soft-knee peak limiter + IEEE-rounded Int16
        let chCount = Int(channels)
        let frames48k = float48k.count / chCount
        var samples = [Int16](repeating: 0, count: frames48k * chCount)
        var sumSq: Double = 0
        let dcR: Float = 0.9974 // ~20 Hz cutoff at 48 kHz

        for f in 0..<frames48k {
            for c in 0..<chCount {
                let idx = f * chCount + c
                let x = float48k[idx]
                let y = x - dcPrevIn[c] + dcR * dcPrevOut[c]
                dcPrevIn[c] = x
                dcPrevOut[c] = y

                let gained = y * currentGain
                let limited = Self.softLimit(gained)
                sumSq += Double(limited * limited)
                let scaled = (limited * 32767.0).rounded()
                samples[idx] = Int16(max(-32768.0, min(32767.0, scaled)))
            }
        }

        pcmRing.append(contentsOf: samples)
        // Bound ring buffer to ~0.4 s max so audio never accumulates stale latency
        let maxRingSamples = Int(Self.outputSampleRate * 0.4) * chCount
        if pcmRing.count > maxRingSamples {
            pcmRing.removeFirst(pcmRing.count - maxRingSamples)
        }

        let rms = sqrt(sumSq / Double(max(1, samples.count)))

        if currentIsPCM {
            // Send exact low-latency 10 ms chunks (480 frames @ 48,000 Hz = exact 768.0 kbps mono)
            let chunkSamples = 480 * chCount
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
            reportLevelIfDue(rms: rms)
            return
        }

        // AAC-LC requires 1024-frame blocks plus lookahead (~1024 frames) for MDCT overlap.
        ensureAACConverterLocked(channels: channels, bitrate: currentTargetBps)
        let minBufferedSamples = 2048 * chCount
        while pcmRing.count >= minBufferedSamples {
            let chunkCount = min(pcmRing.count, 4096 * chCount)
            encodeScratch = Array(pcmRing.prefix(chunkCount))
            let (adts, consumedSamples) = encodeOneAACFrameLocked(channels: channels)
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
        reportLevelIfDue(rms: rms)
    }

    // MARK: - Private DSP & Resampling

    /// Completely linear/transparent below ±0.85 (-1.4 dBFS); smooth tanh saturation above
    /// so sudden loud plosives or high Mic Gain never cause harsh digital hard-clipping.
    @inline(__always)
    private static func softLimit(_ x: Float) -> Float {
        let ax = abs(x)
        if ax <= 0.85 { return x }
        let sign: Float = x >= 0 ? 1.0 : -1.0
        let knee: Float = 0.85 + 0.15 * tanhf((ax - 0.85) / 0.15)
        return sign * min(0.9999, knee)
    }

    private func reportLevelIfDue(rms: Double) {
        let now = LanCamProtocol.monotonicMicros()
        guard now &- lastLevelReportUs >= 60_000 else { return } // ~16 Hz UI update
        lastLevelReportUs = now
        let db: Float = rms > 1e-5 ? max(-60.0, Float(20.0 * log10(rms))) : -60.0
        if let cb = onAudioLevel {
            DispatchQueue.main.async { cb(db) }
        }
    }

    private func teardownResamplerLocked() {
        if let r = resampler {
            AudioConverterDispose(r)
            resampler = nil
        }
        resamplerSrcRate = 0
        resamplerChannels = 0
    }

    private func ensureResamplerLocked(srcRate: Double, channels: UInt32) {
        if resampler != nil && abs(resamplerSrcRate - srcRate) < 0.5 && resamplerChannels == channels {
            return
        }
        teardownResamplerLocked()

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: srcRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4 * channels,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4 * channels,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var outDesc = AudioStreamBasicDescription(
            mSampleRate: Self.outputSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4 * channels,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4 * channels,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var conv: AudioConverterRef?
        guard AudioConverterNew(&inDesc, &outDesc, &conv) == noErr, let c = conv else {
            return
        }

        var quality = UInt32(kAudioConverterQuality_Max)
        AudioConverterSetProperty(c,
                                  kAudioConverterSampleRateConverterQuality,
                                  UInt32(MemoryLayout<UInt32>.size),
                                  &quality)

        var complexity = UInt32(kAudioConverterSampleRateConverterComplexity_Mastering)
        AudioConverterSetProperty(c,
                                  kAudioConverterSampleRateConverterComplexity,
                                  UInt32(MemoryLayout<UInt32>.size),
                                  &complexity)

        resampler = c
        resamplerSrcRate = srcRate
        resamplerChannels = channels
    }

    private final class InputContext {
        let ptr: UnsafeMutableRawPointer
        let totalFrames: UInt32
        let channels: UInt32
        let bytesPerSample: UInt32
        var consumedFrames: UInt32 = 0

        init(ptr: UnsafeMutableRawPointer, totalFrames: UInt32, channels: UInt32, bytesPerSample: UInt32) {
            self.ptr = ptr
            self.totalFrames = totalFrames
            self.channels = channels
            self.bytesPerSample = bytesPerSample
        }
    }

    private func resampleTo48kLocked(_ input: [Float], srcRate: Double, channels: UInt32) -> [Float] {
        ensureResamplerLocked(srcRate: srcRate, channels: channels)
        guard let resampler else { return input }

        let chCount = Int(channels)
        let inFrames = UInt32(input.count / max(1, chCount))
        guard inFrames > 0 else { return [] }

        let maxOutFrames = Int(ceil(Double(inFrames) * (Self.outputSampleRate / srcRate))) + 32
        let neededFloats = maxOutFrames * chCount
        if resampleOutBuf.count < neededFloats {
            resampleOutBuf = [Float](repeating: 0, count: neededFloats)
        }

        var outPacketCount = UInt32(maxOutFrames)
        var mutableInput = input

        let status: OSStatus = mutableInput.withUnsafeMutableBytes { rawIn in
            guard let inBase = rawIn.baseAddress else { return -1 }
            let ctx = InputContext(ptr: inBase,
                                   totalFrames: inFrames,
                                   channels: channels,
                                   bytesPerSample: UInt32(MemoryLayout<Float>.size))

            return withExtendedLifetime(ctx) {
                let ctxPtr = Unmanaged.passUnretained(ctx).toOpaque()
                return resampleOutBuf.withUnsafeMutableBytes { rawOut in
                    var outList = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(
                            mNumberChannels: channels,
                            mDataByteSize: UInt32(neededFloats * MemoryLayout<Float>.size),
                            mData: rawOut.baseAddress
                        )
                    )

                    return AudioConverterFillComplexBuffer(
                        resampler,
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
                            let bytesPerFrame = c.bytesPerSample * c.channels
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
                        nil
                    )
                }
            }
        }

        guard (status == noErr || status == Self.noMoreDataStatus), outPacketCount > 0 else {
            return []
        }
        return Array(resampleOutBuf.prefix(Int(outPacketCount) * chCount))
    }

    // MARK: - Private AAC-LC Encoder (always 48 kHz)

    private func teardownAACLocked() {
        if let c = converter {
            AudioConverterDispose(c)
            converter = nil
        }
        configuredRate = 0
        configuredChannels = 0
        configuredBitrate = 0
    }

    private func ensureAACConverterLocked(channels: UInt32, bitrate: UInt32) {
        let sampleRate = Self.outputSampleRate
        if converter != nil &&
            configuredRate == sampleRate &&
            configuredChannels == channels &&
            configuredBitrate == bitrate {
            return
        }
        teardownAACLocked()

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

        var quality = UInt32(kAudioConverterQuality_Max)
        AudioConverterSetProperty(c,
                                  kAudioConverterCodecQuality,
                                  UInt32(MemoryLayout<UInt32>.size),
                                  &quality)

        // Clamp requested bitrate to the highest supported AAC-LC bitrate for this channel count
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

    private func encodeOneAACFrameLocked(channels: UInt32) -> (Data?, Int) {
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
            let ctx = InputContext(ptr: inBase,
                                   totalFrames: totalFrames,
                                   channels: channels,
                                   bytesPerSample: UInt32(MemoryLayout<Int16>.size))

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
                            let bytesPerFrame = c.bytesPerSample * c.channels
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

        // Prepend 7-byte ADTS header (always 48 kHz)
        let adtsHeader = Self.makeADTSHeader(payloadLength: encodedLen,
                                             sampleRate: Int(Self.outputSampleRate),
                                             channels: Int(channels))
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
