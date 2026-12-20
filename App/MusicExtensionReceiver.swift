#if os(tvOS)
import SwiftUI
import Network
import Observation
import Darwin
import TVCore

/// Apple TV has no Files picker. While the "Add from Phone" screen is open, the TV serves one small page on the
/// local network (address with a random token); a phone or computer browser on the same network picks the script
/// file and sends it. The script is held, never run, until the person presses Add on the TV.
@MainActor @Observable final class MusicExtensionReceiver {
    static let sizeLimit = 12_000_000
    private(set) var address: String?
    private(set) var pendingName: String?
    private(set) var note: String?
    private var pendingScript: String?
    private var server: Server?
    var changed: () -> Void = {}

    func start() {
        guard server == nil else { return }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let made = Server(token: token) { [weak self] script in
            await MainActor.run { self?.received(script) ?? false }
        }
        server = made
        Task {
            do {
                let port = try await made.start()
                guard server === made else { return }
                let host = Self.localAddress() ?? "127.0.0.1"
                address = "http://\(host):\(port)/\(token)"
            } catch { note = error.localizedDescription }
        }
    }

    /// Closes the listener and drops anything not yet accepted.
    func stop() {
        server?.stop(); server = nil
        address = nil; pendingName = nil; pendingScript = nil
    }

    private func received(_ script: String) -> Bool {
        guard pendingScript == nil else { return false }
        pendingScript = script
        pendingName = MusicExtension.header(script)["name"] ?? L10n.text("Music Extension")
        note = nil
        return true
    }

    func reject() { pendingScript = nil; pendingName = nil; note = nil }

    func accept(_ model: MusicExtensionsModel) {
        guard let script = pendingScript else { return }
        pendingScript = nil; pendingName = nil
        model.add(script: script)
    }

