import CoreImage
import CoreVideo
import Foundation
import Metal

/// Hardware-accelerated Metal/CoreImage transform pipeline.
/// Performs instant glitch-free Mirror V, Mirror H, and 0/90/180/270° rotation
/// on a pooled NV12 CVPixelBuffer (~0.4 ms on A14) or zero-copy passthrough when identity.
final class VideoProcessor {
    let mtlDevice: MTLDevice?
    let ciContext: CIContext

    private var pool: CVPixelBufferPool?
    private var poolWidth: Int = 0
    private var poolHeight: Int = 0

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

    func process(pixelBuffer: CVPixelBuffer,
                 flipVertical: Bool,
                 flipHorizontal: Bool,
                 rotationQuarterTurns: Int) -> (buffer: CVPixelBuffer, image: CIImage) {
        let turns = ((rotationQuarterTurns % 4) + 4) % 4
        var image = CIImage(cvPixelBuffer: pixelBuffer)

        if !flipVertical && !flipHorizontal && turns == 0 {
            return (pixelBuffer, image)
        }

        if flipHorizontal {
            image = image.transformed(by: CGAffineTransform(scaleX: -1, y: 1))
            image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX,
                                                            y: -image.extent.minY))
        }

        if flipVertical {
            image = image.transformed(by: CGAffineTransform(scaleX: 1, y: -1))
            image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX,
                                                            y: -image.extent.minY))
        }

        if turns != 0 {
            // CoreImage has Y pointing up, so clockwise rotation is negative radians.
            let angle = -CGFloat(turns) * (.pi / 2.0)
            image = image.transformed(by: CGAffineTransform(rotationAngle: angle))
            image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX,
                                                            y: -image.extent.minY))
        }

        let outW = max(2, Int(image.extent.width.rounded()) & ~1)
        let outH = max(2, Int(image.extent.height.rounded()) & ~1)

        guard let outBuf = dequeueBuffer(width: outW, height: outH) else {
            return (pixelBuffer, image)
        }

        ciContext.render(image, to: outBuf)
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
        return status == kCVReturnSuccess ? pb : nil
    }
}
