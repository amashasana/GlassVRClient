import CoreVideo
import Metal
import MetalKit
import SwiftUI

struct StereoShaderParams {
    var flip180: Int32
    var lensEnabled: Int32
    var k1: Float
    var k2: Float
    var zoom: Float
    var upscalerEnabled: Int32
    var sharpness: Float
    var texelX: Float
    var texelY: Float
}

struct StereoMetalView: UIViewRepresentable {
    let receiver: VideoStreamReceiver
    var flip180: Bool
    var targetFps: Int
    var lensEnabled: Bool
    var lensK1: Float
    var lensK2: Float
    var lensZoom: Float
    var upscalerEnabled: Bool
    var sharpness: Float

    func makeCoordinator() -> Coordinator {
        Coordinator(receiver: receiver, flip180: flip180, lensEnabled: lensEnabled,
                    lensK1: lensK1, lensK2: lensK2, lensZoom: lensZoom,
                    upscalerEnabled: upscalerEnabled, sharpness: sharpness)
    }

    func makeUIView(context: Context) -> MTKView {
        let mtk = MTKView()
        mtk.device = context.coordinator.device
        mtk.delegate = context.coordinator
        mtk.framebufferOnly = false
        mtk.enableSetNeedsDisplay = false
        mtk.isPaused = false
        mtk.preferredFramesPerSecond = targetFps
        mtk.colorPixelFormat = .bgra8Unorm
        return mtk
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        if uiView.preferredFramesPerSecond != targetFps {
            uiView.preferredFramesPerSecond = targetFps
        }
        context.coordinator.flip180 = flip180
        context.coordinator.lensEnabled = lensEnabled
        context.coordinator.lensK1 = lensK1
        context.coordinator.lensK2 = lensK2
        context.coordinator.lensZoom = lensZoom
        context.coordinator.upscalerEnabled = upscalerEnabled
        context.coordinator.sharpness = sharpness
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        let device: MTLDevice
        var flip180: Bool
        var lensEnabled: Bool
        var lensK1: Float
        var lensK2: Float
        var lensZoom: Float
        var upscalerEnabled: Bool
        var sharpness: Float
        private let commandQueue: MTLCommandQueue
        private let pipeline: MTLRenderPipelineState
        private var textureCache: CVMetalTextureCache?
        private var latestBuffer: CVPixelBuffer?
        private let lock = NSLock()

        init(receiver: VideoStreamReceiver, flip180: Bool, lensEnabled: Bool,
             lensK1: Float, lensK2: Float, lensZoom: Float,
             upscalerEnabled: Bool, sharpness: Float) {
            self.device = MTLCreateSystemDefaultDevice()!
            self.flip180 = flip180
            self.lensEnabled = lensEnabled
            self.lensK1 = lensK1
            self.lensK2 = lensK2
            self.lensZoom = lensZoom
            self.upscalerEnabled = upscalerEnabled
            self.sharpness = sharpness
            self.commandQueue = device.makeCommandQueue()!
            CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)

            let shaderSrc = """
            #include <metal_stdlib>
            using namespace metal;
            struct ShaderParams {
                int flip180;
                int lensEnabled;
                float k1;
                float k2;
                float zoom;
                int upscalerEnabled;
                float sharpness;
                float texelX;
                float texelY;
            };
            struct VertexOut {
                float4 pos [[position]];
                float2 uv;
            };
            vertex VertexOut vs_main(uint vid [[vertex_id]]) {
                float2 positions[4] = { float2(-1,-1), float2(1,-1), float2(-1,1), float2(1,1) };
                float2 uvs[4] = { float2(0,1), float2(1,1), float2(0,0), float2(1,0) };
                VertexOut out;
                out.pos = float4(positions[vid], 0, 1);
                out.uv = uvs[vid];
                return out;
            }
            fragment float4 fs_main(VertexOut in [[stage_in]],
                                    texture2d<float> tex [[texture(0)]],
                                    constant ShaderParams &p [[buffer(0)]]) {
                constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
                float2 uv = p.flip180 != 0 ? float2(1.0 - in.uv.x, 1.0 - in.uv.y) : in.uv;
                if (p.lensEnabled != 0) {
                    float isRight = step(0.5, uv.x);
                    float eyeX = (uv.x - isRight * 0.5) * 2.0;
                    float2 centered = float2(eyeX, uv.y) * 2.0 - 1.0;
                    float r2 = dot(centered, centered);
                    float warp = (1.0 + p.k1 * r2 + p.k2 * r2 * r2) / max(0.25, p.zoom);
                    float2 warped = centered * warp * 0.5 + 0.5;
                    if (warped.x < 0.0 || warped.x > 1.0 || warped.y < 0.0 || warped.y > 1.0) {
                        return float4(0.0, 0.0, 0.0, 1.0);
                    }
                    uv = float2(warped.x * 0.5 + isRight * 0.5, warped.y);
                }

                float3 c = tex.sample(s, uv).rgb;
                if (p.upscalerEnabled != 0 && p.sharpness > 0.001) {
                    // 5-tap Contrast-Adaptive Sharpening (CAS-style) upscaler
                    float2 dx = float2(p.texelX, 0.0);
                    float2 dy = float2(0.0, p.texelY);
                    float3 n = tex.sample(s, uv - dy).rgb;
                    float3 so = tex.sample(s, uv + dy).rgb;
                    float3 w = tex.sample(s, uv - dx).rgb;
                    float3 e = tex.sample(s, uv + dx).rgb;

                    float3 mn = min(c, min(min(n, so), min(w, e)));
                    float3 mx = max(c, max(max(n, so), max(w, e)));
                    float3 amp = clamp(min(mn, 1.0 - mx) / max(mx, float3(1e-4)), 0.0, 1.0);
                    float peak = -1.0 / mix(8.0, 5.0, clamp(p.sharpness, 0.0, 1.0));
                    float3 wgt = sqrt(amp) * peak;
                    float3 outRGB = clamp((c + (n + so + w + e) * wgt) / (1.0 + 4.0 * wgt), 0.0, 1.0);
                    return float4(outRGB, 1.0);
                }
                return float4(c, 1.0);
            }
            """
            let lib = try! device.makeLibrary(source: shaderSrc, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "vs_main")
            desc.fragmentFunction = lib.makeFunction(name: "fs_main")
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.pipeline = try! device.makeRenderPipelineState(descriptor: desc)

            super.init()
            receiver.onPixelBuffer = { [weak self] pb in
                self?.lock.lock()
                self?.latestBuffer = pb
                self?.lock.unlock()
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            lock.lock()
            let pb = latestBuffer
            lock.unlock()

            guard let pixelBuffer = pb,
                  let cache = textureCache,
                  let drawable = view.currentDrawable,
                  let rpd = view.currentRenderPassDescriptor else { return }

            CVMetalTextureCacheFlush(cache, 0)
            let w = CVPixelBufferGetWidth(pixelBuffer)
            let h = CVPixelBufferGetHeight(pixelBuffer)
            var cvTex: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, pixelBuffer, nil, .bgra8Unorm, w, h, 0, &cvTex)
            guard let validCvTex = cvTex, let metalTex = CVMetalTextureGetTexture(validCvTex) else { return }

            var params = StereoShaderParams(
                flip180: flip180 ? 1 : 0,
                lensEnabled: lensEnabled ? 1 : 0,
                k1: lensK1,
                k2: lensK2,
                zoom: lensZoom,
                upscalerEnabled: upscalerEnabled ? 1 : 0,
                sharpness: sharpness,
                texelX: 1.0 / max(1.0, Float(w)),
                texelY: 1.0 / max(1.0, Float(h))
            )
            let cmd = commandQueue.makeCommandBuffer()!
            let enc = cmd.makeRenderCommandEncoder(descriptor: rpd)!
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentTexture(metalTex, index: 0)
            enc.setFragmentBytes(&params, length: MemoryLayout<StereoShaderParams>.size, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
        }
    }
}
