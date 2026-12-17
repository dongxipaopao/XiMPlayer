import Foundation
import Testing
@testable import TVCore

private let origin = URL(string: "https://one.example/a.json")!
private let other = URL(string: "https://two.example/b.json")!

private func channel(_ name: String, url: String = "https://example.com/a.m3u8") -> Channel {
    Channel(name: name, group: "TV", url: URL(string: url)!)
}

private func video(_ id: String, origin: URL) -> FavoriteVideo {
    FavoriteVideo(origin: origin, sourceKey: "src", sourceName: "Source", videoID: id, videoName: id, poster: nil, posterHeaders: [:], year: nil)
}

private func episode(_ id: String, flag: String, name: String, episodeID: String) -> FavoriteEpisode {
    FavoriteEpisode(video: video(id, origin: origin), episodeFlag: flag, episodeName: name, episodeID: episodeID)
}

@Test @MainActor func legacyChannelFavoritesKeepTheirOrderAsLiveItems() throws {
    let suite = "favorites." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let saved = [channel("First"), channel("Second")]
    defaults.set(try JSONEncoder().encode(saved), forKey: "favorites")
    let favorites = Favorites(defaults: defaults)
    #expect(favorites.items.map(\.kind) == [.live, .live])
    #expect(favorites.listed.isEmpty)
    let document = try JSONDecoder().decode(FavoriteDocument.self, from: try #require(defaults.data(forKey: "favorites")))
    #expect(document.version == 2)
    #expect(Favorites(defaults: defaults).items.count == 2)
}

/// Shows saved by the earlier list (`videoFavorites`, written by `VideoFavorite`) join Favorites once, newest first,
/// without their episode addresses; one unfavorited afterwards stays removed.
@Test @MainActor func showsFromTheEarlierListAreAdoptedOnce() throws {
    let suite = "favorites." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let site = Site(key: "movies", name: "Movies", type: 1, api: "https://api.example/movies", raw: ["key": .string("movies")])
    let other = Site(key: "shows", name: "Shows", type: 1, api: "https://api.example/shows", raw: ["key": .string("shows")])
    let video = Video(id: "42", name: "Series", poster: URL(string: "https://img.example/42.jpg"), year: "2024", remarks: "更新至10集",
                      synopsis: "Plot", episodes: [Episode(id: "0-0", name: "第1集", address: "https://cdn.example/1.m3u8?sign=x", flag: "line")])
    // Newest first, as the earlier list kept them.
    let earlier = [VideoFavorite(origin: origin, site: other, video: video), VideoFavorite(origin: origin, site: site, video: video)]
    defaults.set(try JSONEncoder().encode(earlier), forKey: "videoFavorites")

    let favorites = Favorites(defaults: defaults)
    let shows = favorites.items.compactMap { item -> FavoriteVideo? in if case .video(let show) = item { show } else { nil } }
    #expect(shows.map(\.sourceKey) == ["shows", "movies"])
    #expect(shows.allSatisfy { $0.videoName == "Series" && $0.year == "2024" && $0.poster == video.poster })
    #expect(String(decoding: try #require(defaults.data(forKey: "favorites")), as: UTF8.self).contains("m3u8") == false)

    favorites.toggle(.video(shows[0]))
    #expect(Favorites(defaults: defaults).items.count == 1)
}

@Test @MainActor func togglingAFavoriteInsertsItFirstAndRemovesTheSameItem() throws {
    let suite = "favorites." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let favorites = Favorites(defaults: defaults)
    let film = FavoriteItem.video(video("show", origin: origin))
    let song = FavoriteItem.music(MusicTrack(platform: .qq, songID: "9", title: "Song", artists: ["A"]))
    favorites.toggle(film)
    favorites.toggle(song)
    #expect(favorites.items.map(\.key) == [song.key, film.key])
    favorites.toggle(FavoriteItem.video(video("show", origin: origin)))
    #expect(!favorites.contains(film))
    #expect(favorites.contains(song))
    #expect(!favorites.contains(FavoriteItem.video(video("show", origin: other))))
}

@Test @MainActor func videoAndEpisodeFavoritesStayIndependentAndIgnoreEpisodeIndex() {
    let favorites = Favorites(defaults: UserDefaults(suiteName: "favorites." + UUID().uuidString)!)
    let film = FavoriteItem.video(video("show", origin: origin))
    let first = FavoriteItem.episode(episode("show", flag: "m3u8", name: "第1集", episodeID: "0-0"))
    let renamedIndex = FavoriteItem.episode(episode("show", flag: "m3u8", name: "第1集", episodeID: "4-2"))
    let otherEpisode = FavoriteItem.episode(episode("show", flag: "m3u8", name: "第2集", episodeID: "0-1"))
    favorites.toggle(film)
    favorites.toggle(first)
    #expect(favorites.contains(film))
    #expect(favorites.contains(renamedIndex))
    #expect(!favorites.contains(otherEpisode))
    favorites.toggle(renamedIndex)
    #expect(favorites.contains(film))
    #expect(!favorites.contains(first))
}

@Test @MainActor func musicAndCloudFavoritesUseTheirOwnIdentity() {
    let favorites = Favorites(defaults: UserDefaults(suiteName: "favorites." + UUID().uuidString)!)
    let song = MusicTrack(platform: .qq, songID: "9", title: "Song", artists: ["A"])
    var retitled = song
    retitled.title = "Other title"
    favorites.toggle(.music(song))
    #expect(favorites.contains(.music(retitled)))
    let file = FavoriteCloudFile(driveKey: "quark", folderID: "folder", folderName: "Folder", fileID: "file", fileName: "a.mp4", size: 10)
    var resized = file
    resized.size = 99
    favorites.toggle(.cloud(file))
    #expect(favorites.contains(.cloud(resized)))
    var otherDrive = file
    otherDrive.driveKey = "uc"
    #expect(!favorites.contains(.cloud(otherDrive)))
}

@Test func historyFavoriteIsTheVideoOrTheCloudFile() {
    var context = PlaybackHistoryContext(origin: origin, sourceKey: "src", sourceName: "Source", videoID: "show", videoName: "Show", poster: nil, episodeID: "0-0", episodeName: "第1集", episodeFlag: "m3u8")
    let entry = PlaybackHistoryEntry(context: context, position: 12, duration: 0, updatedAt: Date())
    let item = entry.favoriteItem()
    #expect(item.matches(.video(video("show", origin: origin))))
    // Moving on to another episode or line of the same show keeps matching the same video favorite.
    let later = PlaybackHistoryEntry(
        context: PlaybackHistoryContext(origin: origin, sourceKey: "src", sourceName: "Source", videoID: "show", videoName: "Show", poster: nil, episodeID: "1-4", episodeName: "第5集", episodeFlag: "other"),
        position: 30, duration: 100, updatedAt: Date()
    )
    #expect(later.favoriteItem().matches(item))
    context = PlaybackHistoryContext(origin: URL(string: "tvbox-files://quark")!, sourceKey: CloudFiles.sourceKey, sourceName: "Quark", videoID: "folder", videoName: "Folder", poster: nil, episodeID: "file", episodeName: "a.mp4", episodeFlag: "quark")
    let cloud = PlaybackHistoryEntry(context: context, position: 1, duration: 0, updatedAt: Date()).favoriteItem()
    #expect(cloud.kind == .cloud)
}

@Test func episodeResumeUsesOnlyTheMatchingHistoryEpisode() {
    let saved = episode("show", flag: "m3u8", name: "第1集", episodeID: "0-0")
    let matching = PlaybackHistoryEntry(context: saved.historyContext(), position: 40, duration: 100, updatedAt: Date())
    var otherContext = saved.historyContext()
    otherContext = PlaybackHistoryContext(origin: origin, sourceKey: "src", sourceName: "Source", videoID: "show", videoName: "Show", poster: nil, episodeID: "0-1", episodeName: "第2集", episodeFlag: "m3u8")
    let other = PlaybackHistoryEntry(context: otherContext, position: 80, duration: 100, updatedAt: Date())
    #expect(saved.resumePosition(in: [matching]) == 40)
    #expect(saved.resumePosition(in: [other]) == 0)
    let finished = PlaybackHistoryEntry(context: saved.historyContext(), position: 100, duration: 100, updatedAt: Date())
    #expect(saved.resumePosition(in: [finished]) == 0)
}

@Test @MainActor func likedSongsListNewestFirstAndSurviveAReload() throws {
    let suite = "favorites." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let favorites = Favorites(defaults: defaults)
    let first = MusicTrack(platform: .qq, songID: "1", title: "First", artists: ["A"])
    let second = MusicTrack(platform: .netease, songID: "2", title: "Second", artists: ["B"])
    favorites.toggle(.music(first))
    favorites.toggle(.music(second))
    #expect(favorites.musicTracks.map(\.title) == ["Second", "First"])
    #expect(Favorites(defaults: defaults).musicTracks.map(\.id) == [second.id, first.id])
    favorites.toggle(.music(second))
    #expect(favorites.musicTracks.map(\.title) == ["First"])
}

@Test @MainActor func emptyKindsStayEmptyUntilSomethingIsSaved() {
    let favorites = Favorites(defaults: UserDefaults(suiteName: "favorites." + UUID().uuidString)!)
    favorites.toggle(.video(video("show", origin: origin)))
    #expect(favorites.items(.video).count == 1)
    #expect(favorites.items(.episode).isEmpty)
    #expect(favorites.items(.music).isEmpty)
    #expect(favorites.items(.cloud).isEmpty)
    #expect(favorites.items(.live).isEmpty)
}

@Test @MainActor func filterKindsAreThoseSavedInSectionOrder() {
    let favorites = Favorites(defaults: UserDefaults(suiteName: "favorites." + UUID().uuidString)!)
    #expect(favorites.kinds.isEmpty)
    favorites.toggle(.music(MusicTrack(platform: .qq, songID: "9", title: "Song", artists: ["A"])))
    favorites.toggle(.video(video("show", origin: origin)))
    favorites.toggle(.live(channel("News")))
    favorites.toggle(.video(video("other", origin: origin)))
    #expect(favorites.kinds == [.live, .video, .music])
    favorites.toggle(.live(channel("News")))
    #expect(favorites.kinds == [.video, .music])
}

@Test func listingVideoKeepsPosterTransportHeaders() throws {
    let poster = URL(string: "https://img.example/art/@2x.jpg")!
    let headers = ["Referer": "https://cdn.example/", "User-Agent": "Example Agent", "Cookie": "id=1"]
    let saved = FavoriteVideo(origin: origin, sourceKey: "src", sourceName: "Source", videoID: "show", videoName: "Show", poster: poster, posterHeaders: headers, year: "2024")
    let listing = try #require(saved.listingVideo())
    let plain = try #require(PosterResource(address: poster.absoluteString, origin: origin))
    #expect(listing.poster == plain.url)
    #expect(listing.posterHeaders == headers)
    #expect(listing.id == "show")
    #expect(listing.name == "Show")
    #expect(listing.year == "2024")
    let bare = FavoriteVideo(origin: origin, sourceKey: "src", sourceName: "Source", videoID: "show", videoName: "Show", poster: poster, posterHeaders: [:], year: nil)
    let withoutHeaders = try #require(bare.listingVideo())
    #expect(withoutHeaders.poster == plain.url)
    #expect(withoutHeaders.posterHeaders.isEmpty)
}

/// Liked albums and playlists (#720) keep their own list, newest first, and survive a relaunch. The favorites
/// document stays as it was, so an older build still reads it.
@Test @MainActor func likedAlbumsAndPlaylistsAreKeptApartFromTheFavoritesDocument() throws {
    let suite = "favorites." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let album = MusicCollection(kind: .album, platform: .qq, collectionID: "a1", title: "Album", subtitle: "Artist")
    let playlist = MusicCollection(kind: .playlist, platform: .netease, collectionID: "p1", title: "Playlist")
    let favorites = Favorites(defaults: defaults)
    favorites.toggle(.live(channel("News")))
    favorites.toggle(album)
    favorites.toggle(playlist)
    #expect(favorites.musicCollections.map(\.id) == [playlist.id, album.id])
    #expect(favorites.contains(album))

    let reopened = Favorites(defaults: defaults)
    #expect(reopened.musicCollections.map(\.id) == [playlist.id, album.id])
    #expect(reopened.items.count == 1)
    let document = try JSONDecoder().decode(FavoriteDocument.self, from: try #require(defaults.data(forKey: "favorites")))
    #expect(document.items.count == 1)

    reopened.toggle(album)
    #expect(Favorites(defaults: defaults).musicCollections.map(\.id) == [playlist.id])
    #expect(!Favorites(defaults: defaults).contains(album))
}

@Test @MainActor func importingTheSameSharedPlaylistKeepsOneInBothLibraries() throws {
    let suite = "favorites." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let playlist = MusicCollection(kind: .playlist, platform: .netease, collectionID: "share", title: "Shared Playlist")
    let favorites = Favorites(defaults: defaults)
    let mine = MusicPlaylists(defaults: defaults)
    for _ in 0..<2 {
        favorites.like(playlist)
        mine.importPlaylist(playlist)
    }
    #expect(Favorites(defaults: defaults).musicCollections.map(\.id) == [playlist.id])
    #expect(MusicPlaylists(defaults: defaults).playlists.map { $0.source?.id } == [playlist.id])
    #expect(favorites.musicTracks.isEmpty)
}

@Test @MainActor func discoverTitlesAreSavedNewestFirstAndSurviveReopening() throws {
    let suite = "favorites." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    func title(_ id: Int, _ type: TMDBMatch.MediaType) -> TMDBCatalog.Item {
        TMDBCatalog.Item(id: id, mediaType: type, name: "T\(id)", originalName: "T\(id)", year: 2024, overview: "", poster: nil, backdrop: nil, rating: nil, genreIDs: [])
    }
    let favorites = Favorites(defaults: defaults)
    favorites.toggle(title(1, .movie)); favorites.toggle(title(1, .tv)); favorites.toggle(title(2, .movie))
    #expect(favorites.discoverTitles.map(\.key) == ["movie:2", "tv:1", "movie:1"])
    #expect(favorites.contains(title(1, .movie)) && favorites.listed.isEmpty)
    #expect(Favorites(defaults: defaults).discoverTitles.map(\.key) == ["movie:2", "tv:1", "movie:1"])
    favorites.toggle(title(1, .tv))
    #expect(!favorites.contains(title(1, .tv)) && favorites.contains(title(1, .movie)))
    #expect(Favorites(defaults: defaults).discoverTitles.map(\.key) == ["movie:2", "movie:1"])
}

/// The More tile's count matches the Favorites page (#T262): films, series, single episodes and Discover titles;
/// a liked song is on the Music page and stays out of the count, though `listed` still carries it.
@Test @MainActor func moreTileCountsOnlyWhatTheFavoritesPageLists() throws {
    let suite = "favorites." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let favorites = Favorites(defaults: defaults)
    favorites.toggle(.video(video("film", origin: origin)))
    favorites.toggle(.episode(episode("show", flag: "line", name: "第1集", episodeID: "0-0")))
    favorites.toggle(.music(MusicTrack(platform: .qq, songID: "song1", title: "Song", artists: ["Singer"])))
    favorites.toggle(TMDBCatalog.Item(id: 7, mediaType: .movie, name: "Found", originalName: "Found", year: 2024,
                                      overview: "", poster: nil, backdrop: nil, rating: nil, genreIDs: []))
    // The Discover title is kept apart in discoverTitles; `listed` carries the song, newest first.
    #expect(favorites.listed.count == 3)
    #expect(favorites.filmsAndSeries.map(\.kind) == [.episode, .video])
    #expect(favorites.filmsAndSeriesCount == 3)
    #expect(Favorites(defaults: defaults).filmsAndSeriesCount == 3)
    favorites.toggle(.video(video("film", origin: origin)))
    #expect(favorites.filmsAndSeriesCount == 2)
}

@Test func neteaseSearchAcceptsWholeShareAndRejectsOtherLinks() {
    #expect(MusicSharedLink.mentionsNetEasePlaylist("分享歌单: 测试收藏 https://163cn.tv/Example8 (@网易云音乐)"))
    #expect(MusicSharedLink.mentionsNetEasePlaylist("参考 https://example.com/hello 歌单 https://music.163.com/playlist?id=123"))
    #expect(!MusicSharedLink.mentionsNetEasePlaylist("https://music.163.com/song?id=123"))
    #expect(!MusicSharedLink.mentionsNetEasePlaylist("https://evil163cn.tv/Example8"))
    #expect(!MusicSharedLink.mentionsNetEasePlaylist("https://open.spotify.com/playlist/abc"))
    #expect(!MusicSharedLink.mentionsNetEasePlaylist("晴天 - 周杰伦\n告白气球 - 周杰伦"))
}
