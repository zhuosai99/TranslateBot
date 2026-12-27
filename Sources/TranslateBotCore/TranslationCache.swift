import Foundation

public final class TranslationCache: @unchecked Sendable {
    private struct CacheKey: Hashable {
        let source: String
        let targetLanguage: String
    }

    private struct PersistedEntry: Codable {
        let s: String
        let t: String
        let v: String
    }

    public let capacity: Int
    public let persistenceURL: URL?

    private let writeDebounceSeconds: TimeInterval
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.translatebot.cache.io", qos: .utility)
    private var storage: [CacheKey: String] = [:]
    private var order: [CacheKey] = [] // Oldest at index 0, most-recent at end
    private var pendingWriteItem: DispatchWorkItem?

    public init(
        capacity: Int = 256,
        persistenceURL: URL? = nil,
        writeDebounceSeconds: TimeInterval = 0.4
    ) {
        self.capacity = max(1, capacity)
        self.persistenceURL = persistenceURL
        self.writeDebounceSeconds = max(0, writeDebounceSeconds)
        if let persistenceURL {
            loadFromDisk(url: persistenceURL)
        }
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }

    public func get(source: String, targetLanguage: String) -> String? {
        let key = makeKey(source: source, targetLanguage: targetLanguage)
        lock.lock()
        defer { lock.unlock() }

        guard let value = storage[key] else {
            return nil
        }
        touchLocked(key)
        return value
    }

    public func set(_ translation: String, for source: String, targetLanguage: String) {
        let key = makeKey(source: source, targetLanguage: targetLanguage)
        lock.lock()
        storage[key] = translation
        touchLocked(key)

        while order.count > capacity {
            let evicted = order.removeFirst()
            storage.removeValue(forKey: evicted)
        }
        lock.unlock()

        schedulePersist()
    }

    public func removeAll() {
        lock.lock()
        storage.removeAll()
        order.removeAll()
        lock.unlock()

        schedulePersist()
    }

    /// Synchronously flushes any pending debounced persistence write to disk.
    public func flushPersistence() {
        guard let url = persistenceURL else { return }
        ioQueue.sync {
            pendingWriteItem?.cancel()
            pendingWriteItem = nil
            writeSnapshotToDisk(url: url)
        }
    }

    private func touchLocked(_ key: CacheKey) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
    }

    private func makeKey(source: String, targetLanguage: String) -> CacheKey {
        let normalizedSource = EnglishTextFilter.cleanInput(source)
        let normalizedTarget = targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return CacheKey(source: normalizedSource, targetLanguage: normalizedTarget)
    }

    private func snapshotEntries() -> [PersistedEntry] {
        lock.lock()
        defer { lock.unlock() }
        return order.compactMap { key in
            guard let value = storage[key] else { return nil }
            return PersistedEntry(s: key.source, t: key.targetLanguage, v: value)
        }
    }

    private func loadFromDisk(url: URL) {
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([PersistedEntry].self, from: data)
        else {
            return
        }

        lock.lock()
        defer { lock.unlock() }
        storage.removeAll()
        order.removeAll()

        let tail = entries.suffix(capacity)
        for entry in tail {
            let key = CacheKey(source: entry.s, targetLanguage: entry.t)
            storage[key] = entry.v
            touchLocked(key)
        }
    }

    private func schedulePersist() {
        guard let url = persistenceURL else { return }
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.pendingWriteItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.writeSnapshotToDisk(url: url)
            }
            self.pendingWriteItem = item
            if self.writeDebounceSeconds == 0 {
                self.ioQueue.async(execute: item)
            } else {
                self.ioQueue.asyncAfter(deadline: .now() + self.writeDebounceSeconds, execute: item)
            }
        }
    }

    private func writeSnapshotToDisk(url: URL) {
        let entries = snapshotEntries()
        guard let data = try? JSONEncoder().encode(entries) else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
