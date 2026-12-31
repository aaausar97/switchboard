import Cocoa

class ThumbnailCache {
    static let shared = ThumbnailCache()
    // Written by capture tasks off the main thread and read by the UI, so every access takes the lock.
    private let lock = NSLock()
    private var cache: [CGWindowID: (image: NSImage, capturedAt: Date)] = [:]
    private let maxEntries = 48
    private let maxAge: TimeInterval = 1.25

    func get(_ id: CGWindowID) -> NSImage? {
        lock.lock(); defer { lock.unlock() }
        return cache[id]?.image
    }

    func isFresh(_ id: CGWindowID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let entry = cache[id] else { return false }
        return Date().timeIntervalSince(entry.capturedAt) < maxAge
    }

    func set(_ id: CGWindowID, image: NSImage) {
        lock.lock(); defer { lock.unlock() }
        if cache[id] == nil, cache.count >= maxEntries,
           let oldest = cache.min(by: { $0.value.capturedAt < $1.value.capturedAt })?.key {
            cache.removeValue(forKey: oldest)
        }
        cache[id] = (image, Date())
    }

    /// Drops thumbnails of windows that no longer exist.
    func retain(only ids: Set<CGWindowID>) {
        lock.lock(); defer { lock.unlock() }
        cache = cache.filter { ids.contains($0.key) }
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        cache.removeAll()
    }
}
