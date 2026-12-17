import Foundation
import Testing
@testable import TVCore

private func song(_ title: String, _ id: String) -> MusicTrack {
    MusicTrack(platform: .qq, songID: id, title: title, artists: ["A"], duration: 200)
}

/// #1568: the listener's own playlists keep their names, their songs in order, and survive a restart.
@MainActor @Test func playlistsAreMadeFilledRenamedAndKept() throws {
    let suite = "playlists-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let playlists = MusicPlaylists(defaults: defaults)
    let a = song("A", "1"), b = song("B", "2"), c = song("C", "3")

    // From a song's menu: no name is asked, so it takes the fallback, numbered when taken.
    let first = playlists.create(name: "", fallback: "New Playlist", tracks: [a, a])
    let second = playlists.create(name: "  ", fallback: "New Playlist")
    let named = playlists.create(name: " Road ", fallback: "New Playlist")
    #expect(first.name == "New Playlist" && second.name == "New Playlist 2" && named.name == "Road")
    #expect(first.tracks == [a])
    // Newest first.
    #expect(playlists.playlists.map(\.id) == [named.id, second.id, first.id])

    // A song is in a playlist once, in the order added.
    #expect(playlists.add([b, a, c], to: first.id) == 2)
    #expect(playlists.add([b], to: first.id) == 0)
    #expect(playlists.add([b], to: "missing") == 0)
    #expect(playlists.playlist(first.id)?.tracks == [a, b, c])
    playlists.remove(b, from: first.id)
    #expect(playlists.playlist(first.id)?.tracks == [a, c])

    playlists.rename(first.id, to: " Evening ")
    playlists.rename(second.id, to: "   ")
    #expect(playlists.playlist(first.id)?.name == "Evening" && playlists.playlist(second.id)?.name == "New Playlist 2")
    playlists.delete(second.id)

    let reopened = MusicPlaylists(defaults: defaults)
    #expect(reopened.playlists.map(\.name) == ["Road", "Evening"])
    #expect(reopened.playlist(first.id)?.tracks == [a, c])
}

/// An imported playlist refreshes from its source: new songs join the end, the listener's
/// removals stay out and the order they made is untouched (#290).
@MainActor @Test func importedPlaylistRefreshesKeepingLocalOrderAndRemovals() async throws {
    let suite = "playlists-import-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let playlists = MusicPlaylists(defaults: defaults)
    let source = MusicCollection(kind: .playlist, platform: .netease, collectionID: "42", title: "Evening")
    let a = song("A", "1"), b = song("B", "2"), c = song("C", "3"), d = song("D", "4")

    let imported = playlists.importPlaylist(source, tracks: [a, b])
    #expect(imported.source == source)
    #expect(imported.name == "Evening")

    // Importing the same collection again finds the playlist made before, untouched.
    #expect(playlists.importPlaylist(source, tracks: [c]).id == imported.id)
    #expect(playlists.playlists.count == 1)
    #expect(playlists.playlist(imported.id)?.tracks == [a, b])

    // The listener removes one song; the source lists two new ones in another order.
    playlists.remove(a, from: imported.id)
    var fetchCount = 0
    let added = try await playlists.refresh(imported.id) { collection in
        fetchCount += 1
        #expect(collection == source)
        return [c, a, d]
    }
    #expect(fetchCount == 1)
    #expect(added == 2)
    // b kept its place, a stayed out, c and d joined the end in the source's order.
    #expect(playlists.playlist(imported.id)?.tracks == [b, c, d])

    // Nothing new changes nothing; a playlist without a source never fetches.
    #expect(try await playlists.refresh(imported.id) { _ in [a, b, c, d] } == 0)
    let plain = playlists.create(name: "Mine", fallback: "Mine")
    #expect(try await playlists.refresh(plain.id) { _ in throw MusicProviderError.noMatch } == 0)

    // The source, the removals and the order survive a restart.
    let reopened = MusicPlaylists(defaults: defaults)
    #expect(reopened.playlist(imported.id)?.source == source)
    #expect(reopened.playlist(imported.id)?.removedFromSource == [a.id])
    #expect(reopened.playlist(imported.id)?.tracks == [b, c, d])
}