    nonisolated static func localAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var found: String?
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let sa = entry.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                let text = String(cString: buffer)
                if String(cString: entry.pointee.ifa_name).hasPrefix("en") { return text }
                found = found ?? text
            }
        }
        return found
    }

    final class Flag: @unchecked Sendable { var done = false }

    /// The listener: GET /token gives the page, POST /token takes the script text. Everything else is 404.
    final class Server: @unchecked Sendable {
        private let token: String
        private let html: String
        private let deliver: @Sendable (String) async -> Bool
        /// A file GET /token/dl serves (backup export, #T592); nil on the receive-only listeners.
        private let download: (name: String, data: Data)?
        private let queue = DispatchQueue(label: "ximplayer.extension.receiver")
        private var listener: NWListener?
        private let lock = NSLock()
        private var open = 0
        private var finished = Set<ObjectIdentifier>()
        private func release(_ connection: NWConnection) {
            lock.lock(); if finished.insert(ObjectIdentifier(connection)).inserted { open -= 1 }; lock.unlock()
        }
        /// Runs after the download's bytes are processed (#T602: the export listener closes the moment it served).
        var onDownloaded: (@Sendable () -> Void)?
        init(token: String, page: String = Server.page, download: (name: String, data: Data)? = nil,
             deliver: @escaping @Sendable (String) async -> Bool) {
            self.token = token; self.html = page; self.download = download; self.deliver = deliver
        }

        func start() async throws -> UInt16 {
            let server = try NWListener(using: .tcp)
            listener = server
            server.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            return try await withCheckedThrowingContinuation { continuation in
                let once = NSLock(); let state = Flag()
                server.stateUpdateHandler = { newState in
                    once.lock(); defer { once.unlock() }
                    guard !state.done else { return }
                    switch newState {
                    case .ready: state.done = true; continuation.resume(returning: server.port?.rawValue ?? 0)
                    case .failed(let error): state.done = true; continuation.resume(throwing: error)
                    default: break
                    }
                }
                server.start(queue: queue)
            }
        }

        func stop() { listener?.cancel(); listener = nil }

        private func accept(_ connection: NWConnection) {
            lock.lock(); let busy = open >= 8; if !busy { open += 1 }; lock.unlock()
            guard !busy else { connection.cancel(); return }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 120) { connection.cancel() }
            read(connection, Data())
        }

        private func finish(_ connection: NWConnection, _ status: String, _ type: String, _ body: Data, extraHeaders: String = "", afterSend: (@Sendable () -> Void)? = nil) {
            var head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\(extraHeaders)\r\n"
            head += ""
            var out = Data(head.utf8); out.append(body)
            connection.send(content: out, completion: .contentProcessed { [weak self] _ in
                connection.cancel()
                self?.release(connection)
                afterSend?()
            })
        }

        private func read(_ connection: NWConnection, _ buffer: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
                guard let self else { return }
                var buffer = buffer
                if let data { buffer.append(data) }
                if buffer.count > MusicExtensionReceiver.sizeLimit + 8192 { self.finish(connection, "413 Payload Too Large", "text/plain", Data("too large".utf8)); return }
                if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    let head = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
                    let lines = head.components(separatedBy: "\r\n")
                    let parts = lines[0].split(separator: " ").map(String.init)
                    let length = lines.dropFirst().compactMap { line -> Int? in
                        let kv = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                        return kv.count == 2 && kv[0].lowercased() == "content-length" ? Int(kv[1]) : nil
                    }.first ?? 0
                    guard parts.count >= 2 else { self.finish(connection, "404 Not Found", "text/plain", Data("not found".utf8)); return }
                    if parts[0] == "GET", parts[1] == "/\(self.token)/dl", let download = self.download {
                        self.finish(connection, "200 OK", "application/json", download.data,
                                    extraHeaders: "Content-Disposition: attachment; filename=\"\(download.name)\"\r\n") { self.onDownloaded?() }
                        return
                    }
                    guard parts[1] == "/\(self.token)" else { self.finish(connection, "404 Not Found", "text/plain", Data("not found".utf8)); return }
                    if parts[0] == "GET" { self.finish(connection, "200 OK", "text/html; charset=utf-8", Data(self.html.utf8)); return }
                    guard parts[0] == "POST" else { self.finish(connection, "405 Method Not Allowed", "text/plain", Data("no".utf8)); return }
                    guard length > 0, length <= MusicExtensionReceiver.sizeLimit else { self.finish(connection, "413 Payload Too Large", "text/plain", Data("size".utf8)); return }
                    let body = buffer[range.upperBound...]
                    if body.count >= length {
                        let text = String(data: body.prefix(length), encoding: .utf8)
                        guard let text else { self.finish(connection, "400 Bad Request", "text/plain", Data("not text".utf8)); return }
                        Task {
                            let taken = await self.deliver(text)
                            self.finish(connection, taken ? "200 OK" : "409 Conflict", "text/plain; charset=utf-8", Data((taken ? "OK" : "BUSY").utf8))
                        }
                        return
                    }
                }
                if complete || error != nil { connection.cancel(); self.release(connection); return }
                self.read(connection, buffer)
            }
        }

        static let page = musicPage
        static let musicPage = """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>XiMPlayer</title></head><body style="font-family:-apple-system,sans-serif;max-width:560px;margin:32px auto;padding:0 16px">
        <h2>Add a music extension</h2>
        <p>Pick the script (.js) file. It is sent to your Apple TV, which asks you to confirm.</p>
        <input id="f" type="file" accept=".js,text/javascript,text/plain"><p><button id="b" style="font-size:18px;padding:10px 20px">Send to Apple TV</button></p>
        <p id="m"></p>
        <script>
        document.getElementById('b').onclick=async function(){
          var m=document.getElementById('m'),f=document.getElementById('f').files[0];
          if(!f){m.textContent='Pick a file first.';return}
          try{var t=await f.text();var r=await fetch(location.pathname,{method:'POST',headers:{'Content-Type':'text/plain'},body:t});
          var s=await r.text();m.textContent=r.ok?'Sent. Confirm on your Apple TV.':(r.status==409?'The TV is already waiting for an answer.':'Failed: '+s)}
          catch(e){m.textContent='Failed: '+e}
        }
        </script></body></html>
        """
    }
}

