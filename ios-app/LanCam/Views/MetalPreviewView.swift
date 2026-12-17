import CoreImage
import MetalKit
import SwiftUI

/// Ultra-low-latency GPU preview renderer backed by MTKView + shared CIContext.
/// Renders the exact transformed frame (mirror V/H, rotate 0/90/180/270°) so
/// the iPhone preview matches OBS / Discord 1:1.
final class MetalPreviewRenderer: NSObject, MTKViewDelegate {
    private let ciContext: CIContext
    private let commandQueue: MTLCommandQueue?
    private let lock = NSLock()
    private var latestImage: CIImage?
    private weak var mtkView: MTKView?
    private var drawPending = false
    private var isActive = true
    private var isPreviewEnabled = true
    private var mirrorPreviewHorizontally = false

    init(device: MTLDevice?, ciContext: CIContext) {
        self.ciContext = ciContext
        self.commandQueue = device?.makeCommandQueue()
        super.init()
    }

    func attach(to view: MTKView) {
        lock.lock()
        self.mtkView = view
        lock.unlock()
        view.delegate = self
    }

    func setActive(_ active: Bool) {
        lock.lock()
        isActive = active
        if !active {
            drawPending = false
        }
        lock.unlock()
    }

    func setPreviewEnabled(_ enabled: Bool) {
        lock.lock()
        isPreviewEnabled = enabled
        let shouldRedraw = enabled && isActive && latestImage != nil && !drawPending
        if shouldRedraw { drawPending = true }
        lock.unlock()

        if shouldRedraw {
            dispatchMainDraw()
        }
    }

    func setPreviewMirrored(_ mirrored: Bool) {
        lock.lock()
        let changed = (mirrorPreviewHorizontally != mirrored)
        mirrorPreviewHorizontally = mirrored
        let shouldRedraw = changed && isActive && isPreviewEnabled && latestImage != nil && !drawPending
        if shouldRedraw { drawPending = true }
        lock.unlock()

        if shouldRedraw {
            dispatchMainDraw()
        }
    }

    func update(image: CIImage) {
        lock.lock()
        latestImage = image
        let shouldDispatch = isActive && isPreviewEnabled && !drawPending
        if shouldDispatch {
            drawPending = true
        }
        lock.unlock()

        if shouldDispatch {
            dispatchMainDraw()
        }
    }

    private func dispatchMainDraw() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.drawPending = false
            let active = self.isActive && self.isPreviewEnabled
            let view = self.mtkView
            self.lock.unlock()

            guard active, let view, view.window != nil else { return }
            view.draw()
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        lock.lock()
        let shouldRedraw = isActive && isPreviewEnabled && latestImage != nil
        lock.unlock()
        if shouldRedraw && view.window != nil {
            view.draw()
        }
    }

    func draw(in view: MTKView) {
        lock.lock()
        let active = isActive && isPreviewEnabled
        let img = latestImage
        let mirrorPreview = mirrorPreviewHorizontally
        lock.unlock()

        guard active,
              view.window != nil,
              var image = img,
              let commandQueue,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return
        }

        let drawableSize = view.drawableSize
        guard drawableSize.width > 0, drawableSize.height > 0,
              image.extent.width > 0, image.extent.height > 0 else {
            return
        }

        // Mirror ONLY the on-phone selfie preview (like iPhone Camera / FaceTime)
        // without altering the true unmirrored webcam stream sent to PC / Discord / OBS.
        if mirrorPreview {
            image = image.transformed(
                by: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: image.extent.minX + image.extent.maxX, ty: 0)
            )
        }

        // Aspect-fit transformed image inside drawable
        let scaleX = drawableSize.width / image.extent.width
        let scaleY = drawableSize.height / image.extent.height
        let scale = min(scaleX, scaleY)

        let scaledW = image.extent.width * scale
        let scaledH = image.extent.height * scale
        let offsetX = (drawableSize.width - scaledW) * 0.5
        let offsetY = (drawableSize.height - scaledH) * 0.5

        let positioned = image
            .transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: offsetX, y: offsetY))

        let bounds = CGRect(origin: .zero, size: drawableSize)
        let background = CIImage(color: CIColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)).cropped(to: bounds)
        let composited = positioned.composited(over: background)

        let destination = CIRenderDestination(
            width: Int(drawableSize.width),
            height: Int(drawableSize.height),
            pixelFormat: view.colorPixelFormat,
            commandBuffer: commandBuffer,
            mtlTextureProvider: { drawable.texture }
        )

        _ = try? ciContext.startTask(toRender: composited, from: bounds, to: destination, at: .zero)
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

struct MetalPreviewView: UIViewRepresentable {
    let renderer: MetalPreviewRenderer
    let device: MTLDevice?

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: device)
        view.framebufferOnly = false
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.autoResizeDrawable = true
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
        view.contentMode = .scaleAspectFit
        renderer.attach(to: view)
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}
}
