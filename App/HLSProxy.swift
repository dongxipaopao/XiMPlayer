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
    init(headers: [String: String], serial: Bool = false) {
        self.headers = headers; self.serial = serial
    }
    private func acquireFetch() async {
        guard serial else { return }
        if !fetchBusy { fetchBusy = true; return }
        await withCheckedContinuation { fetchWaiters.append($0) }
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
        listener?.cancel(); listener = nil; routes.removeAll(); keys.removeAll()
        fetches.values.forEach { $0.cancel() }; fetches.removeAll()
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
        await acquireFetch()
        do {
            var upstream = URLRequest(url: url, timeoutInterval: 25)
            // Every upstream ask carries the channel's headers — the
            // playlist's name on its segments too (R90, `PanelHLS`).
            headers.forEach { upstream.setValue($1, forHTTPHeaderField: $0) }
            // A panel movie file's range ask is forwarded as a range
            // ask under the same name (R90), not fetched whole.
            let rangeLine = text.components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix("range: bytes=") }
            if let rangeLine, url.pathExtension.lowercased() != "m3u8" {
                upstream.setValue(String(rangeLine.dropFirst("range: ".count)),
                                  forHTTPHeaderField: "Range")
            }
            // Whole-fetch, not byte by byte: a UHD segment read one
            // byte at a time through AsyncBytes starved the start it
            // was meant to feed. Cancellation (stop, reconnect) lets
            // the panel connection go at once.
            let (raw, reply) = try await URLSession.shared.data(for: upstream)
            guard let response = reply as? HTTPURLResponse else { releaseFetch(); send(connection, code: 502, data: Data()); return }
            guard (200..<300).contains(response.statusCode) else {
                // Pass the real status on, so AVPlayer and the loading card can tell an expired link from a dead server.
                stats.failed(url.host(), status: response.statusCode, message: nil)
                releaseFetch()
                send(connection, code: (400..<600).contains(response.statusCode) ? response.statusCode : 502, data: Data()); return
            }
            stats.received(raw.count, from: url.host())
            releaseFetch()
            var data = raw
            var mime = response.mimeType ?? "application/octet-stream"
            if let playlist = String(data: raw, encoding: .utf8), playlist.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") {
                mime = "application/vnd.apple.mpegurl"
                var text = playlist
                if AdSkip.enabled, let cleaned = AdSkip.clean(playlist, origin: response.url ?? url) {
                    Diagnostics.shared.record(.info, "player", "ads removed runs=\(cleaned.runs) seconds=\(Int(cleaned.seconds)) host=\(cleaned.host)")
                    text = cleaned.text
                }
                data = Data(rewrite(text, origin: response.url ?? url).utf8)
            } else if !["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()) {
                data = MediaPayload.transportStream(raw); if data.count != raw.count { mime = "video/mp2t" }
            }
            var extra = ""
            var code = 200
            if response.statusCode == 206,
               let contentRange = response.value(forHTTPHeaderField: "Content-Range") {
                extra = "Content-Range: \(contentRange)\r\n"; code = 206
            } else if let rangeLine,
               let spec = rangeLine.components(separatedBy: "=").last,
               let low = Int(spec.components(separatedBy: "-")[0]), low >= 0, low < data.count {
                let high = min(Int(spec.components(separatedBy: "-").last ?? "") ?? (data.count - 1), data.count - 1)
                if high >= low { extra = "Content-Range: bytes \(low)-\(high)/\(data.count)\r\n"; data = Data(data[low...high]); code = 206 }
            }
            send(connection, code: code, data: data, mime: mime, extra: extra, head: fields[0] == "HEAD")
        } catch {
            releaseFetch()
            stats.failed(url.host(), status: nil, message: error.localizedDescription)
            send(connection, code: 502, data: Data())
        }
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