struct MusicExtensionReceiveScreen: View {
    let model: MusicExtensionsModel
    @State private var receiver = MusicExtensionReceiver()
    @Environment(\.dismiss) private var dismiss
    private enum Field { case accept, discard, close }
    @FocusState private var focus: Field?
    var body: some View {
        VStack(spacing: 28) {
            Text(L10n.text("Add from Phone")).font(.title2.bold())
            Text(L10n.text("On a phone or computer on the same Wi-Fi, open this address and pick the extension file:")).multilineTextAlignment(.center)
            Text(receiver.address ?? L10n.text("Starting…")).font(.system(size: 34, weight: .semibold, design: .monospaced))
                .accessibilityIdentifier("ext.receiver.address")
            if let name = receiver.pendingName {
                Text(L10n.text("Received “%@”. Add it?", name)).font(.headline).accessibilityIdentifier("ext.receiver.pending")
                HStack(spacing: 24) {
                    Button(L10n.text("Add")) { receiver.accept(model); dismiss() }.accessibilityIdentifier("ext.receiver.accept").focused($focus, equals: .accept)
                    Button(L10n.text("Discard")) { receiver.reject() }.accessibilityIdentifier("ext.receiver.reject").focused($focus, equals: .discard)
                }
            }
            if let note = receiver.note { Text(note).foregroundStyle(.secondary) }
            Button(L10n.text("Close")) { dismiss() }.accessibilityIdentifier("ext.receiver.close").focused($focus, equals: .close)
        }
        .padding(60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.03, green: 0.03, blue: 0.10).ignoresSafeArea())
        .onChange(of: receiver.pendingName) { _, name in focus = name == nil ? .close : .accept }
        .onAppear { focus = .close; receiver.start() }
        .onDisappear { receiver.stop() }
    }
}

/// The same listener for a subscription or live-list address: a phone on the same network opens the address on the
/// TV's code, types or pastes the link (and a name if it wants), and the TV asks before adding it.
@MainActor @Observable final class SubscriptionReceiver {
    private(set) var address: String?
    private(set) var pendingLink: String?
    private(set) var pendingName = ""
    /// Files uploaded from the phone (py/js spiders, JSON, M3U, TXT), waiting for the TV's confirm.
    private(set) var pendingFiles: [(name: String, text: String)] = []
    private(set) var note: String?
    private var server: MusicExtensionReceiver.Server?

    func start() {
        guard server == nil else { return }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let made = MusicExtensionReceiver.Server(token: token, page: Self.page) { [weak self] text in
            await MainActor.run { self?.received(text) ?? false }
        }
        server = made
        Task {
            do {
                let port = try await made.start()
                guard server === made else { return }
                address = "http://\(MusicExtensionReceiver.localAddress() ?? "127.0.0.1"):\(port)/\(token)"
            } catch { note = error.localizedDescription }
        }
    }

    func stop() { server?.stop(); server = nil; address = nil; pendingLink = nil; pendingFiles = [] }

    /// The first line is the link, an optional second line its name. Only a web address is taken.
    private func received(_ text: String) -> Bool {
        // A file upload arrives as one JSON envelope per file; several can queue up.
        if let data = text.data(using: .utf8),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let name = object["fileName"] as? String, let body = object["text"] as? String {
            let clean = (name as NSString).lastPathComponent
            guard !clean.isEmpty, !clean.hasPrefix("."), body.count <= 10_000_000, pendingFiles.count < 50 else { return false }
            pendingFiles.append((clean, body)); note = nil; return true
        }
        guard pendingLink == nil else { return false }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let link = lines.first, !link.isEmpty, link.count < 2000, (try? WebAddress.resolve(typed: link)) != nil else { return false }
        pendingLink = link
        pendingName = lines.count > 1 ? String(lines[1].prefix(80)) : ""
        note = nil
        return true
    }

    func reject() { pendingLink = nil; pendingName = ""; pendingFiles = [] }

