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
        config.httpCookieStorage = .shared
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
        config.httpCookieStorage = .shared
        return config
    }
    private var cacheOrder: [String] = []
    private var cacheBytes = 0
    init(headers: [String: String], serial: Bool = false,
         names: [String] = [], panelHost: String? = nil) {
        self.headers = headers; self.serial = serial
        self.names = names; self.panelHost = panelHost
        self.currentName = names.first
    }
    /// The name remembered for a panel host, and whether every name
    /// was refused there lately (`PanelHLS.refusedAllFresh`).
    static func rememberedName(host: String?) -> String? {
        guard let host else { return nil }
        return (UserDefaults.standard.dictionary(forKey: "panelVidUA")?[host]) as? String
    }
    static func refusedAll(host: String?) -> Bool {
        // R92: a fresh key — R91's verdict was reached without
        // asking the list's own name or Kodi/Chrome, and must not
        // block those asks for ten minutes after the update.
        guard let host,
              let at = (UserDefaults.standard.dictionary(forKey: "panelRefusedAll2")?[host]) as? Double
        else { return false }
        return PanelHLS.refusedAllFresh(at: Date(timeIntervalSince1970: at))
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
        var refused = UserDefaults.standard.dictionary(forKey: "panelRefusedAll2") ?? [:]
        if refused[panelHost] != nil {
            refused[panelHost] = nil
            UserDefaults.standard.set(refused, forKey: "panelRefusedAll2")
        }
    }
    private func markRefusedAll() {
        guard let panelHost else { return }
        var map = UserDefaults.standard.dictionary(forKey: "panelRefusedAll2") ?? [:]
        map[panelHost] = Date().timeIntervalSince1970
        UserDefaults.standard.set(map, forKey: "panelRefusedAll2")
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

    func start(url: URL, playlist: Bool = true) async throws -> URL {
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
        stopped = true
        listener?.cancel(); listener = nil; routes.removeAll(); keys.removeAll()
        cache.removeAll(); cacheOrder.removeAll(); cacheBytes = 0
        fetches.values.forEach { $0.cancel() }; fetches.removeAll()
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
        // R94: a playlist ask no longer queues behind a segment at
        // all. R93 let it jump the queue, but the segment in flight
        // still held the one slot for its whole download — a panel
        // pacing a live segment at realtime held the playlist reload
        // for the segment's duration, the buffer never built, and
        // the picture starved (BBC 1 HD black, 2026-12-28). Every
        // HLS client reloads the playlist beside the segment it is
        // playing, under the same name; segments still ask one at a
        // time among themselves.
        let isPlaylist = url.pathExtension.lowercased() == "m3u8"
        let queued = serial && !isPlaylist
        if queued { await acquireFetch() }
        func release() { if queued { releaseFetch() } }
        if stopped { release(); connection.cancel(); return }
        // A duplicate ask is answered from the cache, not opened on
        // the panel again (R91): AVPlayer HEADs then GETs, and
        // re-asks segments; each was another open of the one
        // connection, refused behind the first.
        if rangeLine == nil, let hit = cache[routeKey],
           Date().timeIntervalSince(hit.at) < (url.pathExtension.lowercased() == "m3u8" ? 3 : 60) {
            release()
            send(connection, code: hit.code, data: hit.data, mime: hit.mime,
                 extra: hit.extra, head: fields[0] == "HEAD")
            return
        }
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
                upstream.setValue("*/*", forHTTPHeaderField: "Accept")
                upstream.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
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
                // again here. A fresh delegate session per ask also
                // cannot be the invalidated one R91 crashed on.
                let feed = ChunkFeed()
                let askSession = URLSession(configuration: Self.upstreamConfig,
                                            delegate: feed, delegateQueue: nil)
                let task = askSession.dataTask(with: upstream)
                feed.task = task
                task.resume()
                let http = try await feed.response()
                let stream = feed.chunks
                if PanelHLS.nameRefused(http.statusCode), let currentName,
                   !Self.refusedAll(host: panelHost),
                   names.contains(where: { !namesTried.contains($0) && $0 != currentName }) {
                    namesTried.insert(currentName)
                    var body = Data()
                    for await chunk in stream {
                        body.append(chunk)
                        if body.count >= 4096 { break }
                    }
                    task.cancel(); askSession.invalidateAndCancel()
                    let says = PanelHLS.refusalSays(body).map { " says=\($0)" } ?? ""
                    Diagnostics.shared.record(.warning, "player",
                        "panel upstream refused host=\(url.host() ?? "-") ext=\(url.pathExtension.lowercased()) status=\(http.statusCode) name=\(currentName.split(separator: "/").first ?? "-")\(says)")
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
                    askSession.finishTasksAndInvalidate()
                    if PanelHLS.nameRefused(http.statusCode) { markRefusedAll() }
                    let says = PanelHLS.refusalSays(body).map { " says=\($0)" } ?? ""
                    Diagnostics.shared.record(.warning, "player",
                        "panel upstream refused host=\(url.host() ?? "-") ext=\(url.pathExtension.lowercased()) status=\(http.statusCode) name=\(currentName?.split(separator: "/").first ?? "-")\(says)")
                    stats.failed(url.host(), status: http.statusCode, message: nil)
                    release()
                    send(connection, code: (400..<600).contains(http.statusCode) ? http.statusCode : 502, data: Data()); return
                }
                namesTried.removeAll()
                if let currentName { rememberName(currentName) }
                var mime = http.mimeType ?? "application/octet-stream"
                if PanelHLS.buffersWhole(url: url) || fields[0] == "HEAD" {
                    var raw = Data()
                    for await chunk in stream { raw.append(chunk) }
                    askSession.finishTasksAndInvalidate()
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
                    askSession.finishTasksAndInvalidate()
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
                task.cancel(); askSession.invalidateAndCancel()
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


/// R92: one upstream ask, chunk-fed. `URLSession.bytes` yields a
/// byte at a time, which starved UHD segments; the delegate hands
/// over the chunks as they arrive, and the adapter forwards them
/// the same way. A fresh session per ask cannot be an invalidated
/// one (the R91 SIGABRT).
final class ChunkFeed: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    var task: URLSessionDataTask?
    private(set) var failure: Error?
    private var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var answered = false
    let chunks: AsyncStream<Data>
    private let chunkContinuation: AsyncStream<Data>.Continuation
    override init() {
        var continuation: AsyncStream<Data>.Continuation!
        chunks = AsyncStream { continuation = $0 }
        chunkContinuation = continuation
        super.init()
    }
    private var pendingResult: Result<HTTPURLResponse, Error>?
    func response() async throws -> HTTPURLResponse {
        if let pendingResult { return try pendingResult.get() }
        return try await withCheckedThrowingContinuation { responseContinuation = $0 }
    }
    private func answer(_ result: Result<HTTPURLResponse, Error>) {
        answered = true
        if let responseContinuation {
            self.responseContinuation = nil
            responseContinuation.resume(with: result)
        } else { pendingResult = result }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse { answer(.success(http)) }
        else { answer(.failure(URLError(.badServerResponse))) }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        chunkContinuation.yield(data)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        failure = error
        if !answered { answer(.failure(error ?? URLError(.unknown))) }
        chunkContinuation.finish()
    }
}
