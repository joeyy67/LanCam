import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Hardware-accelerated low-latency VideoToolbox H.264 / HEVC Annex-B encoder.
final class VideoEncoder {
    var onEncodedFrame: ((Data, Bool, Bool, Double) -> Void)? // (annexB, isKeyframe, isHEVC, encodeMs)

    private var session: VTCompressionSession?
    private var width: Int32 = 0
    private var height: Int32 = 0
    private var fps: Int = 60
    private var bitrateBps: Int = 12_000_000
    private var isHEVC: Bool = false

    private let sessionLock = NSLock()
    private let keyframeLock = NSLock()
    private var forceNextKeyframe = true
    private static let startCode = Data([0x00, 0x00, 0x00, 0x01])

    deinit {
        invalidate()
    }

    func configure(fps: Int, bitrateMbps: Double, isHEVC: Bool) {
        sessionLock.lock()
        let newBitrate = max(1_000_000, Int(bitrateMbps * 1_000_000.0))
        let needsReset = (self.isHEVC != isHEVC) || (self.fps != fps)
        self.fps = fps
        self.bitrateBps = newBitrate
        self.isHEVC = isHEVC

        if needsReset {
            teardownLocked()
        } else if let s = session {
            applyBitrateLocked(s)
        }
        sessionLock.unlock()

        requestKeyframe()
    }

    func requestKeyframe() {
        keyframeLock.lock()
        forceNextKeyframe = true
        keyframeLock.unlock()
    }

    func invalidate() {
        sessionLock.lock()
        teardownLocked()
        sessionLock.unlock()
    }

    func encode(pixelBuffer: CVPixelBuffer, pts: CMTime) {
        let w = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let h = Int32(CVPixelBufferGetHeight(pixelBuffer))
        guard w > 0, h > 0 else { return }

        sessionLock.lock()
        defer { sessionLock.unlock() }

        if session == nil || width != w || height != h {
            createSessionLocked(width: w, height: h)
        }
        guard let session else { return }

        keyframeLock.lock()
        let needIDR = forceNextKeyframe
        forceNextKeyframe = false
        keyframeLock.unlock()

        var frameProps: CFDictionary?
        if needIDR {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        }

        // Box start timestamp for exact per-frame encode latency telemetry
        let startUsPtr = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
        startUsPtr.initialize(to: LanCamProtocol.monotonicMicros())

        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: frameProps,
            sourceFrameRefcon: UnsafeMutableRawPointer(startUsPtr),
            infoFlagsOut: nil
        )

