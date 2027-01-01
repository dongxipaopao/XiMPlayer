import Foundation
import CryptoKit

/// Disposable data only. History, subscriptions, pins and skip settings never live here.
/// A ticket prevents a download started before deletion from recreating deleted data.
public final class MediaCache: @unchecked Sendable {
    public static let shared = MediaCache()
    /// `legacyDanmaku` only names entries an older version wrote, so they can be found and deleted. Nothing writes or reads it.
    public enum Kind: String, Codable, Sendable { case artwork, legacyDanmaku = "danmaku", lookup, catalog }
    public struct Ticket: Sendable { fileprivate let generation: UInt64 }
    public struct Summary: Sendable {
        public let bytes: Int
        public let artwork: Int
        public let lookups: Int
        public let catalogs: Int
    }
    private struct Entry: Codable, Equatable {
        let kind: Kind
        let scope: String
        let bytes: Int
        let expires: Date
        var used: Date
    }
    private let lock = NSLock()
    private let root: URL
    private let budget: Int
    private var entries: [String: Entry] = [:]
    private var generation: UInt64 = 0
    private var frequentScopes = Set<String>()
    /// The open local profile (account). Every entry's scope is stored under it, so artwork, episode
    /// lists and address mappings of one account are never read, counted or cleared under another
    /// (R101 hard isolation). Entries written before R101 carry no profile and are dropped on load:
    /// they are disposable and re-download, and keeping them would leak one account's covers to another.
    private var profileID = Profile.mainID
    private static let profilePrefix = "profile:"
    private func scoped(_ scope: String) -> String { Self.profilePrefix + profileID + "\u{1F}" + scope }
    private func belongsToCurrent(_ entry: Entry) -> Bool { entry.scope.hasPrefix(Self.profilePrefix + profileID + "\u{1F}") }
    /// Opens another profile's cache: in-flight stores from the leaving profile are refused (generation
    /// bump, which also drops the in-memory poster cache), and only the new profile's entries answer.
    public func useProfile(_ id: String) {
        lock.withLock {
            guard id != profileID else { return }
            profileID = id
            generation &+= 1
            frequentScopes = []
        }
    }
    /// Deletes one profile's entries, for when that profile itself is deleted.
    public func removeAll(forProfile id: String) {
        lock.withLock {
            generation &+= 1
            let prefix = Self.profilePrefix + id + "\u{1F}"
            for key in entries.keys.filter({ entries[$0]?.scope.hasPrefix(prefix) == true }) { erase(key) }
            persist()
        }
    }
    /// The index lands on disk off the lock: every read renews its entry's `used`, and a burst of poster
    /// loads would otherwise encode and write the whole index while every other read waited. A scheduled
    /// write picks up whatever changed while it wrote; a cache that loses its last write to a crash only
    /// costs a re-download.
    private let saveQueue = DispatchQueue(label: "tvcore.MediaCache.index", qos: .utility)
    private var saveScheduled = false
    private var lastSaved: [String: Entry] = [:]
    public func prioritize(_ scopes: Set<String>) { lock.withLock { frequentScopes = Set(scopes.map { scoped($0) }) } }
    public var revision: UInt64 { lock.withLock { generation } }

