import CoreML
import CoreVideo
import Foundation
import Metal

// The extension's neural upscalers (ArtCNN, extension/models/*.json) as Core ML
// programs (native/player/models/*.mlpackage, made by tools/make_coreml.py),
// run on the Neural Engine or the GPU.
//
// The Neural Engine only runs fixed shapes, so each package has one function
// per common frame size ("s720x1280"); a frame is padded up to the smallest
// one it fits. Input and output are IOSurface-backed half-float buffers that
// Metal writes and reads directly (no copies).
//
// Loading takes 30-200 ms, so it happens in the background; until a model is
// ready (or if it fails) the renderer uses the classic upscaler, as the
// extension does.
final class NeuralScaler {
    struct Key: Hashable { let model: String; let fn: String; let units: String }

    final class Instance {
        let model: MLModel
        let h: Int, w: Int
        let input: CVPixelBuffer, output: CVPixelBuffer
        let inTex: MTLTexture, outTex: MTLTexture
        let provider: MLFeatureProvider
        let options: MLPredictionOptions
        init(model: MLModel, h: Int, w: Int, device: MTLDevice) throws {
            self.model = model; self.h = h; self.w = w
            func buffer(_ w: Int, _ h: Int) throws -> CVPixelBuffer {
                var p: CVPixelBuffer?
                let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true]
                guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_OneComponent16Half, attrs as CFDictionary, &p) == kCVReturnSuccess, let p else { throw PlayerError("can't allocate a \(w)x\(h) buffer") }
                return p
            }
            func texture(_ pb: CVPixelBuffer, _ usage: MTLTextureUsage) throws -> MTLTexture {
                guard let s = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { throw PlayerError("no IOSurface") }
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb), mipmapped: false)
                d.usage = usage
                guard let t = device.makeTexture(descriptor: d, iosurface: s, plane: 0) else { throw PlayerError("can't wrap the buffer for Metal") }
                return t
            }
            input = try buffer(w, h)
            output = try buffer(w * 2, h * 2)
            inTex = try texture(input, [.renderTarget, .shaderRead])
            outTex = try texture(output, [.shaderRead])
            let x = MLMultiArray(pixelBuffer: input, shape: [1, 1, NSNumber(value: h), NSNumber(value: w)])
            let o = MLMultiArray(pixelBuffer: output, shape: [1, 1, NSNumber(value: h * 2), NSNumber(value: w * 2)])
            provider = try MLDictionaryFeatureProvider(dictionary: ["y": MLFeatureValue(multiArray: x)])
            options = MLPredictionOptions()
            options.outputBackings = ["luma2x": o]
        }
        // Runs the network (blocking); input must be written already.
        func run() throws { _ = try model.prediction(from: provider, options: options) }
    }

    private let device: MTLDevice
    private var instances: [Key: Instance] = [:]
    private var loading: Set<Key> = []
    private var failed: [Key: String] = [:]
    private var functions: [String: [(h: Int, w: Int)]] = [:]   // model -> sizes it has
    private let lock = NSLock()
    var onReady: (() -> Void)?
    var waitForLoad = false   // tests: load synchronously instead of falling back meanwhile
    private(set) var lastError: String?

    init(device: MTLDevice) { self.device = device }

    // Where the compiled models are: the app's Resources/models (build.sh
    // compiles them), else compiled on first use from native/player/models.
    static let modelsDir: URL? = {
        if let r = Bundle.main.resourceURL?.appendingPathComponent("models"), FileManager.default.fileExists(atPath: r.path) { return r }
        if let e = ProcessInfo.processInfo.environment["METALHDR_MODELS"] { return URL(fileURLWithPath: e) }
        return nil
    }()

    private static func compiledURL(_ name: String) throws -> URL {
        guard let dir = modelsDir else { throw PlayerError("no models folder") }
        let c = dir.appendingPathComponent("\(name).mlmodelc")
        if FileManager.default.fileExists(atPath: c.path) { return c }
        let pkg = dir.appendingPathComponent("\(name).mlpackage")
        guard FileManager.default.fileExists(atPath: pkg.path) else { throw PlayerError("model \(name) not found") }
        let cache = Prepare.cacheDir.appendingPathComponent("models", isDirectory: true)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let dst = cache.appendingPathComponent("\(name).mlmodelc")
        let src = (try? FileManager.default.attributesOfItem(atPath: pkg.path)[.modificationDate] as? Date) ?? .distantPast
        if let d = try? FileManager.default.attributesOfItem(atPath: dst.path)[.modificationDate] as? Date, d >= src { return dst }
        let tmp = try syncAwait { try await MLModel.compileModel(at: pkg) }
        try? FileManager.default.removeItem(at: dst)
        try FileManager.default.moveItem(at: tmp, to: dst)
        return dst
    }

    // Compiles every .mlpackage in `src` into `dst` (build.sh).
    static func compileAll(from src: URL, to dst: URL) throws {
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        for f in try FileManager.default.contentsOfDirectory(at: src, includingPropertiesForKeys: nil) where f.pathExtension == "mlpackage" {
            let out = dst.appendingPathComponent(f.deletingPathExtension().lastPathComponent + ".mlmodelc")
            let tmp = try syncAwait { try await MLModel.compileModel(at: f) }
            try? FileManager.default.removeItem(at: out)
            try FileManager.default.moveItem(at: tmp, to: out)
        }
    }

    // The sizes a model has (its function names).
    private func sizes(_ name: String, _ url: URL) throws -> [(h: Int, w: Int)] {
        if let s = lock.withLock({ functions[name] }) { return s }
        let names = try syncAwait { try await MLModelAsset(url: url).functionNames }
        let s = names.compactMap { n -> (h: Int, w: Int)? in
            let p = n.dropFirst().split(separator: "x").compactMap { Int($0) }
            return n.hasPrefix("s") && p.count == 2 ? (p[0], p[1]) : nil
        }
        lock.withLock { functions[name] = s }
        return s
    }

    // The network for a w x h frame, if it's loaded. Starts loading it otherwise.
    func instance(model name: String, width: Int, height: Int, units: String) -> Instance? {
        let fnKey = Key(model: name, fn: "?\(width)x\(height)", units: units)
        if let e = lock.withLock({ failed[fnKey] }) { lastError = e; return nil }
        let load = { [self] () throws -> Instance in
            let url = try NeuralScaler.compiledURL(name)
            let fits = try sizes(name, url).filter { $0.h >= height && $0.w >= width }.min { $0.h * $0.w < $1.h * $1.w }
            guard let f = fits else { throw PlayerError("\(width)x\(height) is larger than the model's sizes") }
            let cfg = MLModelConfiguration()
            cfg.computeUnits = units == "gpu" ? .cpuAndGPU : .cpuAndNeuralEngine
            cfg.functionName = "s\(f.h)x\(f.w)"
            let m = try syncAwait { try await MLModel.load(contentsOf: url, configuration: cfg) }
            return try Instance(model: m, h: f.h, w: f.w, device: device)
        }
        // Instances are keyed by the frame size asked for (several sizes can share a function; that's fine).
        if let i = lock.withLock({ instances[fnKey] }) { lastError = nil; return i }
        if waitForLoad {
            do { let i = try load(); lock.withLock { instances[fnKey] = i }; return i } catch {
                lock.withLock { failed[fnKey] = error.localizedDescription }; lastError = error.localizedDescription; return nil
            }
        }
        let start = lock.withLock { loading.insert(fnKey).inserted }
        if start {
            Thread.detachNewThread { [weak self] in
                guard let self else { return }
                do {
                    let i = try load()
                    self.lock.withLock { self.instances[fnKey] = i; self.loading.remove(fnKey) }
                    Log.write("neural: \(name) \(i.w)x\(i.h) on \(units) ready for \(width)x\(height)")
                } catch {
                    self.lock.withLock { self.failed[fnKey] = error.localizedDescription; self.loading.remove(fnKey) }
                    Log.write("neural: \(name) unavailable: \(error.localizedDescription)")
                }
                DispatchQueue.main.async { self.onReady?() }
            }
        }
        return nil
    }
}

// Runs an async call to completion from synchronous code (never on the main
// thread in the player: models load on a background thread).
func syncAwait<T>(_ f: @escaping () async throws -> T) throws -> T {
    let sem = DispatchSemaphore(value: 0)
    var r: Result<T, Error>!
    Task.detached { do { r = .success(try await f()) } catch { r = .failure(error) }; sem.signal() }
    sem.wait()
    return try r.get()
}