        if status != noErr {
            startUsPtr.deinitialize(count: 1)
            startUsPtr.deallocate()
        }
    }

    // MARK: - Private

    private func teardownLocked() {
        if let s = session {
            VTCompressionSessionInvalidate(s)
            session = nil
        }
        width = 0
        height = 0
    }

    private func createSessionLocked(width: Int32, height: Int32) {
        teardownLocked()

        let codecType: CMVideoCodecType = isHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        var newSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: codecType,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: Self.compressionCallback,
            refcon: selfPtr,
            compressionSessionOut: &newSession
        )

        guard status == noErr, let s = newSession else {
            return
        }

        // Ultra-low-latency VideoToolbox settings: zero B-frames, real-time, max 1 frame delay
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 1 as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: fps as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 1.0 as CFNumber)

        if isHEVC {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
        }

        applyBitrateLocked(s)
        VTCompressionSessionPrepareToEncodeFrames(s)

        self.session = s
        self.width = width
        self.height = height
        requestKeyframe()
    }

    private func applyBitrateLocked(_ s: VTCompressionSession) {
        // Prefer hardware Constant Bitrate (CBR, iOS 16+) for steady Mbps and minimal Wi-Fi keyframe bursts.
        if #available(iOS 16.0, *) {
            let cbrStatus = VTSessionSetProperty(
                s,
                key: kVTCompressionPropertyKey_ConstantBitRate,
                value: bitrateBps as CFNumber
            )
            if cbrStatus == noErr {
                return
            }
        }
        // Fallback: tight AverageBitRate + short 0.5s DataRateLimits cap
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrateBps as CFNumber)
        let bytesPerHalfSec = Int(Double(bitrateBps) * 1.08 * 0.5 / 8.0)
        let limits: [NSNumber] = [NSNumber(value: bytesPerHalfSec), NSNumber(value: 0.5)]
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }

    private static let compressionCallback: VTCompressionOutputCallback = {
        outputCallbackRefCon, sourceFrameRefCon, status, _, sampleBuffer in

        var encodeMs = 0.0
        if let ptr = sourceFrameRefCon {
            let typed = ptr.assumingMemoryBound(to: UInt64.self)
            let startUs = typed.pointee
            typed.deinitialize(count: 1)
            typed.deallocate()
            let nowUs = LanCamProtocol.monotonicMicros()
            if nowUs >= startUs {
                encodeMs = Double(nowUs - startUs) / 1000.0
            }
        }

        guard status == noErr,
              let refCon = outputCallbackRefCon,
              let sampleBuffer,
              CMSampleBufferDataIsReady(sampleBuffer) else {
            return
        }

        let encoder = Unmanaged<VideoEncoder>.fromOpaque(refCon).takeUnretainedValue()
        encoder.handleEncodedSample(sampleBuffer, encodeMs: encodeMs)
    }

    private func handleEncodedSample(_ sampleBuffer: CMSampleBuffer, encodeMs: Double) {
        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return
        }

        let codecType = CMFormatDescriptionGetMediaSubType(formatDesc)
        let frameIsHEVC = (codecType == kCMVideoCodecType_HEVC)

        var nalHeaderLen: Int32 = 4
        var annexB = Data()
        annexB.reserveCapacity(65_536)

        // Prepend parameter sets (VPS/SPS/PPS) before every keyframe for instant decoder lock
        if frameIsHEVC {
            var paramCount = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDesc, parameterSetIndex: 0,
                parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &paramCount, nalUnitHeaderLengthOut: &nalHeaderLen
            )
            if isKeyframe {
                for idx in 0..<paramCount {
                    var ptr: UnsafePointer<UInt8>?
                    var size = 0
                    if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        formatDesc, parameterSetIndex: idx,
                        parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                    ) == noErr, let ptr {
                        annexB.append(Self.startCode)
                        annexB.append(ptr, count: size)
                    }
                }
            }
        } else {
            var paramCount = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc, parameterSetIndex: 0,
                parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &paramCount, nalUnitHeaderLengthOut: &nalHeaderLen
            )
            if isKeyframe {
                for idx in 0..<paramCount {
                    var ptr: UnsafePointer<UInt8>?
                    var size = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        formatDesc, parameterSetIndex: idx,
                        parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                    ) == noErr, let ptr {
                        annexB.append(Self.startCode)
                        annexB.append(ptr, count: size)
                    }
                }
            }
        }

        let headerBytes = max(1, min(4, Int(nalHeaderLen)))

        // Convert length-prefixed AVCC/HVCC NAL units into Annex-B start-code NAL units
        var lengthAtOffset = 0
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let ptrStatus = CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard ptrStatus == kCMBlockBufferNoErr, totalLength > 0 else { return }

        if let basePtr = dataPointer, lengthAtOffset == totalLength {
            basePtr.withMemoryRebound(to: UInt8.self, capacity: totalLength) { u8Ptr in
                appendLengthPrefixedNALUs(base: u8Ptr, totalLength: totalLength, headerBytes: headerBytes, into: &annexB)
            }
        } else {
            // Safe fallback if CMBlockBuffer is non-contiguous
            var contiguous = [UInt8](repeating: 0, count: totalLength)
            let copyStatus = CMBlockBufferCopyDataBytes(
                dataBuffer,
                atOffset: 0,
                dataLength: totalLength,
                destination: &contiguous
            )
            guard copyStatus == kCMBlockBufferNoErr else { return }
            contiguous.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    appendLengthPrefixedNALUs(base: base, totalLength: totalLength, headerBytes: headerBytes, into: &annexB)
                }
            }
        }

        if !annexB.isEmpty {
            onEncodedFrame?(annexB, isKeyframe, frameIsHEVC, encodeMs)
        }
    }

    private func appendLengthPrefixedNALUs(base: UnsafePointer<UInt8>,
                                           totalLength: Int,
                                           headerBytes: Int,
                                           into annexB: inout Data) {
        var offset = 0
        while offset + headerBytes <= totalLength {
            var naluLen = 0
            for b in 0..<headerBytes {
                naluLen = (naluLen << 8) | Int(base[offset + b])
            }
            offset += headerBytes
            guard naluLen > 0, offset + naluLen <= totalLength else { break }

            annexB.append(Self.startCode)
            annexB.append(base.advanced(by: offset), count: naluLen)
            offset += naluLen
        }
    }
}
