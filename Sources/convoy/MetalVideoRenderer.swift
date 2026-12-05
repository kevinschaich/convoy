import CoreVideo
import Metal
import QuartzCore

/// Draws decoded frames itself, so brightness is under the app's control. macOS's video layer shows
/// high-dynamic-range video at absolute brightness, which puts a desktop's ordinary white at about 100
/// nits: dim beside the viewer's own screen. This maps ordinary white to the screen's white, whatever
/// its brightness, and lets anything brighter go above it.
final class MetalVideoRenderer {
    let layer = CAMetalLayer()

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let sampler: MTLSamplerState
    private var textureCache: CVMetalTextureCache?
    private var reportedUnknownCurve = false

    /// The brightness ScreenCaptureKit gives ordinary white in its high-dynamic-range picture, as a
    /// fraction of the PQ curve's 10,000 nits. Measured with the probe's colour chart: white arrives as
    /// level 520 of 1023, which is 100 nits, and twice and four times white as 200 and 400.
    private static let whiteLevel = 100.0 / 10_000.0

    private struct Uniforms {
        /// 1 for the PQ tone curve (high dynamic range), 0 for the sRGB curve.
        var usesPQ: Float
        /// What ordinary white is multiplied to, so it lands on 1.0, the screen's white.
        var whiteScale: Float
        /// 1 when the picture's colours are Rec. 709 and need mapping into Display P3.
        var convertsFrom709: Float
        /// Fills the struct to the 16 bytes the shader reads.
        var padding: Float = 0
    }

    private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct VertexOut { float4 position [[position]]; float2 uv; };
        struct Uniforms { float usesPQ; float whiteScale; float convertsFrom709; float padding; };

        vertex VertexOut vertexMain(uint vertexID [[vertex_id]]) {
            float2 corners[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
            VertexOut out;
            out.position = float4(corners[vertexID], 0, 1);
            out.uv = float2((corners[vertexID].x + 1) / 2, 1 - (corners[vertexID].y + 1) / 2);
            return out;
        }

        float3 pqToLinear(float3 signal) {
            const float m1 = 0.1593017578125, m2 = 78.84375, c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875;
            float3 power = pow(max(signal, 0.0), float3(1.0 / m2));
            return pow(max(power - c1, 0.0) / (c2 - c3 * power), float3(1.0 / m1));
        }

        float3 srgbToLinear(float3 signal) {
            float3 value = max(signal, 0.0);
            return mix(value / 12.92, pow((value + 0.055) / 1.055, float3(2.4)), step(0.04045, value));
        }

        fragment float4 fragmentMain(VertexOut in [[stage_in]], texture2d<float> luma [[texture(0)]],
                                     texture2d<float> chroma [[texture(1)]], sampler samples [[sampler(0)]],
                                     constant Uniforms &uniforms [[buffer(0)]]) {
            // Ten-bit samples sit in the top bits of sixteen.
            const float tenBit = 65535.0 / 65472.0;
            float y = luma.sample(samples, in.uv).r * tenBit;
            float2 c = chroma.sample(samples, in.uv).rg * tenBit - float2(512.0 / 1023.0);
            float3 signal = float3(y + 1.5748 * c.y, y - 0.1873 * c.x - 0.4681 * c.y, y + 1.8556 * c.x);
            float3 linear = uniforms.usesPQ > 0.5 ? pqToLinear(signal) * uniforms.whiteScale : srgbToLinear(signal);
            if (uniforms.convertsFrom709 > 0.5) {
                linear = float3(dot(float3(0.8225, 0.1774, 0.0), linear), dot(float3(0.0332, 0.9669, 0.0), linear),
                                dot(float3(0.0171, 0.0724, 0.9108), linear));
            }
            return float4(linear, 1.0);
        }
        """

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let commandQueue = device.makeCommandQueue(),
            let library = try? device.makeLibrary(source: MetalVideoRenderer.shaderSource, options: nil)
        else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "vertexMain")
        descriptor.fragmentFunction = library.makeFunction(name: "fragmentMain")
        descriptor.colorAttachments[0].pixelFormat = .rgba16Float
        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor),
            let sampler = device.makeSamplerState(descriptor: samplerDescriptor)
        else { return nil }
        self.device = device
        self.commandQueue = commandQueue
        self.pipeline = pipeline
        self.sampler = sampler
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)

        layer.device = device
        layer.pixelFormat = .rgba16Float
        layer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        layer.wantsExtendedDynamicRangeContent = true
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
    }

    /// The format frames must be decoded to for this renderer: 10-bit, full colour resolution, full range.
    static let pixelFormat = kCVPixelFormatType_444YpCbCr10BiPlanarFullRange

    /// Call on the main thread, once per screen refresh.
    func render(_ image: CVPixelBuffer) {
        guard let drawable = layer.nextDrawable(), let commands = commandQueue.makeCommandBuffer(),
            draw(image, into: drawable.texture, commands: commands)
        else { return }
        commands.present(drawable)
        commands.commit()
    }

    private func draw(_ image: CVPixelBuffer, into target: MTLTexture, commands: MTLCommandBuffer) -> Bool {
        guard CVPixelBufferGetPixelFormatType(image) == MetalVideoRenderer.pixelFormat, let textureCache,
            let luma = texture(image, plane: 0, format: .r16Unorm, cache: textureCache),
            let chroma = texture(image, plane: 1, format: .rg16Unorm, cache: textureCache)
        else { return false }

        let transfer = CVBufferCopyAttachment(image, kCVImageBufferTransferFunctionKey, nil) as? String
        let primaries = CVBufferCopyAttachment(image, kCVImageBufferColorPrimariesKey, nil) as? String
        let usesPQ = transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        // Convoy's server sends PQ for high dynamic range and the sRGB curve otherwise. Any other curve
        // would be drawn with the wrong brightness, so it is reported instead of passing unnoticed.
        let known = [kCVImageBufferTransferFunction_sRGB, kCVImageBufferTransferFunction_ITU_R_709_2].map { $0 as String }
        if !usesPQ, let transfer, !known.contains(transfer), !reportedUnknownCurve {
            reportedUnknownCurve = true
            FileHandle.standardError.write(Data("renderer: unexpected tone curve \(transfer); brightness will be wrong\n".utf8))
        }
        var uniforms = Uniforms(
            usesPQ: usesPQ ? 1 : 0, whiteScale: Float(1 / MetalVideoRenderer.whiteLevel),
            convertsFrom709: primaries == (kCVImageBufferColorPrimaries_P3_D65 as String) ? 0 : 1)

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return false }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(luma, index: 0)
        encoder.setFragmentTexture(chroma, index: 1)
        encoder.setFragmentSamplerState(sampler, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return true
    }

    private func texture(_ image: CVPixelBuffer, plane: Int, format: MTLPixelFormat, cache: CVMetalTextureCache) -> MTLTexture? {
        var wrapped: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, image, nil, format, CVPixelBufferGetWidthOfPlane(image, plane),
            CVPixelBufferGetHeightOfPlane(image, plane), plane, &wrapped)
        return wrapped.flatMap(CVMetalTextureGetTexture)
    }
}