    static let page = """
    <!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>XiMPlayer 添加订阅</title></head><body style="font-family:-apple-system,sans-serif;max-width:560px;margin:32px auto;padding:0 16px">
    <h2>添加订阅</h2>
    <p>粘贴订阅地址（TVBox JSON）或直播列表（M3U / TXT），发送到 Apple TV 后在电视上确认添加。</p>
    <p><input id="u" type="url" placeholder="https://" style="width:100%;font-size:18px;padding:10px;box-sizing:border-box"></p>
    <p><input id="n" type="text" placeholder="名称（可选）" style="width:100%;font-size:18px;padding:10px;box-sizing:border-box"></p>
    <p><button id="b" style="font-size:18px;padding:10px 20px">发送到 Apple TV</button></p>
    <hr>
    <h3>上传文件</h3>
    <p>选择文件上传：Python 源（.py）、JavaScript 源（.js）、订阅 JSON、直播 M3U / TXT，可多选。发送后在电视上确认添加。</p>
    <p><input id="f" type="file" multiple accept=".py,.js,.json,.m3u,.txt"></p>
    <p><button id="fb" style="font-size:18px;padding:10px 20px">上传文件到 Apple TV</button></p>
    <p id="m"></p>
    <script>
    document.getElementById('b').onclick=async function(){
      var m=document.getElementById('m'),u=document.getElementById('u').value.trim(),n=document.getElementById('n').value.trim();
      if(!u){m.textContent='请先粘贴地址。';return}
      m.textContent='正在发送…';
      try{var r=await fetch(location.pathname,{method:'POST',headers:{'Content-Type':'text/plain'},body:u+'\\n'+n});
      m.textContent=r.ok?'已发送，请在 Apple TV 上确认。':(r.status==409?'电视正在等待确认，或这不是网址。':'发送失败')}
      catch(e){m.textContent='发送失败：'+e}
    }
    function readFile(f){return new Promise(function(res,rej){
      if(f.text){f.text().then(res,rej);return}
      var rd=new FileReader();rd.onload=function(){res(rd.result)};rd.onerror=function(){rej(rd.error||'读取失败')};rd.readAsText(f);
    })}
    document.getElementById('fb').onclick=async function(){
      var m=document.getElementById('m'),btn=document.getElementById('fb'),files=document.getElementById('f').files;
      if(!files.length){m.textContent='请先选择文件。';return}
      btn.disabled=true;var ok=0,failed=[];
      m.textContent='正在上传 0 / '+files.length+' …';
      for(var i=0;i<files.length;i++){
        m.textContent='正在上传 '+(i+1)+' / '+files.length+'：'+files[i].name+' …';
        var done=false,lastErr='';
        for(var attempt=0;attempt<2&&!done;attempt++){
          try{
            var t=await readFile(files[i]);
            var ctl=('AbortController' in window)?new AbortController():null;
            var timer=ctl?setTimeout(function(){ctl.abort()},60000):null;
            var r=await fetch(location.pathname,{method:'POST',headers:{'Content-Type':'text/plain'},
              body:JSON.stringify({fileName:files[i].name,text:t}),signal:ctl?ctl.signal:undefined});
            if(timer)clearTimeout(timer);
            if(r.ok){done=true;ok++}else{lastErr='电视返回 '+r.status+(r.status==413?'（文件太大）':r.status==409?'（电视拒绝：文件无效或队列已满）':'')}
          }catch(e){lastErr=''+e}
        }
        if(!done)failed.push(files[i].name+'（'+lastErr+'）');
        m.textContent='已上传 '+ok+' / '+files.length+' 个文件'+(failed.length?'，失败：'+failed.join('、'):'')+'。';
      }
      btn.disabled=false;
      m.textContent=ok?('上传完成：成功 '+ok+' / '+files.length+' 个文件，请在 Apple TV 上点“添加”确认。'+(failed.length?' 失败：'+failed.join('、'):'')):('全部上传失败：'+failed.join('、')+'。请确认手机与电视在同一 Wi-Fi，电视添加页保持打开，再重试。');
    }
    </script></body></html>
    """
}

