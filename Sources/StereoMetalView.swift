import SwiftUI
import MetalKit
import CoreVideo

struct StereoUniforms {
    var k1: Float = 0.08
    var k2: Float = 0.02
    var ipdOffset: Float = 0.0
}

final class StereoRenderer: NSObject, MTKViewDelegate {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache?

    private let lock = NSLock()
    private var latestBuffer: CVPixelBuffer?
    var uniforms = StereoUniforms()

    init?(mtkView: MTKView) {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue(),
              let lib = dev.makeDefaultLibrary(),
              let vFunc = lib.makeFunction(name: "stereoVertex"),
              let fFunc = lib.makeFunction(name: "stereoFragment") else {
            return nil
        }
        device = dev
        commandQueue = queue
        mtkView.device = dev
        mtkView.colorPixelFormat = .bgra8Unorm

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vFunc
        desc.fragmentFunction = fFunc
        desc.colorAttachments[0].pixelFormat = mtkView.colorPixelFormat

        guard let pso = try? dev.makeRenderPipelineState(descriptor: desc) else { return nil }
        pipeline = pso

        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &textureCache)
        super.init()
    }

    func updateFrame(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()
        latestBuffer = pixelBuffer
        lock.unlock()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        lock.lock()
        let pixelBuffer = latestBuffer
        lock.unlock()

        guard let pixelBuffer,
              let cache = textureCache,
              let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else {
            return
        }

        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        var cvTex: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .bgra8Unorm, w, h, 0, &cvTex)

        if let cvTex, let tex = CVMetalTextureGetTexture(cvTex) {
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentTexture(tex, index: 0)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<StereoUniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }
}

struct StereoMetalView: UIViewRepresentable {
    let receiver: VideoStreamReceiver

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.preferredFramesPerSecond = 60
        view.isPaused = false
        view.enableSetNeedsDisplay = false

        if let renderer = StereoRenderer(mtkView: view) {
            context.coordinator.renderer = renderer
            view.delegate = renderer
            receiver.onFrame = { buffer in
                renderer.updateFrame(buffer)
            }
        }
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var renderer: StereoRenderer? }
}