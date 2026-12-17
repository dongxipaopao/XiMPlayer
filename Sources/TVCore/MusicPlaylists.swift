import Foundation
import Observation

/// A playlist the listener made (#1568): a name and songs, in the order they were added.
public struct MusicPlaylist: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var tracks: [MusicTrack]
    public var created: Date
    /// The catalog playlist this one was imported from: opening it pulls the source's new songs
    /// in, while the listener's removals and order stay (#290).
    public var source: MusicCollection?
    /// Catalog song IDs the listener removed from an imported playlist, so a refresh leaves them out.
    public var removedFromSource: [String]

    public init(id: String = UUID().uuidString, name: String, tracks: [MusicTrack] = [], created: Date = Date(),
                source: MusicCollection? = nil, removedFromSource: [String] = []) {
        self.id = id; self.name = name; self.tracks = tracks; self.created = created
        self.source = source; self.removedFromSource = removedFromSource
    }

    /// Playlists saved before imports existed carry no source fields.
    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        id = try box.decode(String.self, forKey: .id)
        name = try box.decode(String.self, forKey: .name)
        tracks = try box.decode([MusicTrack].self, forKey: .tracks)
        created = try box.decode(Date.self, forKey: .created)
        source = try box.decodeIfPresent(MusicCollection.self, forKey: .source)
        removedFromSource = try box.decodeIfPresent([String].self, forKey: .removedFromSource) ?? []
    }
}

/// The listener's own playlists, newest first, kept in user defaults beside the favorites (and so per profile).
@MainActor @Observable public final class MusicPlaylists {
    public private(set) var playlists: [MusicPlaylist] = []
    private let defaults: UserDefaults
    private static let storageKey = "musicPlaylists"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey), let saved = try? JSONDecoder().decode([MusicPlaylist].self, from: data) {
            playlists = saved
        }
    }

    public func playlist(_ id: String) -> MusicPlaylist? { playlists.first { $0.id == id } }

    /// A new playlist at the top. A blank name becomes `fallback`, numbered when that name is taken.
    @discardableResult public func create(name: String, fallback: String, tracks: [MusicTrack] = []) -> MusicPlaylist {
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var ids = Set<String>()
        let unique = tracks.filter { ids.insert($0.id).inserted }
        let playlist = MusicPlaylist(name: typed.isEmpty ? unused(fallback) : typed, tracks: unique)
        playlists.insert(playlist, at: 0)
        save()
        return playlist
    }

    /// Adds the songs not already in the playlist, at its end. Returns how many were added.
    @discardableResult public func add(_ tracks: [MusicTrack], to id: String) -> Int {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return 0 }
        var added = 0
        for track in tracks where !playlists[index].tracks.contains(where: { $0.id == track.id }) {
            playlists[index].tracks.append(track); added += 1
        }
        if added > 0 { save() }
        return added
    }

    public func remove(_ track: MusicTrack, from id: String) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].tracks.removeAll { $0.id == track.id }
        // A song removed from an imported playlist stays out when the source refreshes.
        if playlists[index].source != nil, !playlists[index].removedFromSource.contains(track.id) {
            playlists[index].removedFromSource.append(track.id)
        }
        save()
    }

    /// The catalog playlist saved as one of the listener's own. Importing the same collection
    /// again finds the playlist made before, untouched.
    @discardableResult public func importPlaylist(_ collection: MusicCollection, tracks: [MusicTrack] = []) -> MusicPlaylist {
        if let existing = playlists.first(where: { $0.source?.id == collection.id }) { return existing }
        let made = create(name: collection.title, fallback: collection.title, tracks: tracks)
        guard let index = playlists.firstIndex(where: { $0.id == made.id }) else { return made }
        playlists[index].source = collection
        save()
        return playlists[index]
    }

    /// Re-importing a share fills missing songs in the existing copy instead of duplicating it.
    /// Keep the user's name, order, local additions and deliberate removals.
    @discardableResult public func saveSharedPlaylist(_ collection: MusicCollection, tracks: [MusicTrack]) -> MusicPlaylist {
        let playlist = importPlaylist(collection, tracks: tracks)
        guard let index = playlists.firstIndex(where: { $0.id == playlist.id }) else { return playlist }
        let changedSource = playlists[index].source != collection
        playlists[index].source = collection
        let added = mergeSourceTracks(tracks, at: index)
        if changedSource || added > 0 { save() }
        return playlists[index]
    }

    /// One step toward the top (newer) end of the list.
    public func moveUp(_ id: String) {
        guard let index = playlists.firstIndex(where: { $0.id == id }), index > 0 else { return }
        playlists.swapAt(index, index - 1)
        save()
    }

    /// One step toward the bottom (older) end of the list.
    public func moveDown(_ id: String) {
        guard let index = playlists.firstIndex(where: { $0.id == id }), index + 1 < playlists.count else { return }
        playlists.swapAt(index, index + 1)
        save()
    }

    /// An imported playlist pulls its source's list: songs it never had join the end, songs the
    /// listener removed stay out and the order they made is untouched. Returns how many were added.
    @discardableResult public func refresh(_ id: String, fetch: (MusicCollection) async throws -> [MusicTrack]) async throws -> Int {
        guard let index = playlists.firstIndex(where: { $0.id == id }), let source = playlists[index].source else { return 0 }
        let remote = try await fetch(source)
        guard let fresh = playlists.firstIndex(where: { $0.id == id }) else { return 0 }
        let added = mergeSourceTracks(remote, at: fresh)
        if added > 0 { save() }
        return added
    }

    private func mergeSourceTracks(_ remote: [MusicTrack], at index: Int) -> Int {
        var held = Set(playlists[index].tracks.map(\.id) + playlists[index].removedFromSource)
        let new = remote.filter { held.insert($0.id).inserted }
        playlists[index].tracks += new
        return new.count
    }

    /// A blank name keeps the old one.
    public func rename(_ id: String, to name: String) {
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty, let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].name = typed
        save()
    }

    public func delete(_ id: String) {
        playlists.removeAll { $0.id == id }
        save()
    }

    /// `name`, or `name 2`, `name 3`… when playlists already use it.
    private func unused(_ name: String) -> String {
        let taken = Set(playlists.map(\.name))
        guard taken.contains(name) else { return name }
        var number = 2
        while taken.contains("\(name) \(number)") { number += 1 }
        return "\(name) \(number)"
    }

    private func save() {
        if let data = try? JSONEncoder().encode(playlists) { defaults.set(data, forKey: Self.storageKey) }
    }
}
