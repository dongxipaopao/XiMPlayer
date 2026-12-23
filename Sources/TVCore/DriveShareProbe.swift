import Foundation

/// Whether a drive share line （夸克 / UC / 百度网盘 / 迅雷） on a detail page still answers.
/// Checked as the page opens, without holding it up: a line that already expanded into
/// episodes is alive by construction, a bare share placeholder is probed in the background,
/// and only a definite refusal from the drive marks it dead — a slow or unreachable drive
/// stays `unknown`, never a false dead.
public enum DriveShareHealth: Sendable, Equatable {
    case checking, alive, dead, unknown
}

public enum DriveShareProbe {
    /// How long a probe may take before the line is left `unknown` instead of guessed at.
    static let timeout: Duration = .seconds(8)

    /// The health each drive line starts with, by flag, plus the bare share addresses that
    /// still need probing. Non-drive lines get no entry and show no badge.
    public static func initial(episodes: [Episode]) -> (health: [String: DriveShareHealth], probes: [String: String]) {
        var health: [String: DriveShareHealth] = [:]
        var probes: [String: String] = [:]
        for episode in episodes {
            guard let kind = kind(of: episode.address) else { continue }
            switch kind {
            case .file:
                health[episode.flag] = .alive
                probes[episode.flag] = nil
            case .share:
                if health[episode.flag] != .alive {
                    health[episode.flag] = .checking
                    if probes[episode.flag] == nil { probes[episode.flag] = episode.address }
                }
            }
        }
        return (health, probes)
    }

    /// A drive line's episodes without its bare-share placeholders (夸克 / UC / 百度网盘 /
    /// 迅雷 sitting among 1-2 / 2-2): episodes are only the playable files, so a source-name
    /// placeholder never stands beside real episodes. It stands only when the line has no
    /// playable file at all, so a dead share still shows its source and tapping it says why.
    /// Cached or plugin-built details can carry the placeholder beside real episodes,
    /// bypassing expansion, so this runs at parse and again in the detail page.
    public static func droppingPlaceholders(_ episodes: [Episode]) -> [Episode] {
        guard episodes.contains(where: { kind(of: $0.address) == .file }) else { return episodes }
        return episodes.filter { kind(of: $0.address) != .share }
    }

    /// The old Xunlei-only name; every drive's placeholder drops the same way now.
    public static func droppingXunleiPlaceholder(_ episodes: [Episode]) -> [Episode] {
        droppingPlaceholders(episodes)
    }

    enum AddressKind { case file, share }

    /// A drive address naming one file inside a share (the share expanded, so it answered),
    /// or the bare share itself (expansion couldn't list it, so it needs a probe).
    static func kind(of address: String) -> AddressKind? {
        if let share = QuarkShare.address(address) { return share.fid == nil ? .share : .file }
        if let url = URL(string: address), let link = BaiduShareLink(url: url) { return link.fid == nil ? .share : .file }
        if let share = XunleiShare.address(address) { return share.fid == nil ? .share : .file }
        if let share = Yun139Share.address(address) { return share.coID == nil ? .share : .file }
        return nil
    }

    /// Whether every drive episode is still a bare-share placeholder (expansion
    /// failed) and no line expanded into files: such a detail must not be
    /// served from cache or left standing once the share answers again (R32).
    /// A detail with no drive episodes at all is not placeholder-only.
    public static func isPlaceholderOnly(_ episodes: [Episode]) -> Bool {
        var sawShare = false
        for episode in episodes {
            switch kind(of: episode.address) {
            case .file: return false
            case .share: sawShare = true
            case nil: break
            }
        }
        return sawShare
    }

    /// Probes one bare share address. Never throws and never blocks past `timeout`:
    /// a timeout, a network failure, a sign-in or captcha demand all read as `unknown`.
    public static func probe(_ address: String) async -> DriveShareHealth {
        await withTaskGroup(of: DriveShareHealth?.self) { group in
            group.addTask { await check(address) }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? .unknown
        }
    }

    private static func check(_ address: String) async -> DriveShareHealth {
        do {
            if let share = QuarkShare.address(address) {
                // The share token is the cheapest definite answer: a live share issues one
                // to a guest, a dead one refuses with its reason.
                let drive = QuarkShare.listingDrive(for: share, signedIn: QuarkShare.signedIn(uc: share.uc))
                _ = try await drive.shareToken(share)
                return .alive
            }
            if let url = URL(string: address), let link = BaiduShareLink(url: url) {
                let videos = try await BaiduFiles.shared.shareVideos(from: link)
                return videos.isEmpty ? .dead : .alive
            }
            if XunleiShare.address(address) != nil {
                return try await XunleiShare.probe(address) ? .alive : .dead
            }
            if let share = Yun139Share.address(address) {
                let videos = try await Yun139Share.videos(of: share, limit: 1)
                return videos.isEmpty ? .dead : .alive
            }
            return .unknown
        } catch {
            return isDefiniteRefusal(error) ? .dead : .unknown
        }
    }

    /// The drive said the share itself is gone (expired, cancelled, wrong extraction code),
    /// as opposed to the request merely failing. Anything ambiguous is not a refusal.
    static func isDefiniteRefusal(_ error: Error) -> Bool {
        if error is CloudFilesError { return false }
        let text = error.localizedDescription.lowercased()
        let markers = [
            "no longer available", "has expired", "may have expired", "extraction code",
            "no playable video", "no video", "失效", "已过期", "过期", "不存在",
            "已取消", "取消分享", "分享已", "违规", "提取码错误", "密码错误",
            "not_found", "share_expired", "invalid_share", "share_not_exist",
        ]
        return markers.contains { text.contains($0) }
    }
}
