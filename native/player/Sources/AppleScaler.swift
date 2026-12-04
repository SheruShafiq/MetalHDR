import CoreMedia
import CoreVideo
import Metal
import VideoToolbox

// Apple's real-time video super resolution (VideoToolbox
// VTLowLatencySuperResolutionScaler, macOS 26+): a network trained on
// compressed video, run on the Neural Engine / GPU. Measured on an M5 Pro:
// 360p -> 720p 0.5 ms, 480p -> 960p 1.1 ms, 720p -> 1080p 2.1 ms.
//
// Limits (macOS 27): sources up to 1280 px on either side; factors 1.5x, 2x
// and 4x, not all for every size (720p: 1.5x only; 480p: 1.5x or 2x). 1080p
// and larger aren't supported, so the player uses its own upscaler for those.
//
// It's inserted into the player's Metal command buffer, so there's no CPU
// round trip. Frames are copied into buffers with the layout it asks for
// (its source buffers have extra padding pixels on the right / bottom).
final class AppleScaler {
    typealias Config = VTLowLatencySuperResolutionScalerConfiguration

    static var supported: Bool { Config.isSupported }

    // Largest factor that doesn't overshoot the wanted ratio (else the smallest).
    static func factor(width: Int, height: Int, ratio: Double) -> Float? {
        guard supported, ratio >= appleMin else { return nil }
        let fs = Config.supportedScaleFactors(frameWidth: width, frameHeight: height).sorted()
        guard !fs.isEmpty else { return nil }
        return fs.last(where: { Double($0) <= ratio + 0.05 }) ?? fs.first
    }

    private struct Key: Equatable { let w: Int, h: Int, f: Float }
    private var key: Key?
    private var processor: VTFrameProcessor?
    private var srcPool: CVPixelBufferPool?
    private var dstPool: CVPixelBufferPool?
    private(set) var lastError: String?
    private var failedKey: Key?

    private func pool(_ attrs: [String: Any]) -> CVPixelBufferPool? {
        var a = attrs
        a[kCVPixelBufferMetalCompatibilityKey as String] = true
        a[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
        var p: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary, a as CFDictionary, &p)
        return p
    }

    private func ensure(_ k: Key) -> Bool {
        if key == k, processor != nil { return true }
        if failedKey == k { return false }
        processor?.endSession()
        processor = nil
        let cfg = Config(frameWidth: k.w, frameHeight: k.h, scaleFactor: k.f)
        let p = VTFrameProcessor()
        do {
            try p.startSession(configuration: cfg)
        } catch {
            lastError = "\(error)"; failedKey = k; return false
        }
        guard let sp = pool(cfg.sourcePixelBufferAttributes), let dp = pool(cfg.destinationPixelBufferAttributes) else {
            lastError = "pixel buffer pools"; failedKey = k; return false
        }
        processor = p; srcPool = sp; dstPool = dp; key = k; lastError = nil
        return true
    }

    // Encodes: copy `src` (420v) into a scaler-shaped buffer, then the scaler.
    // Returns the scaled 420v buffer (valid once `cmd` completes), or nil.
    func encode(_ src: CVPixelBuffer, factor: Float, pts: CMTime, cmd: MTLCommandBuffer, textures: TextureCache) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src)
        guard CVPixelBufferGetPixelFormatType(src) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              ensure(Key(w: w, h: h, f: factor)), let processor, let srcPool, let dstPool else { return nil }
        var inBuf: CVPixelBuffer?, outBuf: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, srcPool, &inBuf)
        CVPixelBufferPoolCreatePixelBuffer(nil, dstPool, &outBuf)
        guard let inBuf, let outBuf else { lastError = "out of buffers"; return nil }
        CVBufferPropagateAttachments(src, inBuf)
        // Blit both planes (the pool buffer is wider / taller by its padding).
        guard let blit = cmd.makeBlitCommandEncoder() else { return nil }
        for plane in 0..<2 {
            guard let s = textures.texture(src, plane: plane), let d = textures.texture(inBuf, plane: plane) else { blit.endEncoding(); return nil }
            blit.copy(from: s, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: s.width, height: s.height, depth: 1),
                      to: d, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
        }
        blit.endEncoding()
        guard let sf = VTFrameProcessorFrame(buffer: inBuf, presentationTimeStamp: pts),
              let df = VTFrameProcessorFrame(buffer: outBuf, presentationTimeStamp: pts) else { lastError = "frame"; return nil }
        processor.process(with: cmd, parameters: VTLowLatencySuperResolutionScalerParameters(sourceFrame: sf, destinationFrame: df))
        CVBufferPropagateAttachments(src, outBuf)
        return outBuf
    }

    func reset() { processor?.endSession(); processor = nil; key = nil; failedKey = nil }
    deinit { processor?.endSession() }
}

// CVPixelBuffer planes as Metal textures. Textures are retained by the caller
// until the command buffer that uses them completes.
final class TextureCache {
    let cache: CVMetalTextureCache
    private(set) var inFlight: [CVMetalTexture] = []

    init(device: MTLDevice) {
        var c: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &c)
        cache = c!
    }

    func texture(_ pb: CVPixelBuffer, plane: Int) -> MTLTexture? {
        let w = CVPixelBufferGetWidthOfPlane(pb, plane), h = CVPixelBufferGetHeightOfPlane(pb, plane)
        let f = CVPixelBufferGetPixelFormatType(pb)
        let tenBit = f == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || f == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let fmt: MTLPixelFormat = plane == 0 ? (tenBit ? .r16Unorm : .r8Unorm) : (tenBit ? .rg16Unorm : .rg8Unorm)
        var t: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, fmt, w, h, plane, &t) == kCVReturnSuccess, let t else { return nil }
        inFlight.append(t)
        return CVMetalTextureGetTexture(t)
    }

    // Hands the textures made since the last call to `cmd`, released when it completes.
    func retain(until cmd: MTLCommandBuffer) {
        let held = inFlight
        inFlight = []
        cmd.addCompletedHandler { _ in _ = held }
    }

    func flush() { CVMetalTextureCacheFlush(cache, 0) }
}
