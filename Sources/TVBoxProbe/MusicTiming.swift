import Foundation
import TVCore

/// `--music-timing <script path> <query> <label>`: cold start to the first bytes of one song, as the Music
/// page's two entry paths reach it — a playlist the listener opens ("imported playlist"), and a shelf of the
/// Music home — and the same lookup with the extension off, from the built-in catalogs. Prints durations and
/// counts only: no address, no lyrics, no private data. The runner's network is not the phone's, so the
/// absolute seconds are not what a viewer sees; the split between entry load, track listing, channel
/// selection and first bytes is.
extension Probe {
    private static func mseconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
    private static func mf(_ v: Double?) -> String { v.map { String(format: "%.2f", $0) } ?? "-" }
    private struct MTimeout: Error {}
    private static func mlimited<T: Sendable>(_ limit: Double, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask { try await Task.sleep(for: .seconds(limit)); throw MTimeout() }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }
    private static func mkind(_ error: Error) -> String { error is MTimeout ? "timeout" : String(describing: type(of: error)) }

    @MainActor static func musicTiming(script: String, query: String, label: String) async throws {
        setvbuf(stdout, nil, _IONBF, 0)
        print("timing[\(label)] query-length=\(query.count)")
        // The subscription's music channels, as the app lists them; without one only the entry loads are timed.
        if CloudSources.current == nil, let address = ProcessInfo.processInfo.environment["SOURCES_URL"].flatMap(URL.init(string:)) {
            // A wrong or unreadable address never stops the timing: the bundled sources still run.
            do { CloudSources.current = try await CloudSources.fetch(http: HTTPClient(), address: address) }
            catch { print("timing[\(label)] channels-error=\(mkind(error))") }
        }
        print("timing[\(label)] channels=\(CloudMusic.current?.channels.count ?? 0)")

        // Imported as Settings imports it; adding the same text again keeps one entry.
        let text = try String(contentsOfFile: script, encoding: .utf8)
        let t0 = ContinuousClock.now
        let item = try await MusicExtensionLibrary.shared.add(script: text, origin: nil)
        print("timing[\(label)] extension import=\(mf(mseconds(t0.duration(to: .now))))s functions=\(item.functions.count)")
        let catalog = MusicExtensionCatalog()
        let preference = MusicPreferences.load().quality
        let match: (MusicTrack) -> Bool = { $0.title.localizedCaseInsensitiveContains(query) }

        // Path A, the imported-playlist entry: search the extension's playlists, open the first, find the song.
        let aBegin = ContinuousClock.now
        do {
            let lists = try await mlimited(60) { try await catalog.searchCollections(query, kind: .playlist, page: 1) }
            let entry = mseconds(aBegin.duration(to: .now))
            guard let list = lists.first else {
                print("timing[\(label)] playlist entry=\(mf(entry))s lists=0")
                throw TVError.emptyPlaylist
            }
            let t1 = ContinuousClock.now
            let songs = try await mlimited(60) { try await catalog.tracks(of: list) }
            let tracks = mseconds(t1.duration(to: .now))
            guard let song = songs.first(where: match) else {
                print("timing[\(label)] playlist entry=\(mf(entry))s tracks=\(mf(tracks))s songs=\(songs.count) match=0")
                throw TVError.emptyPlaylist
            }
            print("timing[\(label)] playlist entry=\(mf(entry))s tracks=\(mf(tracks))s songs=\(songs.count)")
            await selectAndFirstBytes(song, preference: preference, tag: "timing[\(label)] playlist")
            print("timing[\(label)] playlist total=\(mf(mseconds(aBegin.duration(to: .now))))s")
        } catch { print("timing[\(label)] playlist failed=\(mkind(error))") }

        // Path B, the home entry: the shelves an opening Music page builds, then the song from one of them.
        let bBegin = ContinuousClock.now
        do {
            let shelves = try await mlimited(120) { try await catalog.browseSections() }
            let entry = mseconds(bBegin.duration(to: .now))
            var tracks: Double = 0, song: MusicTrack?
            outer: for shelf in shelves.prefix(4) {
                for collection in shelf.collections.prefix(3) {
                    let t1 = ContinuousClock.now
                    guard let songs = try? await mlimited(60, { try await catalog.tracks(of: collection) }) else { continue }
                    tracks += mseconds(t1.duration(to: .now))
                    if let found = songs.first(where: match) { song = found; break outer }
                }
            }
            print("timing[\(label)] home entry=\(mf(entry))s shelves=\(shelves.count) tracks=\(mf(tracks))s match=\(song != nil ? 1 : 0)")
            if let song {
                await selectAndFirstBytes(song, preference: preference, tag: "timing[\(label)] home")
                print("timing[\(label)] home total=\(mf(mseconds(bBegin.duration(to: .now))))s")
            }
        } catch { print("timing[\(label)] home failed=\(mkind(error))") }

        // The same lookup with the extension off: the built-in catalogs only.
        MusicExtensionLibrary.shared.setEnabled(item.id, false)
        let cBegin = ContinuousClock.now
        do {
            var song: MusicTrack?, search: Double = 0
            for source in [QQMusicCatalog(), NeteaseMusicCatalog()] as [any MusicCatalogSource] {
                let t1 = ContinuousClock.now
                guard let found = try? await mlimited(30) { try await source.search(query, page: 1) }, !found.isEmpty else { continue }
                search += mseconds(t1.duration(to: .now))
                song = found.first(where: match) ?? found.first
                break
            }
            print("timing[\(label)] extoff search=\(mf(search))s match=\(song != nil ? 1 : 0)")
            if let song {
                await selectAndFirstBytes(song, preference: preference, tag: "timing[\(label)] extoff")
                print("timing[\(label)] extoff total=\(mf(mseconds(cBegin.duration(to: .now))))s")
            }
        } catch { print("timing[\(label)] extoff failed=\(mkind(error))") }
        MusicExtensionLibrary.shared.setEnabled(item.id, true)
    }

    /// Channel selection as playing the song would do it, then a ranged read for the first audio bytes.
    @MainActor private static func selectAndFirstBytes(_ track: MusicTrack, preference: MusicQualityPreference, tag: String) async {
        let resolver = MusicResolver(preferences: MusicPreferences.load())
        guard resolver.hasChannels else { print("\(tag) select skipped: no music channels"); return }
        let t1 = ContinuousClock.now
        do {
            let selection = try await mlimited(30) { try await resolver.select(track, preference: preference) }
            let select = mseconds(t1.duration(to: .now))
            var request = URLRequest(url: selection.stream.url, timeoutInterval: 20)
            for (key, value) in selection.stream.headers { request.setValue(value, forHTTPHeaderField: key) }
            request.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
            let t2 = ContinuousClock.now
            var firstByte: Double?, status = 0
            do {
                let (bytes, response) = try await URLSession.shared.bytes(for: request)
                status = (response as? HTTPURLResponse)?.statusCode ?? 0
                for try await _ in bytes { firstByte = mseconds(t2.duration(to: .now)); break }
            } catch { print("\(tag) firstbyte-error=\(mkind(error))") }
            print("\(tag) channel=\(selection.candidate.provider.rawValue) select=\(mf(select))s firstbyte=\(mf(firstByte))s http=\(status) format=\(selection.probe.format.label) degraded=\(selection.degraded) attempts=\(selection.attempts.count)")
        } catch { print("\(tag) select failed in \(mf(mseconds(t1.duration(to: .now))))s: \(MusicProviderError(error).detail)") }
    }
}
