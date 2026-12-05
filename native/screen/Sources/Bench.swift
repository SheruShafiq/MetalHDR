import Foundation
import Metal
import QuartzCore

// MetalHDR --bench: how much MetalHDR slows a GPU-heavy game, without a screen or
// window. A synthetic "game" renders as fast as it can, alone and then while
// MetalHDR's per-frame work runs at the display's refresh rate: the capture landing
// in memory (a copy standing in for ScreenCaptureKit), MetalHDR's passes, and the
// compositor reading the overlay. Prints JSON with the game's frame times.
enum Bench {
    static let gameShader = """
    #include <metal_stdlib>
    using namespace metal;
    struct VO { float4 pos [[position]]; };
    vertex VO gvs(uint vid [[vertex_id]]) { float2 p = float2((vid << 1) & 2, vid & 2); VO o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o; }
    fragment half4 gfs(VO in [[stage_in]], texture2d<half> t [[texture(0)]], constant float &k [[buffer(0)]]) {
      constexpr sampler s(filter::linear, address::repeat);
      float2 uv = in.pos.xy / float2(t.get_width(), t.get_height());
      half4 a = 0;
      for (int i = 0; i < 10; i++) {
        float2 o = float2(sin(float(i) * 1.7 + k), cos(float(i) * 2.3)) * 0.01 * float(i);
        a += t.sample(s, uv + o);
        a = a * half(0.95) + half4(sin(float(a.x) * 3.0 + k));
      }
      return a * half(0.1);
    }
    fragment half4 comp(VO in [[stage_in]], texture2d<half> t [[texture(0)]]) { return t.read(uint2(in.pos.xy)); }
    """

