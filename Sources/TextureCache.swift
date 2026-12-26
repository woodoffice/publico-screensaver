import Foundation
import Metal
import QuartzCore
import ImageIO
import CoreGraphics

// MARK: - Thread-safe 3-Tier Offline Metal Texture Cache (Sheets + 640px Thumbs + 2200px Works)

final class TextureCache {
    struct Entry {
        var texture: MTLTexture?
        var loadedAt: Double
        var lastUsed: Double
        var loading: Bool
    }

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let bundle: Bundle
    private let lock = NSLock()
    private let decodeQueue = DispatchQueue(label: "co.woodoffice.publico.decode", qos: .userInitiated, attributes: .concurrent)

    private var sheetTextures: [Int: MTLTexture] = [:]
    private var thumbEntries: [String: Entry] = [:]
    private var fullEntries: [String: Entry] = [:]
    private var lastPrune: Double = 0
    private var isStopped = false

    init(device: MTLDevice, commandQueue: MTLCommandQueue, bundle: Bundle) {
        self.device = device
        self.commandQueue = commandQueue
        self.bundle = bundle
    }

    func preloadSheets(_ paths: [String]) {
        for (idx, rel) in paths.enumerated() {
            guard let url = resourceURL(relativePath: rel) else { continue }
            if let tex = decodeTexture(from: url, generateMips: true) {
                lock.lock()
                sheetTextures[idx] = tex
                lock.unlock()
            }
        }
    }

    func sheetTexture(index: Int) -> MTLTexture? {
        lock.lock()
        defer { lock.unlock() }
        return sheetTextures[index]
    }

    func requestThumb(work: WallWork, now: Double) -> (MTLTexture, Double)? {
        return request(store: &thumbEntries, key: work.key, relativePath: work.thumb, now: now, isFull: false)
    }

    func requestFull(work: WallWork, now: Double) -> (MTLTexture, Double)? {
        return request(store: &fullEntries, key: work.key, relativePath: work.src, now: now, isFull: true)
    }

    func cachedThumb(key: String) -> (MTLTexture, Double)? {
        lock.lock()
        defer { lock.unlock() }
        if let e = thumbEntries[key], let t = e.texture { return (t, e.loadedAt) }
        return nil
    }

    func cachedFull(key: String) -> (MTLTexture, Double)? {
        lock.lock()
        defer { lock.unlock() }
        if let e = fullEntries[key], let t = e.texture { return (t, e.loadedAt) }
        return nil
    }

    private func request(store: inout [String: Entry], key: String, relativePath: String, now: Double, isFull: Bool) -> (MTLTexture, Double)? {
        lock.lock()
        if isStopped {
            lock.unlock()
            return nil
        }
        if var existing = store[key] {
            existing.lastUsed = now
            store[key] = existing
            let result = existing.texture.map { ($0, existing.loadedAt) }
            lock.unlock()
            return result
        }
        store[key] = Entry(texture: nil, loadedAt: 0, lastUsed: now, loading: true)
        lock.unlock()

        guard let url = resourceURL(relativePath: relativePath) else { return nil }
        decodeQueue.async { [weak self] in
            guard let self = self else { return }
            let tex = self.decodeTexture(from: url, generateMips: true)
            let doneTime = CACurrentMediaTime()
            self.lock.lock()
            if self.isStopped {
                self.lock.unlock()
                return
            }
            if isFull {
                if var e = self.fullEntries[key] {
                    e.texture = tex
                    e.loadedAt = doneTime
                    e.loading = false
                    self.fullEntries[key] = e
                }
            } else {
                if var e = self.thumbEntries[key] {
                    e.texture = tex
                    e.loadedAt = doneTime
                    e.loading = false
                    self.thumbEntries[key] = e
                }
            }
            self.lock.unlock()
        }
        return nil
    }

    // Prune only stale off-screen textures (> 5s unused) once per second — never thrashes visible works
    func prune(now: Double, keepKeys: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        guard now - lastPrune >= 1.0 else { return }
        lastPrune = now

        func sweep(_ dict: inout [String: Entry], limit: Int) {
            guard dict.count > limit else { return }
            let stale = dict
                .filter { !keepKeys.contains($0.key) && !$0.value.loading && (now - $0.value.lastUsed) > 5.0 }
                .sorted { $0.value.lastUsed < $1.value.lastUsed }
            var over = dict.count - limit
            for (k, _) in stale {
                if over <= 0 { break }
                dict.removeValue(forKey: k)
                over -= 1
            }
        }
        sweep(&fullEntries, limit: 12)
        sweep(&thumbEntries, limit: 120)
    }

    func releaseVolatileTextures() {
        lock.lock()
        fullEntries.removeAll()
        thumbEntries.removeAll()
        lock.unlock()
    }

    func teardown() {
        lock.lock()
        isStopped = true
        fullEntries.removeAll()
        thumbEntries.removeAll()
        sheetTextures.removeAll()
        lock.unlock()
    }

    func resume() {
        lock.lock()
        isStopped = false
        lock.unlock()
    }

    private func resourceURL(relativePath: String) -> URL? {
        guard let resRoot = bundle.resourceURL else { return nil }
        let url = resRoot.appendingPathComponent(relativePath)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func decodeTexture(from url: URL, generateMips: Bool) -> MTLTexture? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, [
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldAllowFloat: false
              ] as CFDictionary) else {
            return nil
        }

        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var raw = Data(count: height * bytesPerRow)

        let drawn = raw.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return false }
            guard let ctx = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else { return false }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }

        let mipLevels = generateMips ? (Int(floor(log2(Double(max(width, height))))) + 1) : 1
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm_srgb,
            width: width,
            height: height,
            mipmapped: mipLevels > 1
        )
        desc.mipmapLevelCount = mipLevels
        desc.usage = [.shaderRead]
        desc.storageMode = .shared

        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        raw.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                texture.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: bytesPerRow
                )
            }
        }

        if mipLevels > 1, let cmd = commandQueue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
        }
        return texture
    }
}
