import Foundation
import Network
import TVCore

/// A private loopback endpoint for HLS framing compatibility. Only URLs found
/// in this playback's playlists are registered; it is not an open web proxy.
actor HLSProxy {
    /// Upstream transfer counters for the player's loading card. AVPlayer only sees a segment once
    /// the proxy has all of it, so live speed and upstream errors must come from here.
    final class Stats: @unchecked Sendable {
        struct Snapshot { var received: Int64 = 0; var host: String?; var status: Int?; var failure: String? }
        private let lock = NSLock()
        private var value = Snapshot()
        var snapshot: Snapshot { lock.withLock { value } }
        func received(_ count: Int, from host: String?) {
            lock.withLock { value.received += Int64(count); value.host = host ?? value.host; value.status = nil; value.failure = nil }
        }
        func failed(_ host: String?, status: Int?, message: String?) {
            lock.withLock { value.host = host ?? value.host; value.status = status; value.failure = message }
        }
    }
    nonisolated let stats = Stats()
    private let token = UUID().uuidString
    private let headers: [String: String]
    private let queue = DispatchQueue(label: "tvbox.hls")
    private var listener: NWListener?
    private var routes: [String: URL] = [:]
    /// The key each upstream URL was given. A live playlist is fetched again every few seconds and
    /// must name its segments the same way each time; fresh names make AVPlayer fail (-12312).
    private var keys: [URL: String] = [:]
    private var base: URL?
    private var startup: CheckedContinuation<URL, Error>?
    private var firstURL: URL?
    private var firstIsPlaylist = true
    /// Upstream fetches in flight, so `stop` can let go of the
    /// account's one connection at once instead of leaving a segment
    /// downloading behind a reconnect's wait (R90).
    private var fetches: [UUID: Task<Void, Never>] = [:]
    /// R90: a panel adapter asks upstream one at a time. AVPlayer
    /// prefetches segments and reloads the playlist beside each
    /// other; on a one-connection account those parallel asks are
    /// parallel opens, and the panel stops feeding the channel or
    /// title seconds in (点播播几秒断流). Ordinary HLS keeps its
    /// parallel asks.
    private let serial: Bool
    private var fetchBusy = false
    private var fetchWaiters: [CheckedContinuation<Void, Never>] = []
    /// R91: the names this panel open may ask under (`PanelHLS`),
    /// in order, and the one now in use. Empty for a Stalker portal
    /// (its MAG name is the account) and for ordinary HLS. A name
    /// the panel refuses (401/403/406/451) gives way to the next
    /// after a pause — alb4k refused VLC and the native name while
    /// other players, asking as Smarters/okhttp, played — and the
    /// name that answers is remembered for the host.
    private let names: [String]
    private let panelHost: String?
    private var currentName: String?
    private var namesTried: Set<String> = []
    /// One upstream session for a panel open, one connection per
    /// host: the shared pool could hold the playlist's socket idle
    /// — still counted by the panel — beside the segment's.
    private lazy var session: URLSession = {
        guard serial else { return .shared }
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 1
        config.urlCache = nil
        // R96: no cookies on a panel stream ask. The shared jar
        // sent whatever the list asks had set; players that play
        // these panels ask the stream cookieless, under the name
        // alone.
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()
    /// Answers AVPlayer asks for twice (a HEAD, then the GET; a
    /// segment re-asked) are served from here, not opened on the
    /// panel's one connection again. Playlists keep three seconds
    /// (a duplicate ask), segments a minute.
    private struct Cached { var data: Data; var mime: String; var extra: String
                            var code: Int; var at: Date }
    private var cache: [String: Cached] = [:]
    /// R92: set by `stop` before anything else. A queued serve
    /// that wakes after the stop must not create a task on the
    /// session: R91 invalidated the session in `stop`, and the
    /// next queued segment ask creating its task on the invalidated
    /// session aborted the app (2026-12-28 diagnostics, SIGABRT in
    /// CFNetwork/Foundation from this file, twice, on leaving a
    /// channel/title — 还闪退). The session is never invalidated
    /// now; it goes with the adapter, and `stopped` turns queued
    /// asks away.
    private var stopped = false
    private static var upstreamConfig: URLSessionConfiguration {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 1
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return config
    }
    /// R95: ONE upstream session for the whole panel open, its
    /// connection kept alive and reused ask after ask, as the
    /// players that play these panels do. R92-R94 built a fresh
    /// session per ask: every playlist and segment was a new
    /// connection to a one-connection account, which reads as
    /// sharing and is answered HTTP 401. The router hands each
    /// task its own chunk stream; `stop` cancels the tasks and
    /// invalidates the session only after `stopped` turns queued
    /// asks away, so no task is ever created on an invalidated
    /// session (the R91 SIGABRT).
    private let feedRouter = ChunkFeedRouter()
    private lazy var upstreamSession: URLSession = URLSession(
        configuration: Self.upstreamConfig, delegate: feedRouter, delegateQueue: nil)
    private var cacheOrder: [String] = []
    private var cacheBytes = 0
    init(headers: [String: String], serial: Bool = false,
         names: [String] = [], panelHost: String? = nil) {
        self.headers = headers; self.serial = serial
        // R95: a name whose segment was refused lately goes last.
        var ordered = names
        if let panelHost, let bad = PanelNameMemory.shared.segmentRefusedName(panelHost),
           let index = ordered.firstIndex(of: bad), ordered.count > 1 {
            ordered.remove(at: index); ordered.append(bad)
        }
        self.names = ordered; self.panelHost = panelHost
        self.currentName = ordered.first
    }
    /// The name remembered for a panel host, and whether every name
    /// was refused there lately (`PanelHLS.refusedAllFresh`).
    static func rememberedName(host: String?) -> String? {
        guard let host else { return nil }
        let stored = (UserDefaults.standard.dictionary(forKey: "panelVidUA")?[host]) as? String
        // R96: a remembered browser/Kodi/Chrome name (persisted
        // before R95 on a playlist answer, or by R92-R95's
        // list-name-first ask) is pollution, not knowledge: it was
        // asked first on every open and refused first. Drop it so
        // the rotation starts from the native name as apl-tv does.
        guard let valid = PanelHLS.validRememberedName(stored) else {
            if stored != nil {
                var map = UserDefaults.standard.dictionary(forKey: "panelVidUA") ?? [:]
                map[host] = nil
                UserDefaults.standard.set(map, forKey: "panelVidUA")
                Diagnostics.shared.record(.warning, "player",
                    "panel remembered name dropped host=\(host) name=\(PanelHLS.nameLabel(stored))")
            }
            return nil
        }
        return valid
    }
    /// The formats the account offered for this host, as recorded
    /// when its lists loaded (`xtreamAuth`), for the open's log.
    static func offeredFormats(host: String?) -> [String] {
        guard let host else { return [] }
        return (UserDefaults.standard.dictionary(forKey: "panelFormats")?[host]) as? [String] ?? []
    }
    /// R95: in memory only, as apl-tv keeps `refusedAll`. The
    /// persisted mark (R91-R94, `panelRefusedAll2`) was re-stamped
    /// by every attempt it blocked, so a viewer retrying within
    /// ten minutes extended the lockout indefinitely and the name
    /// rotation never ran again — every open answered the first
    /// name's HTTP 401 (BBC 1 HEVC, 2026-12-28). The old key is
    /// simply no longer read, so R95 unblocks at once.
    static func refusedAll(host: String?) -> Bool {
        guard let host else { return false }
        return PanelHLS.refusedAllFresh(at: PanelNameMemory.shared.refusedAllAt(host))
    }
    private func rememberName(_ name: String) {
        guard let panelHost else { return }
        var map = UserDefaults.standard.dictionary(forKey: "panelVidUA") ?? [:]
        if (map[panelHost] as? String) != name {
            map[panelHost] = name
            UserDefaults.standard.set(map, forKey: "panelVidUA")
            Diagnostics.shared.record(.info, "player",
                "panel name remembered host=\(panelHost) name=\(name.split(separator: "/").first ?? "-")")
        }
        PanelNameMemory.shared.forget(panelHost)
    }
    private func markRefusedAll() {
        guard let panelHost else { return }
        PanelNameMemory.shared.markRefusedAll(panelHost)
    }
    /// R95: the name under which a segment (not the playlist) was
    /// refused lately, per host, in memory. The playlist answered
    /// under it and the segment did not, so the next open asks
    /// that name last instead of first; forgotten on a segment
    /// that answers (`rememberName`).
    private func noteSegmentRefused(_ name: String?) {
        guard let panelHost, let name else { return }
        PanelNameMemory.shared.noteSegmentRefused(host: panelHost, name: name)
        Diagnostics.shared.record(.warning, "player",
            "panel segment refused host=\(panelHost) name=\(name.split(separator: "/").first ?? "-"); asked last next open")
    }
    private func acquireFetch(priority: Bool = false) async {
        guard serial else { return }
        if !fetchBusy { fetchBusy = true; return }
        // R93: a playlist ask jumps ahead of queued segment asks.
        // Behind a 15 MB UHD segment and the prefetches queued after
        // it, the live playlist reload waited so long the start took
        // minutes (F1 UHD, 2026-12-28); the playlist is a few KB and
        // every HLS client asks it beside the segment it is playing.
        await withCheckedContinuation { if priority { fetchWaiters.insert($0, at: 0) } else { fetchWaiters.append($0) } }
    }
    private func releaseFetch() {
        guard serial else { return }
        if fetchWaiters.isEmpty { fetchBusy = false }
        else { fetchWaiters.removeFirst().resume() }
    }

    private var gateHeld = false
    func start(url: URL, playlist: Bool = true) async throws -> URL {
        // R96: while this panel stream is open, background panel
        // asks (adjacent-group prefetch) stay off the account.
        if serial, let panelHost, !gateHeld {
            gateHeld = true
            PanelPlaybackGate.begin(host: panelHost)
        }
        firstURL = url
        firstIsPlaylist = playlist
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = try NWListener(using: parameters)
        listener = server
        server.newConnectionHandler = { [weak self] connection in
            connection.start(queue: DispatchQueue.global(qos: .userInitiated))
            Task { await self?.receive(connection, buffer: Data()) }
        }
        // R90: panel playlists play through here on iPhone and Apple
        // TV too, not only the Mac, so a segment is asked under the
        // same name as its playlist (`PanelHLS`).
        return try await withCheckedThrowingContinuation { continuation in
            startup = continuation
            server.stateUpdateHandler = { [weak self] state in Task { await self?.stateChanged(state) } }
            server.start(queue: queue)
        }
    }
    private func stateChanged(_ state: NWListener.State) {
        guard let continuation = startup else { return }
        switch state {
        case .ready:
            guard let port = listener?.port, let firstURL else { return }
            base = URL(string: "http://127.0.0.1:\(port.rawValue)/\(token)/")!
            startup = nil
            continuation.resume(returning: register(firstURL, playlist: firstIsPlaylist))
        case .failed(let error): startup = nil; continuation.resume(throwing: error)
        case .cancelled: startup = nil; continuation.resume(throwing: CancellationError())
        default: break
        }
    }
    func stop() {
        if gateHeld { gateHeld = false; PanelPlaybackGate.end(host: panelHost) }
        stopped = true
        listener?.cancel(); listener = nil; routes.removeAll(); keys.removeAll()
        cache.removeAll(); cacheOrder.removeAll(); cacheBytes = 0
        fetches.values.forEach { $0.cancel() }; fetches.removeAll()
        feedRouter.cancelAll()
        upstreamSession.invalidateAndCancel()
        // Queued asks wake, see `stopped`, and leave; the session
        // is not invalidated under them (R92 crash, above).
        let waiters = fetchWaiters; fetchWaiters.removeAll(); fetchBusy = false
        waiters.forEach { $0.resume() }
    }
    private func register(_ url: URL, playlist: Bool = false) -> URL {
        if let key = keys[url] { return base!.appendingPathComponent(key) }
        let known = url.pathExtension.lowercased()
        let extensionName = playlist || known == "m3u8" ? "m3u8"
            : ["ts", "m4s", "mp4", "aac", "mp3", "key", "vtt"].contains(known) ? known : "ts"
        let key = UUID().uuidString + "." + extensionName
        routes[key] = url
        keys[url] = key
        return base!.appendingPathComponent(key)
    }
    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, complete, error in
            var bytes = buffer
            if let data { bytes.append(data) }
            let request = bytes
            Task {
                guard let self else { connection.cancel(); return }
                if bytes.range(of: Data("\r\n\r\n".utf8)) != nil {
                    let id = UUID()
                    self.fetches[id] = Task { await self.serve(connection, request: request); self.fetches[id] = nil }
                }
                else if error != nil || complete || bytes.count > 16384 { connection.cancel() }
                else { await self.receive(connection, buffer: request) }
            }
        }
    }
    private func serve(_ connection: NWConnection, request: Data) async {
        guard let text = String(data: request, encoding: .utf8), let line = text.components(separatedBy: "\r\n").first else { connection.cancel(); return }
        let fields = line.split(separator: " ")
        guard fields.count >= 2, fields[0] == "GET" || fields[0] == "HEAD" else { send(connection, code: 405, data: Data()); return }
        let path = String(fields[1]).components(separatedBy: "?")[0]
        let parts = path.split(separator: "/")
        guard parts.count == 2, parts[0] == token, let url = routes[String(parts[1])] else { send(connection, code: 404, data: Data()); return }
        let routeKey = String(parts[1])
        let rangeLine = text.components(separatedBy: "\r\n")
            .first { $0.lowercased().hasPrefix("range: bytes=") }
        // R95: a playlist ask queues again (`PanelHLS.
        // queuesUpstream`), first among the waiters. R94 let it
        // bypass the queue and ask beside the segment in flight —
        // two opens of the one connection at once, one answered
        // HTTP 401 (BBC 1 HEVC, 2026-12-28). The R94 forward
        // buffer (20 s) covers a playlist reload waiting out the
        // segment in flight; a duplicate ask is answered from the
        // cache before queueing at all.
        let isPlaylist = url.pathExtension.lowercased() == "m3u8"
        // R96: a HEAD is answered from the cache at any recent age
        // — it asks only for headers, and turning it into another
        // upstream playlist ask re-opens the account's connection
        // beside the GET that follows it.
        if rangeLine == nil, let hit = cache[routeKey],
           Date().timeIntervalSince(hit.at) < (fields[0] == "HEAD" ? 30 : isPlaylist ? 3 : 60) {
            send(connection, code: hit.code, data: hit.data, mime: hit.mime,
                 extra: hit.extra, head: fields[0] == "HEAD")
            return
        }
        let queued = PanelHLS.queuesUpstream(serial: serial, isPlaylist: isPlaylist)
        if queued { await acquireFetch(priority: isPlaylist) }
        func release() { if queued { releaseFetch() } }
        if stopped { release(); connection.cancel(); return }
        do {
            // R92 点播/直播重构: a playlist is buffered whole and
            // rewritten; a segment and a movie range are streamed
            // through as they arrive (`PanelHLS.buffersWhole`).
            // R90/R91 whole-fetched both, so AVPlayer saw no byte
            // until a whole segment/range had downloaded behind
            // the serial queue — titles that played pictured
            // nothing (2026-12-28 log). A name the panel refuses
            // gives way to the next after a pause, as in R91, now
            // with what the panel wrote logged.
            while true {
                if stopped { release(); connection.cancel(); return }
                var upstream = URLRequest(url: url, timeoutInterval: 25)
                upstream.cachePolicy = .reloadIgnoringLocalCacheData
                if !serial {
                    upstream.setValue("*/*", forHTTPHeaderField: "Accept")
                    upstream.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                }
                headers.forEach { upstream.setValue($1, forHTTPHeaderField: $0) }
                if let currentName {
                    upstream.setValue(currentName, forHTTPHeaderField: "User-Agent")
                }
                if let rangeLine, url.pathExtension.lowercased() != "m3u8" {
                    upstream.setValue(String(rangeLine.dropFirst("range: ".count)),
                                      forHTTPHeaderField: "Range")
                }
                // Chunk-fed, not byte-by-byte: AsyncBytes starved
                // a UHD segment in R90's whole-fetch, and would
                // again here. R95: on the adapter's one upstream
                // session (keep-alive, one connection), not a fresh
                // session per ask.
                let feed = feedRouter.makeFeed()
                // Ordinary HLS keeps its parallel per-ask session;
                // only a panel open shares the one connection.
                let askSession = serial ? upstreamSession
                    : URLSession(configuration: .default, delegate: feedRouter, delegateQueue: nil)
                let task = askSession.dataTask(with: upstream)
                feedRouter.attach(feed, to: task)
                task.resume()
                let http = try await feed.response()
                let stream = feed.chunks
                if PanelHLS.nameRefused(http.statusCode), let currentName,
                   PanelHLS.rotatesName(isPlaylist: isPlaylist),
                   !Self.refusedAll(host: panelHost),
                   names.contains(where: { !namesTried.contains($0) && $0 != currentName }) {
                    namesTried.insert(currentName)
                    var body = Data()
                    for await chunk in stream {
                        body.append(chunk)
                        if body.count >= 4096 { break }
                    }
                    task.cancel()
                    let says = PanelHLS.refusalSays(body).map { " says=\($0)" } ?? ""
                    Diagnostics.shared.record(.warning, "player",
                        "panel upstream refused host=\(url.host() ?? "-") finalHost=\(http.url?.host() ?? "-") stage=playlist ext=\(url.pathExtension.lowercased()) status=\(http.statusCode) name=\(PanelHLS.nameLabel(currentName)) tried=\(namesTried.count)/\(names.count)\(says)")
                    self.currentName = names.first { !namesTried.contains($0) }
                    try await Task.sleep(for: .seconds(3))
                    continue
                }
                guard (200..<300).contains(http.statusCode) else {
                    var body = Data()
                    for await chunk in stream {
                        body.append(chunk)
                        if body.count >= 4096 { break }
                    }
                    if PanelHLS.nameRefused(http.statusCode) {
                        if PanelHLS.marksRefusedAll(
                            isPlaylist: isPlaylist,
                            namesExhausted: !names.contains {
                                !namesTried.contains($0) && $0 != currentName }) {
                            markRefusedAll()
                        } else if !isPlaylist {
                            noteSegmentRefused(currentName)
                        }
                    }
                    let says = PanelHLS.refusalSays(body).map { " says=\($0)" } ?? ""
                    Diagnostics.shared.record(.warning, "player",
                        "panel upstream refused host=\(url.host() ?? "-") finalHost=\(http.url?.host() ?? "-") stage=\(isPlaylist ? "playlist" : "segment") ext=\(url.pathExtension.lowercased()) status=\(http.statusCode) name=\(PanelHLS.nameLabel(currentName)) tried=\(namesTried.count)/\(names.count) refusedAll=\(Self.refusedAll(host: panelHost))\(says)")
                    stats.failed(url.host(), status: http.statusCode, message: nil)
                    release()
                    send(connection, code: (400..<600).contains(http.statusCode) ? http.statusCode : 502, data: Data()); return
                }
                if PanelHLS.remembersName(isPlaylist: isPlaylist) {
                    namesTried.removeAll()
                    if let currentName { rememberName(currentName) }
                }
                var mime = http.mimeType ?? "application/octet-stream"
                if PanelHLS.buffersWhole(url: url) || fields[0] == "HEAD" {
                    var raw = Data()
                    for await chunk in stream { raw.append(chunk) }
                    stats.received(raw.count, from: url.host())
                    release()
                    var data = raw
                    if let playlist = String(data: raw, encoding: .utf8),
                       playlist.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") {
                        mime = "application/vnd.apple.mpegurl"
                        var text = playlist
                        if AdSkip.enabled, let cleaned = AdSkip.clean(playlist, origin: http.url ?? url) {
                            Diagnostics.shared.record(.info, "player", "ads removed runs=\(cleaned.runs) seconds=\(Int(cleaned.seconds)) host=\(cleaned.host)")
                            text = cleaned.text
                        }
                        data = Data(rewrite(text, origin: http.url ?? url).utf8)
                    } else if !["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()) {
                        data = MediaPayload.transportStream(raw)
                        if data.count != raw.count { mime = "video/mp2t" }
                    }
                    var extra = ""; var code = 200
                    if http.statusCode == 206,
                       let contentRange = http.value(forHTTPHeaderField: "Content-Range") {
                        extra = "Content-Range: \(contentRange)\r\n"; code = 206
                    } else if let rangeLine,
                       let spec = rangeLine.components(separatedBy: "=").last,
                       let low = Int(spec.components(separatedBy: "-")[0]), low >= 0, low < data.count {
                        let high = min(Int(spec.components(separatedBy: "-").last ?? "") ?? (data.count - 1), data.count - 1)
                        if high >= low { extra = "Content-Range: bytes \(low)-\(high)/\(data.count)\r\n"; data = Data(data[low...high]); code = 206 }
                    }
                    if rangeLine == nil, code == 200 { storeCache(routeKey, data, mime, extra, code) }
                    send(connection, code: code, data: data, mime: mime, extra: extra, head: fields[0] == "HEAD")
                    return
                }
                // Streamed: a segment or a movie range, forwarded
                // as it arrives. The first bytes are held only to
                // tell a playlist spelled without .m3u8 (buffered
                // and rewritten above) and to strip a PNG prefix
                // some hosts put on TS (`MediaPayload`).
                var skip = 0; var limit = Int.max
                var extra = ""; var code = 200
                if http.statusCode == 206,
                   let contentRange = http.value(forHTTPHeaderField: "Content-Range") {
                    extra = "Content-Range: \(contentRange)\r\n"; code = 206
                } else if let rangeLine,
                   let spec = rangeLine.components(separatedBy: "=").last,
                   let low = Int(spec.components(separatedBy: "-")[0]), low > 0 {
                    skip = low
                    if let high = Int(spec.components(separatedBy: "-").last ?? ""), high >= low {
                        limit = high - low + 1
                    }
                    code = 206
                    let last = limit == Int.max ? low + 2_147_483_646 : low + limit - 1
                    extra = "Content-Range: bytes \(low)-\(last)/*\r\n"
                }
                var head = Data(); var iterator = stream.makeAsyncIterator()
                while head.count < 8192, let chunk = await iterator.next() {
                    head.append(chunk)
                }
                if String(decoding: head.prefix(16), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") {
                    var raw = head
                    while let chunk = await iterator.next() { raw.append(chunk) }
                    stats.received(raw.count, from: url.host())
                    release()
                    let text = String(decoding: raw, as: UTF8.self)
                    let data = Data(rewrite(text, origin: http.url ?? url).utf8)
                    if rangeLine == nil { storeCache(routeKey, data, "application/vnd.apple.mpegurl", "", 200) }
                    send(connection, code: 200, data: data, mime: "application/vnd.apple.mpegurl")
                    return
                }
                if !["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()) {
                    let stripped = MediaPayload.transportStream(head)
                    if stripped.count != head.count { mime = "video/mp2t" }
                    head = stripped
                }
                sendChunkedHead(connection, code: code, mime: mime, extra: extra)
                var tee = Data(); var sent = 0
                var pending: Data? = head
                while sent < limit {
                    var chunk: Data
                    if let first = pending { chunk = first; pending = nil }
                    else if let next = await iterator.next() { chunk = next }
                    else { break }
                    if skip > 0 {
                        if chunk.count <= skip { skip -= chunk.count; continue }
                        chunk = Data(chunk.dropFirst(skip)); skip = 0
                    }
                    if chunk.count > limit - sent {
                        chunk = Data(chunk.prefix(max(limit - sent, 0)))
                    }
                    if chunk.isEmpty { continue }
                    sent += chunk.count
                    stats.received(chunk.count, from: url.host())
                    if rangeLine == nil, tee.count + chunk.count <= 16_000_000 { tee.append(chunk) }
                    sendChunk(connection, chunk)
                }
                task.cancel()
                release()
                if rangeLine == nil, code == 200, !tee.isEmpty, tee.count == sent {
                    storeCache(routeKey, tee, mime, extra, code)
                }
                sendChunk(connection, Data(), last: true)
                return
            }
        } catch {
            release()
            if !(error is CancellationError) {
                stats.failed(url.host(), status: nil, message: error.localizedDescription)
            }
            if !stopped { send(connection, code: 502, data: Data()) }
            else { connection.cancel() }
        }
    }
    private func storeCache(_ routeKey: String, _ data: Data, _ mime: String,
                            _ extra: String, _ code: Int) {
        if let old = cache[routeKey] { cacheBytes -= old.data.count }
        cache[routeKey] = Cached(data: data, mime: mime, extra: extra, code: code, at: Date())
        cacheOrder.removeAll { $0 == routeKey }; cacheOrder.append(routeKey)
        cacheBytes += data.count
        while cacheBytes > 96_000_000, let first = cacheOrder.first {
            cacheOrder.removeFirst()
            if let old = cache.removeValue(forKey: first) { cacheBytes -= old.data.count }
        }
    }
    private func sendChunkedHead(_ connection: NWConnection, code: Int, mime: String, extra: String) {
        let header = "HTTP/1.1 \(code) \(code == 200 ? "OK" : "Response")\r\nContent-Type: \(mime)\r\n\(extra)Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in })
    }
    private func sendChunk(_ connection: NWConnection, _ chunk: Data, last: Bool = false) {
        var frame = Data(String(chunk.count, radix: 16).utf8)
        frame.append(Data("\r\n".utf8)); frame.append(chunk); frame.append(Data("\r\n".utf8))
        connection.send(content: frame, completion: .contentProcessed { _ in
            if last { connection.cancel() }
        })
    }
    private func rewrite(_ text: String, origin: URL) -> String {
        PanelHLS.rewrite(text, origin: origin) { register($0).absoluteString }
    }
    private func send(_ connection: NWConnection, code: Int, data: Data, mime: String = "text/plain", extra: String = "", head: Bool = false) {
        let header = "HTTP/1.1 \(code) \(code == 200 ? "OK" : "Response")\r\nContent-Type: \(mime)\r\nContent-Length: \(data.count)\r\n\(extra)Connection: close\r\n\r\n"
        var response = Data(header.utf8)
        if !head { response.append(data) }
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }
}


