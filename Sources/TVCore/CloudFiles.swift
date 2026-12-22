import Foundation

/// A file or folder in Cloud Files: on a signed-in Quark, UC, 115, Baidu Netdisk, Tianyi Cloud, 123pan or Guangya drive, an AList server,
/// a WebDAV share or an Emby or Jellyfin server.
public struct CloudFile: Identifiable, Hashable, Codable, Sendable {
    /// Quark, UC, Guangya, Emby and Jellyfin: the drive's file id. 115: a folder's id, a file's pick code. Baidu Netdisk, AList and WebDAV: the file's full path.
    public let id: String
    public let name: String
    public let isFolder: Bool
    public let size: Int64
    public let modified: Date?
    /// The poster or still a media server keeps for the item.
    public let artwork: URL?
    public init(id: String, name: String, isFolder: Bool, size: Int64 = 0, modified: Date? = nil, artwork: URL? = nil) {
        self.id = id; self.name = name; self.isFolder = isFolder; self.size = size; self.modified = modified; self.artwork = artwork
    }

    public enum Kind: Sendable { case folder, video, audio, image, subtitle, other }
    public var kind: Kind { isFolder ? .folder : Self.kind(of: name) }
    public var isPlayable: Bool { kind == .video || kind == .audio }

    public static func kind(of name: String) -> Kind {
        switch (name as NSString).pathExtension.lowercased() {
        case "mp4", "m4v", "mov", "mkv", "ts", "m2ts", "mts", "avi", "flv", "f4v", "wmv", "webm", "rmvb", "rm",
             "mpg", "mpeg", "3gp", "vob", "m3u8", "iso": .video
        case "mp3", "m4a", "aac", "flac", "wav", "aif", "aiff", "ape", "ogg", "opus", "wma": .audio
        case "jpg", "jpeg", "png", "gif", "webp", "heic", "bmp": .image
        case "srt", "ass", "ssa", "vtt", "sub": .subtitle
        default: .other
        }
    }
    /// Containers that play as the drive stores them: those AVPlayer opens, and those `Remux` repackages for it.
    static func playsOriginal(_ name: String) -> Bool { playsNatively(name) || Remux.handles(name: name) || DiscImage.handles(name: name) }

    /// A song file AVPlayer opens as stored (FLAC, MP3, M4A…): what a music share lists as its tracks.
    /// APE/OGG/OPUS/WMA are audio too, but no Apple player opens them, so they never list as tracks.
    public static func isAudioTrack(_ name: String) -> Bool { kind(of: name) == .audio && playsNatively(name) }

    /// Containers Apple devices open as they are.
    static func playsNatively(_ name: String) -> Bool {
        ["mp4", "m4v", "mov", "ts", "m2ts", "mts", "m3u8", "mp3", "m4a", "aac", "flac", "wav", "aif", "aiff"]
            .contains((name as NSString).pathExtension.lowercased())
    }