    static func run(seconds: Double = 4) -> Int32 {
        let gpu = ScreenGPU.shared, dev = gpu.device
        let lib = try! dev.makeLibrary(source: gameShader, options: nil)
        func pipe(_ f: String) -> MTLRenderPipelineState {
            let p = MTLRenderPipelineDescriptor()
            p.vertexFunction = lib.makeFunction(name: "gvs"); p.fragmentFunction = lib.makeFunction(name: f)
            p.colorAttachments[0].pixelFormat = .rgba16Float
            return try! dev.makeRenderPipelineState(descriptor: p)
        }
        let gamePipe = pipe("gfs"), compPipe = pipe("comp")
        let mode = CGDisplayCopyDisplayMode(CGMainDisplayID())
        let W = mode?.pixelWidth ?? 3456, H = mode?.pixelHeight ?? 2234, hz = max(mode?.refreshRate ?? 120, 60)
        func tex(_ f: MTLPixelFormat = .rgba16Float) -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: W, height: H, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]; d.storageMode = .private
            return dev.makeTexture(descriptor: d)!
        }
        let gameSrc = tex(), gameOut = tex(), screenSrc = tex(), cap = tex(), overlay = tex(), composed = tex()
        let gameQueue = dev.makeCommandQueue()!

        // Content for MetalHDR: a window of an app with HDR on across the whole screen.
        var s = StoreData.initialDefaults; s.brightnessAuto = true
        let env = ProcessInfo.processInfo.environment
        if env["BENCH_DEBAND"] == "0" { s.deband = false }
        if env["BENCH_SPEC"] == "0" { s.specularPop = 0 }
        if env["BENCH_HDR"] == "0" { s.hdr = false }
        let prof = DisplaySession.profile(s, LiveDisplay(linear: 0.5, edrPotential: 16))
        let off = Look.off
        let rects = [MaskRect(r: SIMD4(0, 0, Float(W), Float(H)), idx: 1, radius: 0)]
        let pipeline = ScreenPipeline()

        func draw(_ cmd: MTLCommandBuffer, _ p: MTLRenderPipelineState, _ src: MTLTexture, _ dst: MTLTexture, _ k: Float = 0) {
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = dst; rp.colorAttachments[0].loadAction = .dontCare; rp.colorAttachments[0].storeAction = .store
            let e = cmd.makeRenderCommandEncoder(descriptor: rp)!
            e.setRenderPipelineState(p); e.setFragmentTexture(src, index: 0)
            var kk = k; e.setFragmentBytes(&kk, length: 4, index: 0)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); e.endEncoding()
        }

        func measure(withHDR: Bool) -> [String: Any] {
            let stop = CACurrentMediaTime() + seconds
            var hdrFrames = 0, hdrMs: [Double] = []
            let lock = NSLock()
            var timer: DispatchSourceTimer?
            if withHDR {
                let q = DispatchQueue(label: "bench.hdr", qos: .userInteractive)
                let t = DispatchSource.makeTimerSource(queue: q)
                t.schedule(deadline: .now(), repeating: 1.0 / hz)
                t.setEventHandler {
                    // What happens for each new screen frame: the capture lands, MetalHDR
                    // processes it, the compositor blends the overlay over the screen.
                    let cmd = gpu.queue.makeCommandBuffer()!
                    draw(cmd, compPipe, screenSrc, cap)
                    pipeline.encode(cap: cap, linear: true, rects: rects, profiles: [off, prof], active: true, showMask: false, target: overlay, cmd: cmd)
                    draw(cmd, compPipe, overlay, composed)
                    cmd.addCompletedHandler { c in lock.withLock { hdrFrames += 1; hdrMs.append((c.gpuEndTime - c.gpuStartTime) * 1000) } }
                    cmd.commit()
                }
                t.resume(); timer = t
            }
            let sem = DispatchSemaphore(value: 2)
            var frames = 0, k: Float = 0
            let t0 = CACurrentMediaTime()
            while CACurrentMediaTime() < stop {
                sem.wait()
                let cmd = gameQueue.makeCommandBuffer()!
                k += 0.01
                for _ in 0..<24 { draw(cmd, gamePipe, gameSrc, gameOut, k) }
                cmd.addCompletedHandler { _ in sem.signal() }
                cmd.commit(); frames += 1
            }
            for _ in 0..<2 { sem.wait() }
            for _ in 0..<2 { sem.signal() }
            timer?.cancel()
            let el = CACurrentMediaTime() - t0
            let sorted = lock.withLock { hdrMs.sorted() }
            var r: [String: Any] = ["gameFps": (Double(frames) / el * 10).rounded() / 10, "gameMsPerFrame": (el / Double(frames) * 1000 * 100).rounded() / 100]
            if withHDR {
                r["hdrFramesPerSec"] = (Double(hdrFrames) / el).rounded()
                r["hdrGpuMsMedian"] = sorted.isEmpty ? 0 : (sorted[sorted.count / 2] * 100).rounded() / 100
            }
            return r
        }
        if env["BENCH_ISOLATED"] == "1" {   // MetalHDR's own passes alone, back to back
            var ms: [Double] = []
            for _ in 0..<120 {
                let cmd = gpu.queue.makeCommandBuffer()!
                pipeline.encode(cap: cap, linear: true, rects: rects, profiles: [off, prof], active: true, showMask: false, target: overlay, cmd: cmd)
                cmd.commit(); cmd.waitUntilCompleted(); ms.append((cmd.gpuEndTime - cmd.gpuStartTime) * 1000)
            }
            ms = Array(ms.dropFirst(20)).sorted()
            print(jsonString(["gpuMsMedian": (ms[ms.count / 2] * 1000).rounded() / 1000, "gpuMsMin": (ms[0] * 1000).rounded() / 1000]))
            return 0
        }
        _ = measure(withHDR: false)   // warm up
        let alone = measure(withHDR: false), with = measure(withHDR: true)
        let added = (with["gameMsPerFrame"] as! Double) - (alone["gameMsPerFrame"] as! Double)
        print(jsonString(["size": [W, H], "hz": hz, "alone": alone, "withMetalHDR": with, "addedMsPerGameFrame": (added * 100).rounded() / 100,
                          "gameSlowdownPercent": (added / (alone["gameMsPerFrame"] as! Double) * 1000).rounded() / 10]))
        return 0
    }
}