struct SubscriptionReceiveScreen: View {
    @Environment(Store.self) private var store
    @State private var receiver = SubscriptionReceiver()
    @State private var importNote: String?
    @State private var importingFiles = false
    @Environment(\.dismiss) private var dismiss
    private enum Field { case accept, discard, close }
    @FocusState private var focus: Field?
    var body: some View {
        VStack(spacing: 24) {
            Text(L10n.text("Add from Phone")).font(.title2.bold())
            Text(L10n.text("Scan the code with a phone or computer on the same Wi-Fi, then paste an address or upload files (several .py/.js at once).")).multilineTextAlignment(.center)
            if let address = receiver.address {
                if let image = QRCode.image(address, scale: 8) {
                    Image(image, scale: 1, label: Text(L10n.text("Address code"))).interpolation(.none).resizable().scaledToFit()
                        .frame(width: 320, height: 320).background(.white)
                }
                Text(address).font(.system(size: 28, weight: .semibold, design: .monospaced)).accessibilityIdentifier("sub.receiver.address")
            } else {
                Text(L10n.text("Starting…")).font(.title3)
            }
            if let link = receiver.pendingLink {
                Text(L10n.text("Received %@. Add it?", receiver.pendingName.isEmpty ? link : receiver.pendingName + " · " + link))
                    .font(.headline).lineLimit(3).accessibilityIdentifier("sub.receiver.pending")
                HStack(spacing: 24) {
                    Button(L10n.text("Add")) {
                        let link = link, name = receiver.pendingName
                        receiver.reject()
                        Task { await store.importSubscription(address: link, name: name) }
                        dismiss()
                    }
                    .focused($focus, equals: .accept)
                    Button(L10n.text("Discard")) { receiver.reject() }.focused($focus, equals: .discard)
                }
            }
            if !receiver.pendingFiles.isEmpty {
                Text(L10n.text("Received %lld file(s): %@. Add them?", receiver.pendingFiles.count,
                               receiver.pendingFiles.map(\.name).joined(separator: ", ")))
                    .font(.headline).lineLimit(3).accessibilityIdentifier("sub.receiver.pendingFiles")
                HStack(spacing: 24) {
                    Button(L10n.text("Add")) {
                        let files = receiver.pendingFiles
                        receiver.reject()
                        importingFiles = true
                        importNote = L10n.text("Adding %lld file(s)…", files.count)
                        Task {
                            let before = Set(store.subscriptions.map(\.address))
                            var failed: [String] = []
                            for (index, file) in files.enumerated() {
                                importNote = L10n.text("Adding %lld / %lld: %@", index + 1, files.count, file.name)
                                let temp = FileManager.default.temporaryDirectory.appending(path: file.name)
                                do { try Data(file.text.utf8).write(to: temp, options: .atomic) }
                                catch { failed.append(file.name); continue }
                                store.importError = nil
                                await store.importSubscriptionFile(temp)
                                if store.importError != nil { failed.append(file.name) }
                            }
                            importingFiles = false
                            let added = Set(store.subscriptions.map(\.address)).subtracting(before).count
                            var summary = L10n.text("Added %lld of %lld file(s).", added, files.count)
                            if !failed.isEmpty { summary += " " + L10n.text("Failed: %@", failed.joined(separator: ", ")) }
                            if let notice = store.notice { summary += " " + notice }
                            importNote = summary
                        }
                    }
                    .disabled(importingFiles)
                    .focused($focus, equals: .accept)
                    Button(L10n.text("Discard")) { receiver.reject() }.focused($focus, equals: .discard)
                }
            }
            if let note = receiver.note { Text(note).foregroundStyle(.secondary) }
            if let importNote { Text(importNote).font(.headline).multilineTextAlignment(.center).accessibilityIdentifier("sub.receiver.importNote") }
            Button(L10n.text("Close")) { dismiss() }.focused($focus, equals: .close)
        }
        .padding(50)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.03, green: 0.03, blue: 0.10).ignoresSafeArea())
        .onChange(of: receiver.pendingLink) { _, link in focus = link == nil ? .close : .accept }
        .onChange(of: receiver.pendingFiles.count) { _, count in if count > 0 { focus = .accept } }
        .onAppear { focus = .close; receiver.start() }
        .onDisappear { receiver.stop() }
    }
}

