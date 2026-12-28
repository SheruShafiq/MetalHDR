import CoreMedia
import QuartzCore
import CoreVideo
import Metal
import simd

struct YuvU { var size: SIMD2<Float>; var fullRange: Float; var kr: Float; var kb: Float; var bits: Float; var transfer: Float = 0; var pad: Float = 0 }
struct CleanU { var deblock: Float; var deband: Float; var debandThr: Float; var debandRadius: Float }
struct UpU { var srcSize: SIMD2<Float>; var dstSize: SIMD2<Float> }
struct NnU { var srcSize: SIMD2<Float>; var gain: Float; var pad: Float = 0 }
struct FinalU {
    var outSize: SIMD2<Float>
    var upscaled: Float, view: Float, sharpen: Float, hdr: Float, gamma: Float, paperWhite: Float, pRel: Float, peak: Float
    var saturation: Float, colorMix: Float, wideColor: Float, specPop: Float
    var pad = SIMD2<Float>(0, 0)
}

// What the last frame did (for the HUD / tests).
struct RenderStats {
    var source = (0, 0), output = (0, 0)
    var level = 0
    var upscaler = "none"     // none | classic | apple 2x | ArtCNN C4F16 (ANE) | ...
    var appleError: String?
    var neuralError: String?
    var neuralMs = 0.0        // the network's own time (CPU wall clock, blocking)
    var curve: LookOnDisplay?
}