/// R95: the panel name memory that must not outlive the run —
/// when every name was refused, and which name's segment was
/// refused — kept in memory only (apl-tv `refusedAll`), never
/// persisted and never re-stamped by a blocked attempt.
final class PanelNameMemory: @unchecked Sendable {
    static let shared = PanelNameMemory()
    private let lock = NSLock()
    private var refusedAll: [String: Date] = [:]
    private var segmentRefused: [String: (name: String, at: Date)] = [:]
    func refusedAllAt(_ host: String) -> Date? {
        lock.lock(); defer { lock.unlock() }; return refusedAll[host]
    }
    func markRefusedAll(_ host: String) {
        lock.lock(); refusedAll[host] = Date(); lock.unlock()
    }
    func noteSegmentRefused(host: String, name: String) {
        lock.lock(); segmentRefused[host] = (name, Date()); lock.unlock()
    }
    func segmentRefusedName(_ host: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let bad = segmentRefused[host],
              Date().timeIntervalSince(bad.at) < 600 else { return nil }
        return bad.name
    }
    func forget(_ host: String) {
        lock.lock(); refusedAll[host] = nil; segmentRefused[host] = nil; lock.unlock()
    }
}

/// R92: one upstream ask, chunk-fed. `URLSession.bytes` yields a
/// byte at a time, which starved UHD segments; the delegate hands
/// over the chunks as they arrive, and the adapter forwards them
/// the same way. R95: the feeds share the adapter's one upstream
/// session through this router, keyed by task, so the panel sees
/// one kept-alive connection for the whole open instead of a new
/// connection per ask.
final class ChunkFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var answered = false
    let chunks: AsyncStream<Data>
    private let chunkContinuation: AsyncStream<Data>.Continuation
    init() {
        var continuation: AsyncStream<Data>.Continuation!
        chunks = AsyncStream { continuation = $0 }
        chunkContinuation = continuation
    }
    private var pendingResult: Result<HTTPURLResponse, Error>?
    func response() async throws -> HTTPURLResponse {
        if let pendingResult { return try pendingResult.get() }
        return try await withCheckedThrowingContinuation { responseContinuation = $0 }
    }
    func answer(_ result: Result<HTTPURLResponse, Error>) {
        lock.lock()
        answered = true
        let continuation = responseContinuation
        responseContinuation = nil
        if continuation == nil { pendingResult = result }
        lock.unlock()
        continuation?.resume(with: result)
    }
    func yield(_ data: Data) { chunkContinuation.yield(data) }
    func finish(error: Error?) {
        lock.lock(); let wasAnswered = answered; lock.unlock()
        if !wasAnswered { answer(.failure(error ?? URLError(.unknown))) }
        chunkContinuation.finish()
    }
}

final class ChunkFeedRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var feeds: [Int: ChunkFeed] = [:]
    private var tasks: [Int: URLSessionDataTask] = [:]
    func makeFeed() -> ChunkFeed { ChunkFeed() }
    func attach(_ feed: ChunkFeed, to task: URLSessionDataTask) {
        lock.lock(); feeds[task.taskIdentifier] = feed
        tasks[task.taskIdentifier] = task; lock.unlock()
    }
    func cancelAll() {
        lock.lock(); let all = Array(tasks.values); lock.unlock()
        all.forEach { $0.cancel() }
    }
    private func feed(for task: URLSessionTask) -> ChunkFeed? {
        lock.lock(); defer { lock.unlock() }
        return feeds[task.taskIdentifier]
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse { feed(for: dataTask)?.answer(.success(http)) }
        else { feed(for: dataTask)?.answer(.failure(URLError(.badServerResponse))) }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        feed(for: dataTask)?.yield(data)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let feed = feeds.removeValue(forKey: task.taskIdentifier)
        tasks.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        feed?.finish(error: error)
    }
}
