import Foundation
import Observation

/// The viewer's own groups of sources, across subscriptions. A group only lists sources: Show All and Hide All
/// on it use the same hidden list as everywhere else, so nothing is copied or moved.
@MainActor @Observable public final class CustomSourceGroups {
    public struct Group: Codable, Equatable, Identifiable, Sendable {
        public var id: String
        public var name: String
        public var keys: [String]
    }

    public static let shared = CustomSourceGroups()
    public private(set) var groups: [Group]
    @ObservationIgnored private let defaults: UserDefaults
    private static let storageKey = "customSourceGroups.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        groups = defaults.data(forKey: Self.storageKey).flatMap { try? JSONDecoder().decode([Group].self, from: $0) } ?? []
    }

    /// The same key `HiddenSources` uses, so a source in a group is the source that is hidden.
    public static func key(_ site: Site, origin: URL) -> String {
        EpisodeSkipSettings.scope(origin: site.origin(or: origin), source: site.sourceKey, video: "")
    }

    private func save() {
        if let data = try? JSONEncoder().encode(groups) { defaults.set(data, forKey: Self.storageKey) }
    }

    @discardableResult
    public func create(name: String, keys: [String]) -> Group {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let group = Group(id: UUID().uuidString, name: trimmed.isEmpty ? "Group \(groups.count + 1)" : trimmed, keys: keys)
        groups.append(group)
        save()
        return group
    }

    public func delete(_ id: String) {
        groups.removeAll { $0.id == id }
        save()
    }

    public func add(_ key: String, to id: String) {
        guard let index = groups.firstIndex(where: { $0.id == id }), !groups[index].keys.contains(key) else { return }
        groups[index].keys.append(key)
        save()
    }

    public func remove(_ key: String, from id: String) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[index].keys.removeAll { $0 == key }
        save()
    }

    /// The sources of `group` among `all`, each once, in the order of `all`.
    /// A Telegram channel the group holds under several spellings lists once.
    public func sites(in group: Group, among all: [Site], origin: URL) -> [Site] {
        let wanted = Set(group.keys)
        var seen = Set<String>()
        return TelegramSource.deduplicated(all.filter { site in
            let key = Self.key(site, origin: origin)
            return wanted.contains(key) && seen.insert(key).inserted
        })
    }
}