// The frame pipeline (see Shaders.swift): [Apple super resolution] -> CLEAN ->
// LUM -> [network 2x (Core ML) -> NNMERGE] -> [EASU / Catmull-Rom] -> FINAL
// into an rgba16Float target.
final class Renderer {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let textures: TextureCache
    let scaler = AppleScaler()
    let neural: NeuralScaler
    private let pClean, pLum, pUp, pResample, pFinal, pNnLuma, pNnMerge: MTLRenderPipelineState
    private var cleanTex, lumTex, upTex, nnTex: MTLTexture?
    private(set) var stats = RenderStats()
    var appleChroma = ProcessInfo.processInfo.environment["METALHDR_APPLE_CHROMA"] == "1" // testing: use the scaler's own colour

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice(), targetFormat: MTLPixelFormat = .rgba16Float) throws {
        guard let device, let queue = device.makeCommandQueue() else { throw NSError(domain: "MetalHDR", code: 1, userInfo: [NSLocalizedDescriptionKey: "no Metal device"]) }
        self.device = device
        self.queue = queue
        textures = TextureCache(device: device)
        neural = NeuralScaler(device: device)
        let lib = try device.makeLibrary(source: metalShaderSource, options: nil)
        func pipe(_ fn: String, _ fmt: MTLPixelFormat) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: "vs")
            d.fragmentFunction = lib.makeFunction(name: fn)
            d.colorAttachments[0].pixelFormat = fmt
            return try device.makeRenderPipelineState(descriptor: d)
        }
        pClean = try pipe("clean", .rgba16Float)
        pLum = try pipe("lum", .r16Float)
        pUp = try pipe("upscale", .rgba16Float)
        pResample = try pipe("resample", .rgba16Float)
        pFinal = try pipe("final_", targetFormat)
        pNnLuma = try pipe("nnluma", .r16Float)
        pNnMerge = try pipe("nnmerge", .rgba16Float)
    }

    private func tex(_ t: inout MTLTexture?, _ w: Int, _ h: Int, _ fmt: MTLPixelFormat) -> MTLTexture {
        if let t, t.width == w, t.height == h, t.pixelFormat == fmt { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        t = device.makeTexture(descriptor: d)
        return t!
    }

    private func pass(_ cmd: MTLCommandBuffer, _ target: MTLTexture, _ p: MTLRenderPipelineState, _ setup: (MTLRenderCommandEncoder) -> Void) {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        guard let e = cmd.makeRenderCommandEncoder(descriptor: rp) else { return }
        e.setRenderPipelineState(p)
        setup(e)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.endEncoding()
    }

    static func yuvU(_ pb: CVPixelBuffer) -> YuvU {
        let f = CVPixelBufferGetPixelFormatType(pb)
        let full = f == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || f == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let ten = f == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || f == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let m = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) as? String
        let tf = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil) as? String
        let transfer: Float = tf == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) ? 1 : tf == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) ? 2 : 0
        let size = SIMD2(Float(CVPixelBufferGetWidth(pb)), Float(CVPixelBufferGetHeight(pb)))
        if m == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) || (m == nil && transfer > 0) {
            return YuvU(size: size, fullRange: full ? 1 : 0, kr: 0.2627, kb: 0.0593, bits: ten ? 10 : 8, transfer: transfer)
        }
        // BT.601 for SD sources that say so (or say nothing and are SD), else BT.709.
        let is601 = m == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) || m == (kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String)
            || (m == nil && CVPixelBufferGetHeight(pb) < 720)
        return YuvU(size: size, fullRange: full ? 1 : 0,
                    kr: is601 ? 0.299 : 0.2126, kb: is601 ? 0.114 : 0.0722, bits: ten ? 10 : 8, transfer: transfer)
    }

    // Encodes one frame into `target` (whose size is the output size).
    func encode(frame: CVPixelBuffer, pts: CMTime, target: MTLTexture, settings s: Settings, live: LiveDisplay?, cmd: MTLCommandBuffer) {
        let sw = CVPixelBufferGetWidth(frame), sh = CVPixelBufferGetHeight(frame)
        let ow = target.width, oh = target.height
        var st = RenderStats(source: (sw, sh), output: (ow, oh))
        let level = vsrLevel(s.vsr, srcHeight: sh)
        let vsr = vsrLevels[level]
        st.level = level
        let upscale = level > 0 && Double(ow) >= Double(sw) * upscaleMin && Double(oh) >= Double(sh) * upscaleMin
        let ratio = min(Double(ow) / Double(sw), Double(oh) / Double(sh))

        // The network (always 2x, then scaled to the output), if it's loaded.
        var nn: NeuralScaler.Instance? = nil
        if upscale, s.upscaler == "neural", let model = vsr.model, sw * sh <= neuralMaxPixels,
           Double(ow) >= Double(sw) * neuralMin, Double(oh) >= Double(sh) * neuralMin {
            nn = neural.instance(model: model, width: sw, height: sh, units: s.neuralUnits)
            st.neuralError = neural.lastError
        }

        // 1. Apple's super resolution on the decoded frame.
        var input = frame
        var apple = false
        if upscale, nn == nil, s.upscaler == "apple", let f = AppleScaler.factor(width: sw, height: sh, ratio: ratio),
           let scaled = scaler.encode(frame, factor: f, pts: pts, cmd: cmd, textures: textures) {
            input = scaled
            apple = true
            st.upscaler = "apple \(f == f.rounded() ? String(Int(f)) : String(f))x"
        } else if nn != nil, let model = vsr.model {
            let name = model.replacingOccurrences(of: "artcnn_", with: "").replacingOccurrences(of: "_", with: " ").uppercased()
            st.upscaler = "ArtCNN \(name) (\(s.neuralUnits == "gpu" ? "GPU" : "Neural Engine"))"
        } else if upscale {
            st.upscaler = "classic"
        }
        st.appleError = scaler.lastError
        let iw = CVPixelBufferGetWidth(input), ih = CVPixelBufferGetHeight(input)

        guard let ayT = textures.texture(input, plane: 0), let acT = textures.texture(input, plane: 1),
              let oyT = textures.texture(frame, plane: 0), let ocT = textures.texture(frame, plane: 1) else { return }
        // Apple's scaler: brightness from its output, colour from the decoded frame.
        // Its own colour is visibly washed out (measured: 1.2-1.6 dB worse than
        // Lanczos on U/V, and colour fringes on black-and-white text), while
        // its brightness detail is on par. Chroma is sampled by position, so
        // the planes don't need matching sizes.
        let yT = ayT, cT = apple && !appleChroma ? ocT : acT
        var yu = Renderer.yuvU(input)
        var ou = Renderer.yuvU(frame)

        // 2. CLEAN (at the scaled size when Apple's scaler ran). HDR films are 10-bit and
        // lightly compressed: no deblock or deband, which would convert 13 pixels for each one.
        let hdrFilm = yu.transfer > 0
        let clean = tex(&cleanTex, iw, ih, .rgba16Float)
        var cu = CleanU(deblock: hdrFilm ? 0 : apple ? vsr.appleDeblock : nn != nil ? vsr.nnDeblock : vsr.deblock, deband: s.hdr && s.deband && !hdrFilm ? 1 : 0,
                        debandThr: 3.0 / 255.0, debandRadius: Float(max(4, 16 * Double(ih) / 1080)))
        // With the network, CLEAN and its input are done first (their own
        // command buffer, waited for), then the network runs, then the rest.
        let first = nn != nil ? (queue.makeCommandBuffer() ?? cmd) : cmd
        pass(first, clean, pClean) { e in
            e.setFragmentTexture(yT, index: 0); e.setFragmentTexture(cT, index: 1)
            e.setFragmentBytes(&yu, length: MemoryLayout<YuvU>.stride, index: 0)
            e.setFragmentBytes(&cu, length: MemoryLayout<CleanU>.stride, index: 1)
        }
        var nnU = NnU(srcSize: SIMD2(Float(iw), Float(ih)), gain: vsr.nnGain)
        var nnOut: MTLTexture? = nil
        if let nn, first !== cmd {
            pass(first, nn.inTex, pNnLuma) { e in
                e.setFragmentTexture(clean, index: 0)
                e.setFragmentBytes(&nnU, length: MemoryLayout<NnU>.stride, index: 0)
            }
            first.commit()
            first.waitUntilCompleted()
            let t0 = CACurrentMediaTime()
            do {
                try nn.run()
                st.neuralMs = (CACurrentMediaTime() - t0) * 1000
                nnOut = nn.outTex
            } catch {
                st.neuralError = error.localizedDescription
                st.upscaler = "classic"
            }
        }

        // 3. LUM (Specular pop).
        let specPop = s.hdr ? Float(s.specularPop / 100) : 0
        let lumT = tex(&lumTex, (iw + 15) / 16, (ih + 15) / 16, .r16Float)
        if s.hdr { pass(cmd, lumT, pLum) { e in e.setFragmentTexture(clean, index: 0) } }   // Specular pop and the frame's mean brightness

        // 4. Upscale to the output size.
        var up: MTLTexture? = nil
        if upscale {
            // The network's 2x picture: its luma, colour from CLEAN.
            var src = clean, srcW = iw, srcH = ih
            if let nnOut {
                let m = tex(&nnTex, iw * 2, ih * 2, .rgba16Float)
                pass(cmd, m, pNnMerge) { e in
                    e.setFragmentTexture(nnOut, index: 0); e.setFragmentTexture(clean, index: 1)
                    e.setFragmentBytes(&nnU, length: MemoryLayout<NnU>.stride, index: 0)
                }
                src = m; srcW = iw * 2; srcH = ih * 2
            }
            let u = tex(&upTex, ow, oh, .rgba16Float)
            var uu = UpU(srcSize: SIMD2(Float(srcW), Float(srcH)), dstSize: SIMD2(Float(ow), Float(oh)))
            let easu = Double(ow) >= Double(srcW) * upscaleMin
            pass(cmd, u, easu ? pUp : pResample) { e in
                e.setFragmentTexture(src, index: 0)
                e.setFragmentBytes(&uu, length: MemoryLayout<UpU>.stride, index: 0)
            }
            up = u
        }

        // 5. FINAL: sharpen + inverse tone mapping -> target.
        let cp = lookFor(s, live)
        st.curve = cp
        var fu = FinalU(outSize: SIMD2(Float(ow), Float(oh)), upscaled: upscale ? 1 : 0,
                        view: ["split": 1, "edr-test": 2][s.view] ?? 0, sharpen: apple ? vsr.appleSharpen : nnOut != nil ? vsr.nnSharpen : vsr.sharpen, hdr: s.hdr ? 1 : 0,
                        gamma: 0, paperWhite: 0, pRel: 0, peak: 0, saturation: 0, colorMix: 0, wideColor: 0, specPop: 0)   // the look's own buffer has these
        pass(cmd, target, pFinal) { e in
            e.setFragmentTexture(clean, index: 0)
            e.setFragmentTexture(up ?? clean, index: 1)
            e.setFragmentTexture(lumT, index: 2)
            e.setFragmentTexture(oyT, index: 3); e.setFragmentTexture(ocT, index: 4)
            e.setFragmentBytes(&fu, length: MemoryLayout<FinalU>.stride, index: 0)
            e.setFragmentBytes(&ou, length: MemoryLayout<YuvU>.stride, index: 1)
            var lk = cp.look
            lk.specPop = specPop
            e.setFragmentBytes(&lk, length: MemoryLayout<Look>.stride, index: 2)
        }
        textures.retain(until: cmd)
        stats = st
    }
}