/// The export listener (#T592, locked down in #T602): the TV serves one page whose button downloads the
/// already-encrypted backup file once, then the listener closes.
@MainActor @Observable final class BackupExportServer {
    private(set) var address: String?
    private(set) var note: String?
    /// True after the one download went out and the listener closed.
    private(set) var sent = false
    private var server: MusicExtensionReceiver.Server?

    func start(backup: Data, name: String) {
        guard server == nil else { return }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let made = MusicExtensionReceiver.Server(token: token, page: Self.page, download: (name, backup)) { _ in false }
        made.onDownloaded = { [weak self] in Task { @MainActor in self?.sent = true; self?.stop() } }
        server = made
        Task {
            do {
                let port = try await made.start()
                guard server === made else { return }
                address = "http://\(MusicExtensionReceiver.localAddress() ?? "127.0.0.1"):\(port)/\(token)"
            } catch { note = error.localizedDescription }
        }
    }

    func stop() { server?.stop(); server = nil; address = nil }

    static let page = """
    <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>XiMPlayer</title></head><body style="font-family:-apple-system,sans-serif;max-width:560px;margin:32px auto;padding:0 16px">
    <h2>XiMPlayer backup</h2>
    <p>Download the backup file from your Apple TV. It is encrypted with the backup password set on the TV; you need it to restore.</p>
    <p><a id="d" style="font-size:18px"><button style="font-size:18px;padding:10px 20px">Download Backup</button></a></p>
    <script>document.getElementById('d').href = location.pathname + '/dl';</script>
    </body></html>
    """
}

/// The restore listener (#T592, locked down in #T602): a phone picks the backup file on the TV's page and sends
/// it; the TV asks before merging it in. A locked file waits for its password first; the listener closes the
/// moment a restore succeeds.
@MainActor @Observable final class BackupRestoreServer {
    private(set) var address: String?
    private(set) var pending: SubscriptionBackup?
    /// A locked file that arrived whole, waiting for its password.
    private(set) var locked: String?
    private(set) var note: String?
    private var server: MusicExtensionReceiver.Server?

    func start() {
        guard server == nil else { return }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let made = MusicExtensionReceiver.Server(token: token, page: Self.page) { [weak self] text in
            await MainActor.run { self?.received(text) ?? false }
        }
        server = made
        Task {
            do {
                let port = try await made.start()
                guard server === made else { return }
                address = "http://\(MusicExtensionReceiver.localAddress() ?? "127.0.0.1"):\(port)/\(token)"
            } catch { note = error.localizedDescription }
        }
    }

    func stop() { server?.stop(); server = nil; address = nil; pending = nil; locked = nil }

    private func received(_ text: String) -> Bool {
        guard pending == nil, locked == nil else { return false }
        if let backup = SubscriptionBackup.decode(text) { pending = backup; note = nil; return true }
        if BackupProtection.isProtected(text) { locked = text; note = nil; return true }
        note = L10n.text("This file is not a XiMPlayer backup.")
        return false
    }

    func reject() { pending = nil; locked = nil }

    /// Tries the password on the waiting locked file. True when it opened and became the pending restore.
    func unlock(_ password: String) -> Bool {
        guard let text = locked, let backup = BackupProtection.decrypt(text, password: password) else { return false }
        locked = nil
        pending = backup
        return true
    }

