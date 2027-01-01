import Foundation

/// How much of a cloud video is read ahead onto the disk while it plays (T493). 0 turns it off.
public enum StreamCacheSetting {
    public static let key = "streamDiskCacheGB"
    public static let choices = [0, 1, 2, 4, 8]
    public static var gigabytes: Int {
        get { let value = UserDefaults.standard.object(forKey: key) as? Int ?? 2; return choices.contains(value) ? value : 2 }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
    /// Bytes the disk read-ahead may hold: the chosen size, never more than half of the space the device has left.
    public static var limitBytes: Int {
        let want = gigabytes * (1 << 30)
        guard want > 0 else { return 0 }
        let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSTemporaryDirectory())
        let free = (attrs?[.systemFreeSize] as? NSNumber)?.int64Value
        #if os(tvOS)
        // An Apple TV has little storage and no way for the viewer to see it fill: the read-ahead stays under 1 GB and leaves
        // at least 4 GB free, so a big file cannot run the box out of room (T507).
        let reserve = 4 * (1 << 30)
        let room = free.map { Int(max(0, $0 - Int64(reserve))) } ?? 0
        return min(min(want, 1 << 30), room)
        #else
        let room = free.map { Int($0 / 2) } ?? want
        return min(want, max(0, room))
        #endif
    }
}

/// What the player's bar shows of the read-ahead: how far the bytes ahead of it are all here (memory or disk), and
/// how much the disk holds. Written by the stream, read by the UI.
public final class StreamCacheProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var _aheadEnd = 0, _disk = 0, _limit = 0, _length = 0
    public init() {}
    /// The stream playing now, for the player's bar; nil when there is none or the disk read-ahead is off.
    nonisolated(unsafe) private static var activeProgress: StreamCacheProgress?
    private static let activeLock = NSLock()
    public static var active: StreamCacheProgress? {
        get { activeLock.lock(); defer { activeLock.unlock() }; return activeProgress }
        set { activeLock.lock(); activeProgress = newValue; activeLock.unlock() }
    }
    /// What the bar shows: the fraction of the file that is here from the player's place on, nil without a cache.
    public var fraction: Double? {
        let value = snapshot
        guard value.length > 0, value.limit > 0 else { return nil }
        return min(1, max(0, Double(value.aheadEnd) / Double(value.length)))
    }
    func set(aheadEnd: Int, disk: Int, limit: Int, length: Int) {
        lock.lock(); _aheadEnd = aheadEnd; _disk = disk; _limit = limit; _length = length; lock.unlock()
    }
    /// The byte up to which the file is here from the player's place, the bytes the disk holds, its limit, the file's length.
    public var snapshot: (aheadEnd: Int, disk: Int, limit: Int, length: Int) {
        lock.lock(); defer { lock.unlock() }
        return (_aheadEnd, _disk, _limit, _length)
    }
}

/// Chunks of one stream on disk, in the system's Caches folder: temporary, for this playing only. The folder is
/// emptied when a stream ends and when the app starts again, and the system may take it any time.
public final class StreamDiskCache: @unchecked Sendable {
    static let root: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("XiMPlayerStreamCache", isDirectory: true)
    }()
    private static let swept: Void = { try? FileManager.default.removeItem(at: root) }()
    /// The open profile's read-ahead folder (R101): chunks are kept under the account that played
    /// them, never in a shared pool another account could read or clear.
    static func profileRoot(_ profileID: String) -> URL {
        root.appendingPathComponent(DownloadLibrary.folderName(profileID), isDirectory: true)
    }
    /// The profile open now, as the store last selected it (the read-ahead is made off the main actor).
    static var currentProfileID: String {
        UserDefaults.standard.string(forKey: Profiles.currentKey) ?? Profile.mainID
    }
    /// Empties one profile's read-ahead, for when playback stops on a profile switch or the profile
    /// is deleted. Other profiles' folders are untouched.
    public static func clearReadAhead(profileID: String) {
        try? FileManager.default.removeItem(at: profileRoot(profileID))
    }

    private let directory: URL
    let limit: Int
    private let lock = NSLock()
    private var sizes: [Int: Int] = [:]
    private var order: [Int] = []
    private var total = 0

    init?(limit: Int) {
        guard limit > 0 else { return nil }
        _ = Self.swept
        directory = Self.profileRoot(Self.currentProfileID).appendingPathComponent(UUID().uuidString, isDirectory: true)
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) } catch { return nil }
        self.limit = limit
    }

    private func file(_ index: Int) -> URL { directory.appendingPathComponent("\(index)") }

    func has(_ index: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return sizes[index] != nil }
    var bytes: Int { lock.lock(); defer { lock.unlock() }; return total }

    func read(_ index: Int, expected: Int) -> Data? {
        lock.lock()
        guard sizes[index] == expected else { lock.unlock(); return nil }
        order.removeAll { $0 == index }; order.append(index)
        lock.unlock()
        guard let data = try? Data(contentsOf: file(index)), data.count == expected else { drop(index); return nil }
        return data
    }

    /// Chunks handed to `writeLater` that the disk has not taken yet; each holds 2 MB of memory until it has.
    private var queued = 0
    private let writer = DispatchQueue(label: "ximplayer.streamcache.write", qos: .utility)
    var pending: Int { lock.lock(); defer { lock.unlock() }; return queued }
    /// Test seam: runs on the writer queue before each queued write, so a test can stand in for a slow disk.
    var beforeWrite: (@Sendable () -> Void)?

    /// Writes on one background queue, and drops a chunk when too many wait (a slow disk must not pile chunks up in
    /// memory); a dropped chunk is read from the network again if the player needs it.
    func writeLater(_ index: Int, _ data: Data) {
        lock.lock()
        guard queued < 6 else { lock.unlock(); return }
        queued += 1
        lock.unlock()
        writer.async { [self] in
            beforeWrite?()
            write(index, data)
            lock.lock(); queued -= 1; lock.unlock()
        }
    }

    func write(_ index: Int, _ data: Data) {
        guard !data.isEmpty, data.count <= limit else { return }
        lock.lock()
        if sizes[index] != nil { order.removeAll { $0 == index }; order.append(index); lock.unlock(); return }
        var gone: [Int] = []
        while total + data.count > limit, let oldest = order.first {
            order.removeFirst(); total -= sizes.removeValue(forKey: oldest) ?? 0; gone.append(oldest)
        }
        lock.unlock()
        for index in gone { try? FileManager.default.removeItem(at: file(index)) }
        guard (try? data.write(to: file(index))) != nil else { return }
        lock.lock(); sizes[index] = data.count; order.append(index); total += data.count; lock.unlock()
    }

    private func drop(_ index: Int) {
        lock.lock()
        if let size = sizes.removeValue(forKey: index) { total -= size; order.removeAll { $0 == index } }
        lock.unlock()
        try? FileManager.default.removeItem(at: file(index))
    }

    func clear() {
        lock.lock(); sizes.removeAll(); order.removeAll(); total = 0; lock.unlock()
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func close() {
        lock.lock(); sizes.removeAll(); order.removeAll(); total = 0; lock.unlock()
        try? FileManager.default.removeItem(at: directory)
    }
}
