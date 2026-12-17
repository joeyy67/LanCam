import CoreImage
import CoreVideo
import Foundation
import Metal

/// Hardware-accelerated Metal/CoreImage transform pipeline.
/// Performs exact integer-matrix Mirror V, Mirror H, and 0/90/180/270° rotation
/// on a pooled NV12 CVPixelBuffer (~0.4 ms on A14) or zero-copy passthrough when identity.
final class VideoProcessor {
    let mtlDevice: MTLDevice?
    let ciContext: CIContext

    private let stateLock = NSLock()
    private var isActive = true

    private var pool: CVPixelBufferPool?
    private var poolWidth: Int = 0
    private var poolHeight: Int = 0
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    init() {
        let device = MTLCreateSystemDefaultDevice()
        self.mtlDevice = device
        if let device {
            self.ciContext = CIContext(mtlDevice: device, options: [
                .cacheIntermediates: false,
                .useSoftwareRenderer: false,
            ])
        } else {
            self.ciContext = CIContext(options: [.cacheIntermediates: false])
        }
    }

    func setActive(_ active: Bool) {
        stateLock.lock()
        isActive = active
        stateLock.unlock()
    }

    func process(pixelBuffer: CVPixelBuffer,
                 flipVertical: Bool,
                 flipHorizontal: Bool,
                 rotationQuarterTurns: Int) -> (buffer: CVPixelBuffer, image: CIImage) {
        let turns = ((rotationQuarterTurns % 4) + 4) % 4
        var image = CIImage(cvPixelBuffer: pixelBuffer)

        if !flipVertical && !flipHorizontal && turns == 0 {
            return (pixelBuffer, image)
        }

        // Exact integer transforms (avoids cos(pi/2) floating-point rounding drift).
        // IMPORTANT: Apply rotation FIRST, then Flip H / Flip V in final display coordinates
        // so Flip H always mirrors left-right and Flip V always mirrors top-bottom at any rotation.
        var w = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
        var h = CGFloat(CVPixelBufferGetHeight(pixelBuffer))

        switch turns {
        case 1: // 90° clockwise in CoreImage Y-up space
            image = image.transformed(by: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w))
            swap(&w, &h)
        case 2: // 180°
            image = image.transformed(by: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h))
        case 3: // 270° clockwise (90° CCW)
            image = image.transformed(by: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0))
            swap(&w, &h)
        default:
            break
        }

        if flipHorizontal {
            image = image.transformed(by: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0))
        }

        if flipVertical {
            image = image.transformed(by: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h))
        }

        stateLock.lock()
        let active = isActive
        stateLock.unlock()
        guard active else {
            // Never submit Metal GPU work while backgrounded
            return (pixelBuffer, image)
        }

        let outW = max(2, Int(w) & ~1)
        let outH = max(2, Int(h) & ~1)

        guard let outBuf = dequeueBuffer(width: outW, height: outH) else {
            return (pixelBuffer, image)
        }

        let bounds = CGRect(x: 0, y: 0, width: outW, height: outH)
        ciContext.render(image, to: outBuf, bounds: bounds, colorSpace: image.colorSpace ?? colorSpace)
        return (outBuf, image)
    }

    private func dequeueBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if pool == nil || poolWidth != width || poolHeight != height {
            var newPool: CVPixelBufferPool?
            let poolAttrs: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 4
            ]
            let bufAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                    poolAttrs as CFDictionary,
                                    bufAttrs as CFDictionary,
                                    &newPool)
            pool = newPool
            poolWidth = width
            poolHeight = height
        }

        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb)
        guard status == kCVReturnSuccess, let buffer = pb else { return nil }

        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        return buffer
    }
}