    static let page = """
    <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>XiMPlayer</title></head><body style="font-family:-apple-system,sans-serif;max-width:560px;margin:32px auto;padding:0 16px">
    <h2>Restore a backup</h2>
    <p>Pick the XiMPlayer or XiPlayer backup file. It is sent to your Apple TV, which asks you to confirm before merging it in.</p>
    <input id="f" type="file" accept=".json,application/json"><p><button id="b" style="font-size:18px;padding:10px 20px">Send to Apple TV</button></p>
    <p id="m"></p>
    <script>
    document.getElementById('b').onclick=async function(){
      var m=document.getElementById('m'),f=document.getElementById('f').files[0];
      if(!f){m.textContent='Pick a file first.';return}
      try{var t=await f.text();var r=await fetch(location.pathname,{method:'POST',headers:{'Content-Type':'text/plain'},body:t});
      var s=await r.text();m.textContent=r.ok?'Sent. Confirm on your Apple TV.':(r.status==409?'Not a XiMPlayer/XiPlayer backup, or the TV is waiting for an answer.':'Failed: '+s)}
      catch(e){m.textContent='Failed: '+e}
    }
    </script></body></html>
    """
}

/// What a restore asks before merging, on either platform: how many subscriptions are new, and which sign-ins come along.
@MainActor
func backupRestorePrompt(_ backup: SubscriptionBackup, store: Store) -> String {
    let added = backup.addedSubscriptions(current: store.subscriptions)
    var parts = [added == 1 ? L10n.text("1 new subscription.") : L10n.text("%lld new subscriptions.", added)]
    let signIns = backup.signInSummary
    var kinds: [String] = []
    if signIns.drives { kinds.append(L10n.text("drive accounts")) }
    if signIns.servers > 0 { kinds.append(L10n.text("%lld server(s)", signIns.servers)) }
    if signIns.bilibili { kinds.append("Bilibili") }
    if signIns.douyin { kinds.append(L10n.text("Douyin")) }
    if !kinds.isEmpty { parts.append(L10n.text("Sign-ins (%@) in the file replace the saved ones.", kinds.joined(separator: ", "))) }
    return parts.joined(separator: " ")
}

/// 备份与恢复 (#T592): export and restore over the local network, the Apple TV having no Files picker.
struct TVBackupPage: View {
    @Environment(Store.self) private var store
    @State private var exporting = false
    @State private var restoring = false
    var body: some View {
        TVSettingsSubpage(symbol: "externaldrive.fill", title: L10n.text("Back Up or Restore")) {
            TVSettingsSection(footer: L10n.text("One file with every subscription and the saved sign-ins (drive cookies, servers, Bilibili and Douyin). The file holds sign-in information: keep it safe.")) {
                TVSettingsAction(title: L10n.text("Export Backup")) { exporting = true }
                    .accessibilityIdentifier("backup.export")
                TVSettingsAction(title: L10n.text("Restore from Backup")) { restoring = true }
                    .accessibilityIdentifier("backup.restore")
            }
        }
        .fullScreenCover(isPresented: $exporting) { TVBackupExportScreen().environment(store) }
        .fullScreenCover(isPresented: $restoring) { TVBackupRestoreScreen().environment(store) }
    }
}

private struct TVBackupExportScreen: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var server = BackupExportServer()
    // #T602: the backup is encrypted with this password before the listener even starts.
    @State private var password = ""
    @State private var passwordCheck = ""
    @State private var failed: String?
    var body: some View {
        VStack(spacing: 24) {
            Text(L10n.text("Export Backup")).font(.title2.bold())
            if server.address == nil, !server.sent {
                Text(L10n.text("Set a backup password. The whole backup file is encrypted with it before it leaves the Apple TV; you need it to restore."))
                    .multilineTextAlignment(.center)
                SecureField(L10n.text("Password (6+ characters)"), text: $password).frame(width: 520)
                SecureField(L10n.text("Confirm password"), text: $passwordCheck).frame(width: 520)
                if let failed { Text(failed).foregroundStyle(.secondary) }
                Button(L10n.text("Encrypt and Continue")) { start() }.accessibilityIdentifier("backup.export.start")
            } else {
                Text(L10n.text("Scan the code with a phone or computer on the same Wi-Fi, then tap Download Backup on the page. The file is encrypted with your backup password."))
                    .multilineTextAlignment(.center)
                if let address = server.address {
                    if let image = QRCode.image(address, scale: 8) {
                        Image(image, scale: 1, label: Text(L10n.text("Address code"))).interpolation(.none).resizable().scaledToFit()
                            .frame(width: 320, height: 320).background(.white)
                    }
                    Text(address).font(.system(size: 28, weight: .semibold, design: .monospaced)).accessibilityIdentifier("backup.export.address")
                } else if server.sent {
                    Text(L10n.text("Downloaded. The listener is closed.")).font(.title3)
                } else {
                    Text(L10n.text("Starting…")).font(.title3)
                }
                if let note = server.note { Text(note).foregroundStyle(.secondary) }
            }
            Button(L10n.text("Close")) { dismiss() }
        }
        .padding(50)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.03, green: 0.03, blue: 0.10).ignoresSafeArea())
        .onDisappear { server.stop() }
    }

    private func start() {
        guard BackupProtection.acceptable(password) else { failed = L10n.text("The password needs at least 6 characters."); return }
        guard password == passwordCheck else { failed = L10n.text("Passwords don't match."); return }
        failed = nil
        let chosen = password
        password = ""; passwordCheck = ""
        do {
            let data = try BackupProtection.encrypt(store.makeSubscriptionBackup(), password: chosen)
            server.start(backup: data, name: SubscriptionBackup.fileName())
        } catch {
            failed = L10n.text("Couldn't write the backup: %@", error.localizedDescription)
        }
    }
}