/// The playlists' order is the listener's: one step at a time from a playlist's menu (#290).
@MainActor @Test func playlistsMoveUpAndDown() throws {
    let suite = "playlists-move-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let playlists = MusicPlaylists(defaults: defaults)
    let first = playlists.create(name: "First", fallback: "X")
    let second = playlists.create(name: "Second", fallback: "X")
    let third = playlists.create(name: "Third", fallback: "X")
    // Newest first: Third, Second, First.
    #expect(playlists.playlists.map(\.id) == [third.id, second.id, first.id])

    playlists.moveUp(first.id)
    #expect(playlists.playlists.map(\.id) == [third.id, first.id, second.id])
    playlists.moveUp(first.id)
    #expect(playlists.playlists.map(\.id) == [first.id, third.id, second.id])
    // Already at the top: nothing changes.
    playlists.moveUp(first.id)
    #expect(playlists.playlists.map(\.id) == [first.id, third.id, second.id])
    playlists.moveDown(first.id)
    #expect(playlists.playlists.map(\.id) == [third.id, first.id, second.id])
    // A missing playlist moves nothing.
    playlists.moveUp("missing")
    playlists.moveDown("missing")
    #expect(playlists.playlists.map(\.id) == [third.id, first.id, second.id])

    let reopened = MusicPlaylists(defaults: defaults)
    #expect(reopened.playlists.map(\.id) == [third.id, first.id, second.id])
}

/// Playlists saved before imports existed carry no source fields and still load (#290).
@MainActor @Test func playlistsSavedBeforeImportsStillLoad() async throws {
    let suite = "playlists-legacy-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    // What the encoder wrote before the source fields existed: the same record, without them.
    let modern = try JSONEncoder().encode([MusicPlaylist(id: "legacy-1", name: "Old", tracks: [song("A", "1")])])
    var legacy = try #require(try JSONSerialization.jsonObject(with: modern) as? [[String: Any]])
    legacy[0].removeValue(forKey: "source")
    legacy[0].removeValue(forKey: "removedFromSource")
    let data = try JSONSerialization.data(withJSONObject: legacy)
    defaults.set(data, forKey: "musicPlaylists")

    let playlists = MusicPlaylists(defaults: defaults)
    let loaded = try #require(playlists.playlist("legacy-1"))
    #expect(loaded.name == "Old")
    #expect(loaded.tracks.map(\.id) == ["qq:1"])
    #expect(loaded.source == nil)
    #expect(loaded.removedFromSource == [])
    // A playlist without a source never fetches.
    #expect(try await playlists.refresh("legacy-1") { _ in throw MusicProviderError.noMatch } == 0)
}

@MainActor @Test func largeSharedPlaylistCompletesTheExistingCopyAndReopensWithoutDuplicates() throws {
    let suite = "netEase-large-share-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let mine = MusicPlaylists(defaults: defaults)
    let liked = Favorites(defaults: defaults)
    let tracks = (1...1693).map { MusicTrack(platform: .netease, songID: String($0), title: "Track \($0)", artists: []) }
    let stale = MusicCollection(kind: .playlist, platform: .netease, collectionID: "42", title: "Old", trackCount: 500)
    let existing = mine.importPlaylist(stale, tracks: Array(tracks.prefix(500)))
    liked.like(stale)
    var current = stale
    current.trackCount = tracks.count
    liked.saveSharedPlaylist(current)
    let completed = mine.saveSharedPlaylist(current, tracks: tracks)
    #expect(completed.id == existing.id)
    #expect(completed.tracks == tracks)
    liked.saveSharedPlaylist(current)
    #expect(mine.saveSharedPlaylist(current, tracks: tracks).id == existing.id)
    let reopenedMine = MusicPlaylists(defaults: defaults)
    let reopenedLiked = Favorites(defaults: defaults)
    #expect(reopenedMine.playlists.count == 1)
    #expect(reopenedMine.playlists.first?.tracks == tracks)
    #expect(reopenedMine.playlists.first?.source?.trackCount == 1693)
    #expect(reopenedLiked.musicCollections == [current])
    #expect(reopenedLiked.musicTracks.isEmpty)
    reopenedMine.remove(tracks[0], from: existing.id)
    reopenedMine.rename(existing.id, to: "My name")
    let updated = reopenedMine.saveSharedPlaylist(current, tracks: tracks + [tracks[1]])
    #expect(updated.name == "My name")
    #expect(updated.tracks == Array(tracks.dropFirst()))
}