    public init(root: URL = URL.cachesDirectory.appending(path: "YingxiaMedia-v1"), budget: Int = 256 * 1024 * 1024) {
        self.root = root; self.budget = max(0, budget)
        if let data = try? Data(contentsOf: root.appending(path: "index.json")), data.count <= 4 * 1024 * 1024,
           let loaded = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = loaded.filter { $0.key.count == 64 && $0.key.allSatisfy { $0.isHexDigit } && $0.value.bytes >= 0
                && $0.value.scope.hasPrefix(Self.profilePrefix) }
        }
        // What the index on disk already says, so a launch that loaded it writes nothing until something changes.
        lastSaved = entries
        lock.withLock {
            // Files of dropped pre-R101 entries go too, so no unattributed cover stays on disk.
            if let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) {
                for name in names where name.count == 64 && name.allSatisfy(\.isHexDigit) && entries[name] == nil {
                    try? FileManager.default.removeItem(at: root.appending(path: name))
                }
            }
            prune(now: Date()); persist()
        }
    }
    public func ticket() -> Ticket { lock.withLock { Ticket(generation: generation) } }
    private func id(_ key: String, _ kind: Kind, _ scope: String) -> String {
        let data = (try? JSONEncoder().encode([kind.rawValue, scope, key])) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    public func data(for key: String, kind: Kind, scope: String = "", now: Date = Date()) -> Data? {
        lock.withLock {
            let key = id(key, kind, scoped(scope))
            guard var entry = entries[key] else { return nil }
            guard entry.expires > now, let data = try? Data(contentsOf: root.appending(path: key)), data.count == entry.bytes else {
                erase(key); persist(); return nil
            }
            let needsSave = now.timeIntervalSince(entry.used) > 60
            entry.used = now; entries[key] = entry
            if needsSave { persist() }
            return data
        }
    }
    @discardableResult public func store(_ data: Data, for key: String, kind: Kind, scope: String = "",
                                         ttl: TimeInterval, ticket: Ticket, now: Date = Date()) -> Bool {
        lock.withLock {
            guard ticket.generation == generation, !data.isEmpty, data.count <= min(budget, 8 * 1024 * 1024), ttl > 0 else { return false }
            let scope = scoped(scope)
            let key = id(key, kind, scope)
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try data.write(to: root.appending(path: key), options: .atomic)
                entries[key] = Entry(kind: kind, scope: scope, bytes: data.count, expires: now.addingTimeInterval(ttl), used: now)
                prune(now: now); persist()
                return entries[key] != nil
            } catch { return false } // Cache failures never prevent playback.
        }
    }
    public func remove(scope: String) {
        lock.withLock {
            generation &+= 1
            let scope = scoped(scope)
            for key in entries.keys.filter({ entries[$0]?.scope == scope }) { erase(key) }
            persist()
        }
    }
    /// Remove one category in a work's scope, invalidating downloads started before the deletion.
    public func remove(kind: Kind, scope: String) {
        lock.withLock {
            generation &+= 1
            let scope = scoped(scope)
            for key in entries.keys.filter({ entries[$0]?.scope == scope && entries[$0]?.kind == kind }) { erase(key) }
            persist()
        }
    }
    public func remove(_ key: String, kind: Kind, scope: String = "") {
        lock.withLock { generation &+= 1; erase(id(key, kind, scoped(scope))); persist() }
    }
    /// Clears only the open profile's entries; another account's cache is untouched.
    public func clear() {
        lock.withLock {
            generation &+= 1
            for key in entries.keys.filter({ entries[$0].map(belongsToCurrent) == true }) { erase(key) }
            persist()
        }
    }
    public func summary(now: Date = Date()) -> Summary {
        lock.withLock {
            prune(now: now); persist()
            let mine = entries.values.filter(belongsToCurrent)
            return Summary(bytes: mine.reduce(0) { $0 + $1.bytes }, artwork: mine.filter { $0.kind == .artwork }.count,
                           lookups: mine.filter { $0.kind == .lookup }.count,
                           catalogs: mine.filter { $0.kind == .catalog }.count)
        }
    }
    private func erase(_ key: String) { entries[key] = nil; try? FileManager.default.removeItem(at: root.appending(path: key)) }
    private func prune(now: Date) {
        for key in entries.keys.filter({ entries[$0]!.expires <= now || entries[$0]!.kind == .legacyDanmaku }) { erase(key) }
        // Lookup scope is a work, not an episode. Retain only the last 20 successful work mappings
        // per profile, so one account's browsing never evicts another's.
        let lookupsByProfile = Dictionary(grouping: entries.filter { $0.value.kind == .lookup }) {
            $0.value.scope.split(separator: "\u{1F}", maxSplits: 1).first.map(String.init) ?? ""
        }
        for lookups in lookupsByProfile.values {
            for (key, _) in lookups.sorted(by: { $0.value.used > $1.value.used }).dropFirst(20) { erase(key) }
        }
        // The budget is the open profile's; eviction never deletes another account's entries.
        var size = entries.values.filter(belongsToCurrent).reduce(0) { $0 + $1.bytes }
        let evictionOrder = entries.filter { belongsToCurrent($0.value) }.sorted {
            let left = frequentScopes.contains($0.value.scope), right = frequentScopes.contains($1.value.scope)
            return left == right ? $0.value.used < $1.value.used : !left
        }
        for (key, entry) in evictionOrder where size > budget {
            size -= entry.bytes; erase(key)
        }
    }
    private func persist() {
        // Called with the lock held and `entries` settled; the write itself runs off the lock, and a write
        // already under way picks up whatever changed while it wrote.
        guard !saveScheduled else { return }
        saveScheduled = true
        saveQueue.async { self.savePendingIndex() }
    }

    /// Writes the index on `saveQueue` until what is on disk matches the entries in memory.
    private func savePendingIndex() {
        while true {
            let snapshot: [String: Entry]? = lock.withLock { () -> [String: Entry]? in
                if entries == lastSaved { saveScheduled = false; return nil }
                lastSaved = entries
                return entries
            }
            guard let snapshot else { return }
            guard let data = try? JSONEncoder().encode(snapshot) else {
                lock.withLock { saveScheduled = false }
                return
            }
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try? data.write(to: root.appending(path: "index.json"), options: .atomic)
        }
    }
}