    /// Folders first, then names in Finder order, so "第2集" comes before "第10集".
    public static func arranged(_ files: [CloudFile]) -> [CloudFile] {
        files.sorted { $0.isFolder != $1.isFolder ? $0.isFolder : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// Where Cloud Files browses: a drive signed in under Cloud Drive Accounts, or a saved AList server, WebDAV
/// share or Emby or Jellyfin server.
public enum CloudFilesDrive: Hashable, Identifiable, Sendable {
    case quark, uc, pan115, baidu, tianyi, pan123, guangya, xunlei, aliyun, alist(AListServer)
    public var id: String { key }
    /// Names the drive in a file's address and in playback history.
    public var key: String {
        switch self {
        case .quark: "quark"
        case .uc: "uc"
        case .pan115: "pan115"
        case .baidu: "baidu"
        case .tianyi: "tianyi"
        case .pan123: "pan123"
        case .guangya: "guangya"
        case .xunlei: "xunlei"
        case .aliyun: "aliyun"
        case .alist(let server): "alist." + server.id
        }
    }
    public var name: String {
        switch self {
        case .quark: L10n.text("Quark")
        case .uc: L10n.text("UC Drive")
        case .pan115: L10n.text("115 Cloud")
        case .baidu: L10n.text("Baidu Netdisk")
        case .tianyi: L10n.text("Tianyi Cloud")
        case .pan123: L10n.text("123pan")
        case .guangya: L10n.text("Guangya Cloud")
        case .xunlei: L10n.text("Xunlei")
        case .aliyun: L10n.text("Aliyun Drive")
        case .alist(let server): server.name
        }
    }
    /// Whether `file` plays from this drive: Quark, UC and Baidu Netdisk also transcode videos in containers that don't play
    /// as they are; 115, Tianyi Cloud, 123pan, Guangya, an AList server, WebDAV share or media server hands over the file as it is.
    /// A playlist kept on 115 names segments it can't serve.
    public func plays(_ file: CloudFile) -> Bool {
        switch self {
        case .quark, .uc, .baidu: file.kind == .video || (file.kind == .audio && CloudFile.playsNatively(file.name))
        case .pan115, .tianyi, .pan123, .guangya, .xunlei, .aliyun, .alist:
            file.isPlayable && (CloudFile.playsNatively(file.name) || (file.kind == .video && CloudFile.playsOriginal(file.name)))
                && !(self == .pan115 && (file.name as NSString).pathExtension.lowercased() == "m3u8")
        }
    }

    /// The folder browsing starts in.
    public var root: String {
        if case .alist(let server) = self { return server.root }
        switch self {
        // Baidu Netdisk names folders by their path.
        case .baidu: return "/"
        case .tianyi: return TianyiFiles.root
        case .xunlei: return ""
        case .aliyun: return "root"
        default: return "0"
        }
    }
}

public enum CloudFilesError: LocalizedError, Equatable, Sendable {
    /// The drive's sign-in is missing or has expired, or the AList server wants an account.
    case signInRequired(String)
    /// The AList folder is protected by a password, or the one given was wrong.
    case passwordRequired
    case unsupportedFormat(String)
    /// Clearing a transfer folder deleted some of its items and the rest stayed; `reason` is the
    /// first failure the drive gave, so the viewer sees both how far it got and why it stopped short.
    case clearFailed(cleared: Int, total: Int, reason: String)
    public var errorDescription: String? {
        switch self {
        case .signInRequired(let drive): L10n.text("Sign in to %@ to browse its files.", drive)
        case .passwordRequired: L10n.text("This folder is protected by a password.")
        case .unsupportedFormat(let type): L10n.text("Apple devices can't play %@ files.", type.uppercased())
        case .clearFailed(let cleared, let total, let reason):
            L10n.text("Cleared %lld of %lld items. The rest stayed: %@", Int64(cleared), Int64(total), reason)
        }
    }
}

/// Browsing cloud drives and AList servers, and playing their files. A file plays through a
/// `tvbox-files:` address that the player prepares like a plugin's cloud-drive stream: straight from
/// the drive's CDN through `CloudStreams`.
public enum CloudFiles {
    public static let scheme = "tvbox-files"
    /// The source key playback history keeps for files played from Cloud Files.
    public static let sourceKey = "builtin.files"
    /// Posted when a drive's account or a server is saved, so the app can add or remove its source.
    public static let drivesChanged = Notification.Name("CloudFilesDrivesChanged")

    /// Signed-in Quark, UC, 115, Baidu Netdisk, Tianyi Cloud, 123pan and Guangya, then the saved AList servers.
    public static func drives() -> [CloudFilesDrive] {
        let accounts = (try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()
        var drives: [CloudFilesDrive] = []
        if !accounts.quarkCookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { drives.append(.quark) }
        if !accounts.ucCookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { drives.append(.uc) }
        if accounts.pan115Cookie?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false { drives.append(.pan115) }
        if accounts.baiduCookie?.contains("BDUSS") == true { drives.append(.baidu) }
        if accounts.tianyiToken?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false { drives.append(.tianyi) }
        if accounts.pan123Token?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false { drives.append(.pan123) }
        if accounts.guangya?.refreshToken.isEmpty == false { drives.append(.guangya) }
        // Xunlei hidden at the viewer's request: not listed in Cloud Files.
        if !accounts.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { drives.append(.aliyun) }
        return drives + AListServers.load().map(CloudFilesDrive.alist)
    }

    public static func drive(key: String) -> CloudFilesDrive? {
        switch key {
        case "quark": return .quark
        case "uc": return .uc
        case "pan115": return .pan115
        case "baidu": return .baidu
        case "tianyi": return .tianyi
        case "pan123": return .pan123
        case "guangya": return .guangya
        case "xunlei": return nil // Xunlei hidden: an old favorite/history entry opens nothing
        case "aliyun": return .aliyun
        default:
            guard key.hasPrefix("alist.") else { return nil }
            let id = String(key.dropFirst(6))
            return AListServers.load().first { $0.id == id }.map(CloudFilesDrive.alist)
        }
    }

    /// A folder's files and folders, folders first. `password` opens a protected AList folder.
    public static func list(_ drive: CloudFilesDrive, folder: String, password: String? = nil) async throws -> [CloudFile] {
        let files: [CloudFile]
        switch drive {
        case .quark: files = try await QuarkFiles.quark.list(folder)
        case .uc: files = try await QuarkFiles.uc.list(folder)
        case .pan115: files = try await Pan115Files.shared.list(folder)
        case .baidu: files = try await BaiduFiles.shared.list(folder)
        case .tianyi: files = try await TianyiFiles.shared.list(folder)
        case .pan123: files = try await Pan123Files.shared.list(folder)
        case .guangya: files = try await GuangyaFiles.shared.list(folder)
        case .xunlei: files = try await XunleiShare.list(folder)
        case .aliyun: files = try await AliyunFiles.shared.list(folder)
        case .alist(let server) where server.isWebDAV: files = try await WebDAV.shared.list(server, path: folder)
        case .alist(let server) where server.isEmby: files = try await Emby.shared.list(server, id: folder)
        case .alist(let server) where server.isFnOS: files = try await FnOS.shared.list(server, id: folder)
        case .alist(let server): files = try await AList.shared.list(server, path: folder, password: password)
        }
        return CloudFile.arranged(sanitized(files))
    }

    /// The most rows one folder listing hands the UI. A folder with more than this (a Xunlei
    /// transfer folder every play adds to, say) still opens and can be cleared out from the top.
    public static let listLimit = 3000

    /// One row per id, no empty ids or names, capped. Drives page their listings, and a page
    /// token or page number the server ignores repeats the same page: the duplicates then reach
    /// SwiftUI's `ForEach`/`List` as duplicate identifiers, which crashes the list outright
    /// (Xunlei's transfer folder, R4). Every drive goes through here, so none can do that again.
    static func sanitized(_ files: [CloudFile]) -> [CloudFile] {
        var seen = Set<String>()
        var kept: [CloudFile] = []
        kept.reserveCapacity(min(files.count, listLimit))
        for file in files {
            guard !file.id.isEmpty, !file.name.isEmpty, seen.insert(file.id).inserted else { continue }
            kept.append(file)
            if kept.count >= listLimit { break }
        }
        return kept
    }

    /// The channel that plays `file`. Its history entry is the folder's, as a series is one entry
    /// with an episode, so Continue Watching picks the folder up at the file last played.
    public static func channel(_ file: CloudFile, in drive: CloudFilesDrive, folder: String, folderName: String,
                               resumePosition: Double? = nil, subtitles: [ExternalSubtitle] = []) -> Channel {
        let context = PlaybackHistoryContext(origin: URL(string: "\(scheme)://\(drive.key)")!, sourceKey: sourceKey, sourceName: drive.name,
                                             videoID: folder, videoName: folderName, episodeID: file.id, episodeName: file.name,
                                             episodeFlag: drive.key)
        var channel = channel(context, resumePosition: resumePosition)
        channel.subtitles = subtitles
        return channel
    }

    /// The channel a history entry of a Cloud Files folder resumes.
    public static func channel(_ context: PlaybackHistoryContext, resumePosition: Double? = nil) -> Channel {
        var address = URLComponents()
        address.scheme = scheme; address.host = "file"
        address.queryItems = [URLQueryItem(name: "drive", value: context.episodeFlag), URLQueryItem(name: "id", value: context.episodeID),
                              URLQueryItem(name: "name", value: context.episodeName)]
        return Channel(name: context.episodeName, group: context.sourceName, url: address.url!, skipScope: context.id,
                       historyContext: context, resumePosition: resumePosition)
    }

    public static func isFile(_ url: URL) -> Bool { url.scheme == scheme }

    /// The subtitle files among a folder's (#576): SRT, WebVTT, ASS and SSA files and ZIP archives, as subtitles
    /// the player fetches from the drive itself (`SubtitleFile.download`). Which belong to the video playing, and
    /// which comes on, is `SubtitleMatch`'s choice, as with a drive plugin's `subs`.
    public static func subtitles(_ files: [CloudFile], in drive: CloudFilesDrive) -> [ExternalSubtitle] {
        files.filter { file in
            !file.isFolder && (SubtitleArchive.subtitleExtensions.contains((file.name as NSString).pathExtension.lowercased())
                               || SubtitleArchive.isArchive(name: file.name))
        }.compactMap { file in
            var address = URLComponents()
            address.scheme = scheme; address.host = "file"
            address.queryItems = [URLQueryItem(name: "drive", value: drive.key), URLQueryItem(name: "id", value: file.id),
                                  URLQueryItem(name: "name", value: file.name)]
            return address.url.map { ExternalSubtitle(name: file.name, url: $0) }
        }
    }

    /// The subtitle files in the folder of a Cloud Files channel, listed now: Continue Watching starts a file before
    /// its folder is listed. Empty for any other channel.
    public static func subtitles(beside channel: Channel) async -> [ExternalSubtitle] {
        guard let context = channel.historyContext, context.sourceKey == sourceKey, let drive = drive(key: context.episodeFlag),
              let files = try? await list(drive, folder: context.videoID) else { return [] }
        return subtitles(files, in: drive)
    }

    /// Where a `tvbox-files:` file's bytes are: the drive's own link for it and the headers that link wants. Unlike
    /// `prepare`, any kind of file, for subtitles beside a video.
    static func source(_ url: URL) async throws -> CloudStreams.Source {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let key = value("drive"), let id = value("id"), let name = value("name") else { throw TVError.invalidURL }
        guard let drive = drive(key: key) else {
            throw TVError.unsupported(L10n.text("This file's drive is no longer in Cloud Files."))
        }
        switch drive {
        case .quark: return try await QuarkFiles.quark.original(id, name: name)
        case .uc: return try await QuarkFiles.uc.original(id, name: name)
        case .pan115: return try await Pan115Files.shared.link(id, name: name)
        case .baidu: return try await BaiduFiles.shared.original(id, name: name)
        case .tianyi: return try await TianyiFiles.shared.link(id, name: name)
        case .pan123: return try await Pan123Files.shared.link(id, name: name)
        case .guangya: return try await GuangyaFiles.shared.link(id, name: name)
        case .xunlei: return try await XunleiShare.source(id, name: name)
        case .aliyun: return try await AliyunFiles.shared.link(id, name: name)
        case .alist(let server) where server.isWebDAV: return try await WebDAV.shared.source(server, path: id, name: name)
        case .alist(let server) where server.isEmby: return try await Emby.shared.source(server, id: id, name: name)
        case .alist(let server) where server.isFnOS: return try await FnOS.shared.source(server, id: id, name: name)
        case .alist(let server): return try await AList.shared.link(server, path: id, name: name)
        }
    }

    /// The address AVPlayer opens for a `tvbox-files:` address: the file streamed from its drive.
    public static func prepare(_ url: URL) async throws -> URL {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let key = value("drive"), let id = value("id"), let name = value("name") else { throw TVError.invalidURL }
        guard let drive = drive(key: key) else {
            throw TVError.unsupported(L10n.text("This file's drive is no longer in Cloud Files."))
        }
        return try await stream(drive, id: id, name: name)
    }

    /// The address AVPlayer opens for a file of `drive`.
    static func stream(_ drive: CloudFilesDrive, id: String, name: String) async throws -> URL {
        switch drive {
        case .quark: return try await QuarkFiles.quark.stream(id, name: name)
        case .uc: return try await QuarkFiles.uc.stream(id, name: name)
        case .pan115: return try await Pan115Files.shared.stream(id, name: name)
        case .baidu: return try await BaiduFiles.shared.stream(id, name: name)
        case .tianyi: return try await TianyiFiles.shared.stream(id, name: name)
        case .pan123: return try await Pan123Files.shared.stream(id, name: name)
        case .guangya: return try await GuangyaFiles.shared.stream(id, name: name)
        case .xunlei: return try await XunleiShare.stream(id, name: name)
        case .aliyun: return try await AliyunFiles.shared.stream(id, name: name)
        case .alist(let server) where server.isWebDAV: return try await WebDAV.shared.stream(server, path: id, name: name)
        case .alist(let server) where server.isEmby: return try await Emby.shared.stream(server, id: id, name: name)
        case .alist(let server) where server.isFnOS: return try await FnOS.shared.stream(server, id: id, name: name)
        case .alist(let server): return try await AList.shared.stream(server, path: id, name: name)
        }
    }

    /// Deletes `file` from the drive (to its recycle bin where it has one). `parent` is the
    /// folder the file was listed in, which 115's delete names.
    public static func delete(_ drive: CloudFilesDrive, _ file: CloudFile, parent: String) async throws {
        switch drive {
        case .quark: try await QuarkFiles.quark.delete(file.id)
        case .uc: try await QuarkFiles.uc.delete(file.id)
        case .pan115: try await Pan115Files.shared.delete(file, parent: parent)
        case .baidu: try await BaiduFiles.shared.delete(file.id)
        case .pan123: try await Pan123Files.shared.delete(file)
        case .xunlei: try await XunleiShare.delete(file.id)
        case .aliyun: try await AliyunFiles.shared.delete(file.id)
        case .tianyi, .guangya, .alist:
            throw TVError.unsupported(L10n.text("Deleting from %@ isn't supported here yet.", drive.name))
        }
    }

    /// The transfer folder in a drive's top-level listing: the folder named `XiMPlayer转存`
    /// (`QuarkShare.transferFolderName`) and nothing else. A file with that name is not it.
    static func transferFolder(in files: [CloudFile]) -> CloudFile? {
        files.first { $0.isFolder && $0.name == QuarkShare.transferFolderName }
    }

    /// The items of `folder` a clear may delete: its direct contents only, never the folder
    /// itself. Baidu names items by path, so there an item must also sit under the folder's path.
    static func clearableItems(_ items: [CloudFile], in folder: CloudFile, drive: CloudFilesDrive) -> [CloudFile] {
        items.filter { item in
            guard !item.id.isEmpty, item.id != folder.id else { return false }
            if drive == .baidu { return item.id.hasPrefix(folder.id + "/") }
            return true
        }
    }

    /// Empties the drive's `XiMPlayer转存` folder: every item directly inside it is deleted (to
    /// the drive's recycle bin where it has one), the folder itself and everything outside it
    /// stay. No such folder, or an empty one, clears nothing and is not an error — only Quark
    /// and UC save copies there, the other drives simply may not have the folder yet. Baidu's
    /// own saved copies land in its “我的资源” folder, which is the viewer's, so it is never
    /// touched here. `progress` is called with (done, total) as items are dealt with. Items
    /// that fail do not stop the rest; the throw at the end says how many went and why the
    /// first failure happened (`CloudFilesError.clearFailed`).
    public static func clearTransfers(_ drive: CloudFilesDrive,
                                      progress: @escaping @MainActor @Sendable (Int, Int) -> Void = { _, _ in }) async throws -> Int {
        guard drive.canDelete else {
            throw TVError.unsupported(L10n.text("Deleting from %@ isn't supported here yet.", drive.name))
        }
        switch drive {
        case .quark: return try await QuarkFiles.quark.clearTransfers(progress: progress)
        case .uc: return try await QuarkFiles.uc.clearTransfers(progress: progress)
        default: break
        }
        guard let folder = transferFolder(in: try await list(drive, folder: drive.root)) else { return 0 }
        let items = clearableItems(try await list(drive, folder: folder.id), in: folder, drive: drive)
        guard !items.isEmpty else { return 0 }
        await progress(0, items.count)
        var cleared = 0, failure: String?
        for (index, item) in items.enumerated() {
            do { try await delete(drive, item, parent: folder.id); cleared += 1 }
            catch { if failure == nil { failure = error.localizedDescription } }
            await progress(index + 1, items.count)
        }
        if let failure, cleared < items.count {
            throw CloudFilesError.clearFailed(cleared: cleared, total: items.count, reason: failure)
        }
        return cleared
    }
}

extension CloudFilesDrive {
    /// Whether long-press delete is offered for this drive (its API here can remove files).
    public var canDelete: Bool {
        switch self {
        case .quark, .uc, .pan115, .baidu, .pan123, .xunlei, .aliyun: true
        case .tianyi, .guangya, .alist: false
        }
    }
}