private struct TVBackupRestoreScreen: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var server = BackupRestoreServer()
    @State private var restored: String?
    @State private var unlock = ""
    @State private var unlockNote: String?
    private enum Field { case accept, discard, close }
    @FocusState private var focus: Field?
    var body: some View {
        VStack(spacing: 24) {
            Text(L10n.text("Restore from Backup")).font(.title2.bold())
            Text(L10n.text("Scan the code with a phone or computer on the same Wi-Fi, then pick the backup file on the page.")).multilineTextAlignment(.center)
            if let address = server.address {
                if let image = QRCode.image(address, scale: 8) {
                    Image(image, scale: 1, label: Text(L10n.text("Address code"))).interpolation(.none).resizable().scaledToFit()
                        .frame(width: 320, height: 320).background(.white)
                }
                Text(address).font(.system(size: 28, weight: .semibold, design: .monospaced)).accessibilityIdentifier("backup.restore.address")
            } else if restored == nil {
                Text(L10n.text("Starting…")).font(.title3)
            }
            if server.locked != nil {
                Text(L10n.text("This backup is locked. Enter the password it was exported with.")).multilineTextAlignment(.center)
                SecureField(L10n.text("Password"), text: $unlock).frame(width: 520)
                Button(L10n.text("Unlock")) {
                    unlockNote = server.unlock(unlock) ? nil : L10n.text("Wrong password or damaged file.")
                    unlock = ""
                }
                .accessibilityIdentifier("backup.restore.unlock")
                if let unlockNote { Text(unlockNote).foregroundStyle(.secondary) }
            }
            if let backup = server.pending {
                Text(backupRestorePrompt(backup, store: store)).font(.headline).multilineTextAlignment(.center).accessibilityIdentifier("backup.restore.pending")
                HStack(spacing: 24) {
                    Button(L10n.text("Restore")) {
                        // The merge succeeded: the listener has done its job and closes right away (#T602).
                        restored = store.restoreSubscriptionBackup(backup)
                        server.stop()
                    }
                    .accessibilityIdentifier("backup.restore.accept").focused($focus, equals: .accept)
                    Button(L10n.text("Discard")) { server.reject() }.focused($focus, equals: .discard)
                }
            }
            if let restored { Text(restored).foregroundStyle(.secondary) }
            if let note = server.note { Text(note).foregroundStyle(.secondary) }
            Button(L10n.text("Close")) { dismiss() }.focused($focus, equals: .close)
        }
        .padding(50)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.03, green: 0.03, blue: 0.10).ignoresSafeArea())
        .onChange(of: server.pending == nil) { _, gone in focus = gone ? .close : .accept }
        .onAppear { focus = .close; server.start() }
        .onDisappear { server.stop() }
    }
}
#endif
