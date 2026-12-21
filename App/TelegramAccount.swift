import Foundation
import Observation
import TVCore
#if canImport(TDLibKit)
import TDLibKit
// TDLib's client is thread-safe by design (its own queues serialise sends
// and updates); the wrapper just has not declared it.
extension TDLibClient: @retroactive @unchecked Sendable {}
#endif
#if os(iOS) || os(tvOS)
import UIKit
#endif

/// The viewer's own Telegram account, signed in over MTProto (TDLib) so
/// channels whose public preview Telegram withholds (langyoupp, hanguo684)
/// list and play here without joining. The api_id/api_hash are the
/// viewer's own (my.telegram.org), filled in Account → Telegram Sign-in
/// Browsing and kept in the keychain (`TelegramLoginSettings`); sign-in is
/// by QR scan (TDLib's other-device confirmation: a tg://login link shown
/// as a code, scanned and confirmed in Telegram on the phone — no phone
/// number typed, which is the easy path on Apple TV) or by phone number +
/// code. The session
/// lives in TDLib's database in Application Support. Nothing is baked in
/// and no channel is joined: a public username resolves and its history
/// reads, exactly as in Telegram itself.
@MainActor @Observable final class TelegramAccount: TelegramSignedInBrowsing {
    static let shared = TelegramAccount()

    enum Phase: Equatable {
        case idle            // not started (no saved session, or signed out)
        case starting        // client starting / parameters going in
        case waitPhone       // ready for the phone number
        case waitQR(link: String)  // tg://login link shown as a code, waiting for the scan
        case waitCode        // code sent, waiting for it
        case waitPassword(hint: String)
        case ready           // signed in
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var busy = false
    /// When the QR link on show arrived; TDLib rotates it frequently
    /// (a fresh authorizationStateWaitOtherDeviceConfirmation), and the
    /// page counts down from this and refreshes if no new link comes.
    private(set) var qrUpdatedAt: Foundation.Date?  // TDLibKit has its own Date
    /// How long one QR link is treated as live for the countdown.
    static let qrLifetime: TimeInterval = 30
    private(set) var accountName: String?
    var errorMessage: String?

    #if canImport(TDLibKit)
    private static let manager = TDLibClientManager()
    private var client: TDLibClient?
    private var parametersSent = false
    private var chatIDs: [String: Int64] = [:]
    /// Bumped whenever the client is replaced (QR cancel/refresh, sign
    /// out), so a closing client's late updates cannot clobber the new one.
    private var clientGeneration = 0
    private var lastClosedGeneration = 0
    #endif
    private static let signedInKey = "telegram.login.signedIn"

    private init() {}

    /// Registers the signed-in reader with the channel source, and quietly
    /// restores a saved session so withheld channels work from launch.
    static func install() {
        TelegramSignedIn.provider = shared
        if UserDefaults.standard.bool(forKey: signedInKey) {
            Task { _ = await shared.isReady() }
        }
    }

    var isSignedIn: Bool { phase == .ready }

    /// One line for the account/settings rows.
    var statusText: String {
        switch phase {
        case .ready: return accountName ?? L10n.text("Signed in")
        case .waitQR: return L10n.text("Waiting for QR scan")
        case .waitCode: return L10n.text("Waiting for code")
        case .waitPassword: return L10n.text("Waiting for password")
        case .starting, .waitPhone: return busy ? L10n.text("Signing in…") : ""
        case .idle, .failed: return TelegramLoginSettings.load().apiConfigured ? "api_id ✓" : ""
        }
    }

    private var settings: TelegramLoginSettings { TelegramLoginSettings.load() }

    // MARK: - Sign-in flow (account page)

    /// Saves the configuration and asks Telegram to send a sign-in code.
    func sendCode(apiID: String, apiHash: String, phone: String) async {
        errorMessage = nil
        let entered = TelegramLoginSettings(apiID: apiID, apiHash: apiHash, phone: phone)
        guard entered.isConfigured else {
            errorMessage = L10n.text("Still needed: %@", entered.missing.joined(separator: ", "))
            return
        }
        entered.save()
        busy = true
        defer { busy = false }
        do {
            switch phase {
            case .waitQR, .failed: await resetUnauthenticatedClient()
            default: break
            }
            try await ensureClient()
            if phase == .ready { return }
            try await waitForPhase([.waitPhone, .waitCode, .ready], seconds: 30, matchingPassword: true)
            if case .waitPassword = phase { return }
            if phase == .ready { return }
            #if canImport(TDLibKit)
            guard let client else { throw failure(L10n.text("Telegram sign-in is not available in this build.")) }
            try await client.setAuthenticationPhoneNumber(phoneNumber: entered.phone, settings: nil)
            try await waitForPhase([.waitCode, .waitPassword(hint: ""), .ready], seconds: 30, matchingPassword: true)
            #endif
        } catch {
            errorMessage = message(for: error)
        }
    }

    /// Saves the configuration and asks Telegram for a QR sign-in link:
    /// the page shows it as a code, the viewer scans and confirms it in
    /// Telegram on their phone (Settings → Devices → Link Desktop
    /// Device). No phone number is needed. TDLib rotates the link on its
    /// own (each rotation arrives as a new waitQR phase); a two-step
    /// verification password, when the account has one, is asked for
    /// after the scan, exactly as after a phone code.
    func startQRCode(apiID: String, apiHash: String, phone: String) async {
        errorMessage = nil
        let entered = TelegramLoginSettings(apiID: apiID, apiHash: apiHash, phone: phone)
        guard entered.apiConfigured else {
            errorMessage = L10n.text("Still needed: %@", entered.missingAPI.joined(separator: ", "))
            return
        }
        entered.save()
        if phase == .ready { return }
        if case .waitQR = phase { return }  // a code is already on show
        busy = true
        defer { busy = false }
        do {
            // A pending phone-code/password attempt cannot switch to QR in
            // place reliably; start the unauthenticated client afresh.
            switch phase {
            case .waitCode, .waitPassword, .failed: await resetUnauthenticatedClient()
            default: break
            }
            try await ensureClient()
            if phase == .ready { return }
            try await waitForPhase([.waitPhone, .waitCode, .ready], seconds: 30, matchingPassword: true, matchingQR: true)
            if phase == .ready { return }
            if case .waitQR = phase { return }
            if case .waitPassword = phase { return }
            #if canImport(TDLibKit)
            guard let client else { throw failure(L10n.text("Telegram sign-in is not available in this build.")) }
            try await client.requestQrCodeAuthentication(otherUserIds: [])
            try await waitForPhase([.ready], seconds: 30, matchingPassword: true, matchingQR: true)
            #endif
        } catch {
            errorMessage = message(for: error)
        }
    }

    /// A fresh QR code now (the one on show expired, was refused on the
    /// phone, or simply was not scanned in time). The unauthenticated
    /// client restarts, so the new link is a new login token.
    func refreshQRCode() async {
        guard case .waitQR = phase else { return }
        let saved = settings
        await resetUnauthenticatedClient()
        await startQRCode(apiID: saved.apiID, apiHash: saved.apiHash, phone: saved.phone)
    }

    /// Gives up the QR attempt (or switches back to phone + code): the
    /// pending login token dies with the unauthenticated client.
    func cancelQRCode() async {
        guard case .waitQR = phase else { return }
        errorMessage = nil
        busy = true
        defer { busy = false }
        await resetUnauthenticatedClient()
    }

    func submitCode(_ code: String) async {
        errorMessage = nil
        busy = true
        defer { busy = false }
        do {
            #if canImport(TDLibKit)
            guard let client else { throw failure(L10n.text("Telegram sign-in is not available in this build.")) }
            try await client.checkAuthenticationCode(code: code.trimmingCharacters(in: .whitespaces))
            try await waitForPhase([.ready, .waitPassword(hint: "")], seconds: 30, matchingPassword: true)
            #endif
        } catch {
            errorMessage = message(for: error)
        }
    }

    func submitPassword(_ password: String) async {
        errorMessage = nil
        busy = true
        defer { busy = false }
        do {
            #if canImport(TDLibKit)
            guard let client else { throw failure(L10n.text("Telegram sign-in is not available in this build.")) }
            try await client.checkAuthenticationPassword(password: password)
            try await waitForPhase([.ready], seconds: 30)
            #endif
        } catch {
            errorMessage = message(for: error)
        }
    }

    /// Signs out and forgets the session and the saved configuration.
    func signOutAndClear() async {
        busy = true
        defer { busy = false }
        #if canImport(TDLibKit)
        clientGeneration += 1
        if let client {
            try? await client.logOut()
            try? await client.close()
        }
        client = nil
        parametersSent = false
        chatIDs.removeAll()
        #endif
        qrUpdatedAt = nil
        UserDefaults.standard.removeObject(forKey: Self.signedInKey)
        TelegramLoginSettings.clear()
        phase = .idle
        accountName = nil
        errorMessage = nil
        try? FileManager.default.removeItem(at: Self.databaseDirectory)
    }

    // MARK: - TelegramSignedInBrowsing

    func isReady() async -> Bool {
        if phase == .ready { return true }
        // Only a saved session starts on its own; a first sign-in is the
        // account page's explicit flow, never a surprise code.
        if case .waitQR = phase { return false }
        guard UserDefaults.standard.bool(forKey: Self.signedInKey), settings.apiConfigured else { return false }
        do {
            try await ensureClient()
            try await waitForPhase([.ready, .waitPhone], seconds: 20)
        } catch {
            return phase == .ready
        }
        return phase == .ready
    }

    func posts(channel: String, beforeID: Int?, query: String?) async throws -> [TelegramSignedInPost] {
        #if canImport(TDLibKit)
        let client = try await readyClient()
        let chatID = try await chatID(channel: channel, client: client)
        let messages: [Message]
        if let query, !query.isEmpty {
            let found = try await client.searchChatMessages(
                chatId: chatID, filter: nil, fromMessageId: Int64(beforeID ?? 0),
                limit: 20, offset: 0, query: query, senderId: nil, topicId: nil)
            messages = found.messages
        } else {
            let history = try await client.getChatHistory(
                chatId: chatID, fromMessageId: Int64(beforeID ?? 0), limit: 20, offset: 0, onlyLocal: false)
            messages = history.messages ?? []
        }
        return messages.map { post(from: $0, channel: channel) }
        #else
        throw failure(L10n.text("Telegram sign-in is not available in this build."))
        #endif
    }

    func post(channel: String, id: Int) async throws -> TelegramSignedInPost? {
        #if canImport(TDLibKit)
        let client = try await readyClient()
        let chatID = try await chatID(channel: channel, client: client)
        let message = try await client.getMessage(chatId: chatID, messageId: Int64(id))
        return post(from: message, channel: channel)
        #else
        throw failure(L10n.text("Telegram sign-in is not available in this build."))
        #endif
    }

    func playVideo(address: String) async throws -> URL {
        #if canImport(TDLibKit)
        // tgfile://<channel>/<message id>
        let parts = address.dropFirst("tgfile://".count).split(separator: "/")
        guard parts.count == 2, let messageID = Int(parts[1]) else { throw TVError.invalidURL }
        let channel = String(parts[0])
        let client = try await readyClient()
        let chatID = try await chatID(channel: channel, client: client)
        let message = try await client.getMessage(chatId: chatID, messageId: Int64(messageID))
        guard let file = videoFile(of: message) else {
            throw TVError.unsupported(L10n.text("This Telegram post has no playable video."))
        }
        // Start the download now; the stream reads ranges as they arrive.
        _ = try? await client.downloadFile(fileId: file.id, limit: 0, offset: 0, priority: 32, synchronous: false)
        let length = max(file.size, file.expectedSize)
        let ext = (file.name as NSString).pathExtension
        let fileID = file.id
        let source = TelegramStreamSource(length: length, fileExtension: ext.isEmpty ? "mp4" : ext) { [weak self] range in
            guard let self else { throw CancellationError() }
            return try await self.read(fileID: fileID, range: range)
        }
        let id = TelegramStreams.register(source)
        return try await LocalMediaServer.shared.telegramAddress(id: id, fileExtension: source.fileExtension)
        #else
        throw failure(L10n.text("Telegram sign-in is not available in this build."))
        #endif
    }

    // MARK: - Client

    private func failure(_ text: String) -> TVError { .unsupported(text) }

    private func message(for error: Swift.Error) -> String {
        #if canImport(TDLibKit)
        if let td = error as? TDLibKit.Error {
            // Telegram's own wording for the common sign-in failures, in Chinese.
            switch td.message {
            case "PHONE_CODE_INVALID": return L10n.text("That code is not right. Check the code Telegram sent and try again.")
            case "PHONE_CODE_EXPIRED": return L10n.text("That code has expired. Send a new code and try again.")
            case "PHONE_NUMBER_INVALID": return L10n.text("That phone number is not valid. Use international form, for example +86…")
            case "PASSWORD_HASH_INVALID": return L10n.text("That two-step verification password is not right.")
            case "AUTH_TOKEN_EXPIRED", "AUTH_TOKEN_INVALID": return L10n.text("That QR code has expired. Refresh it and scan the new code.")
            case "API_ID_INVALID", "API_ID_PUBLISHED_FLOOD": return L10n.text("Telegram refused this api_id/api_hash. Check them at my.telegram.org and try again.")
            default:
                if td.message.hasPrefix("FLOOD_WAIT") {
                    return L10n.text("Telegram asked to wait before trying again (%@).", td.message)
                }
                return td.message
            }
        }
        #endif
        return error.localizedDescription
    }

    private static var databaseDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appending(path: "TelegramAccount", directoryHint: .isDirectory)
    }

    private func ensureClient() async throws {
        #if canImport(TDLibKit)
        if client != nil { return }
        let settings = self.settings
        guard let apiID = settings.apiIDValue, settings.apiHashValid else {
            throw failure(L10n.text("Fill in your own api_id/api_hash first (my.telegram.org → API development tools)."))
        }
        phase = .starting
        parametersSent = false
        clientGeneration += 1
        let generation = clientGeneration
        let created = Self.manager.createClient { [weak self] data, client in
            guard let update = try? client.decoder.decode(Update.self, from: data) else { return }
            if case .updateAuthorizationState(let state) = update {
                Task { @MainActor [weak self] in
                    await self?.authorizationChanged(state.authorizationState, generation: generation)
                }
            }
        }
        client = created
        // Parameters go in when TDLib asks; the update may already be on its
        // way, and authorizationChanged sends them then. Ask directly too,
        // in case the first update raced this assignment.
        if let state = try? await created.getAuthorizationState() {
            await authorizationChanged(state, generation: generation)
        }
        #else
        throw failure(L10n.text("Telegram sign-in is not available in this build."))
        #endif
    }

    /// Closes an unauthenticated client and wipes its database, so the
    /// next sign-in attempt (QR refresh/cancel, switching to phone + code)
    /// starts from a clean wait-for-phone-number state with no pending
    /// login token. Never touches a signed-in session.
    private func resetUnauthenticatedClient() async {
        #if canImport(TDLibKit)
        guard phase != .ready, !UserDefaults.standard.bool(forKey: Self.signedInKey) else { return }
        let generation = clientGeneration
        clientGeneration += 1  // the old client's late updates are stale now
        let old = client
        client = nil
        parametersSent = false
        chatIDs.removeAll()
        qrUpdatedAt = nil
        phase = .idle
        if let old {
            try? await old.close()
            // Resources (and the database files) are freed only once the
            // closed state arrives; wait for it, but do not hang on it.
            let deadline = Date().addingTimeInterval(5)
            while lastClosedGeneration < generation, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        try? FileManager.default.removeItem(at: Self.databaseDirectory)
        #endif
    }

    #if canImport(TDLibKit)
    private func authorizationChanged(_ state: AuthorizationState, generation: Int) async {
        if case .authorizationStateClosed = state {
            lastClosedGeneration = max(lastClosedGeneration, generation)
            guard generation == clientGeneration else { return }
            client = nil
            parametersSent = false
            qrUpdatedAt = nil
            if phase != .idle { phase = .idle }
            return
        }
        guard generation == clientGeneration else { return }
        switch state {
        case .authorizationStateWaitTdlibParameters:
            guard !parametersSent, let client else { return }
            parametersSent = true
            let settings = self.settings
            let directory = Self.databaseDirectory
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            do {
                try await client.setTdlibParameters(
                    apiHash: settings.apiHash.trimmingCharacters(in: .whitespaces),
                    apiId: settings.apiIDValue,
                    applicationVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.8.34",
                    databaseDirectory: directory.appending(path: "db").path,
                    databaseEncryptionKey: nil,
                    deviceModel: Self.deviceModel,
                    filesDirectory: directory.appending(path: "files").path,
                    systemLanguageCode: Locale.current.identifier,
                    systemVersion: nil,
                    useChatInfoDatabase: true,
                    useFileDatabase: true,
                    useMessageDatabase: true,
                    useSecretChats: false,
                    useTestDc: false)
            } catch {
                phase = .failed(message(for: error))
                errorMessage = message(for: error)
            }
        case .authorizationStateWaitPhoneNumber:
            if phase != .ready {
                if case .waitQR = phase {} else { phase = .waitPhone }
            }
        case .authorizationStateWaitOtherDeviceConfirmation(let wait):
            // The tg://login link to show as a QR code. TDLib sends a
            // fresh one frequently, which is the auto-refresh.
            phase = .waitQR(link: wait.link)
            qrUpdatedAt = Date()
        case .authorizationStateWaitCode:
            phase = .waitCode
        case .authorizationStateWaitPassword(let wait):
            phase = .waitPassword(hint: wait.passwordHint)
        case .authorizationStateReady:
            phase = .ready
            qrUpdatedAt = nil
            UserDefaults.standard.set(true, forKey: Self.signedInKey)
            if let client, let me = try? await client.getMe() {
                let name = [me.firstName, me.lastName].filter { !$0.isEmpty }.joined(separator: " ")
                accountName = name.isEmpty ? me.phoneNumber : name
            }
        case .authorizationStateLoggingOut, .authorizationStateClosing, .authorizationStateClosed:
            break
        default:
            // Email/registration/premium states this sign-in does not drive:
            // say so instead of spinning.
            var pending = phase == .starting || phase == .waitPhone
            if case .waitQR = phase { pending = true }
            if pending {
                phase = .failed(L10n.text("Telegram asked for a sign-in step XiMPlayer does not handle yet. Finish signing in in Telegram itself, then try again here."))
            }
        }
    }

    private static var deviceModel: String {
        #if os(iOS) || os(tvOS)
        return UIDevice.current.model
        #else
        return "Mac"
        #endif
    }

    private func readyClient() async throws -> TDLibClient {
        guard await isReady(), let client else {
            throw failure(L10n.text("Sign in to Telegram in Account → Telegram Sign-in Browsing first, then try again."))
        }
        return client
    }

    private func chatID(channel: String, client: TDLibClient) async throws -> Int64 {
        if let cached = chatIDs[channel.lowercased()] { return cached }
        let chat = try await client.searchPublicChat(username: channel)
        chatIDs[channel.lowercased()] = chat.id
        return chat.id
    }

    /// The playable file a message carries: its video, a document that is one, or a song document.
    private func videoFile(of message: Message) -> (id: Int, size: Int64, expectedSize: Int64, name: String)? {
        switch message.content {
        case .messageVideo(let content):
            let file = content.video.video
            return (file.id, file.size, file.expectedSize, content.video.fileName)
        case .messageDocument(let content) where content.document.mimeType.hasPrefix("video/")
            || content.document.mimeType.hasPrefix("audio/")
            || CloudFile.isAudioTrack(content.document.fileName):
            let file = content.document.document
            return (file.id, file.size, file.expectedSize, content.document.fileName)
        case .messageAnimation(let content):
            let file = content.animation.animation
            return (file.id, file.size, file.expectedSize, content.animation.fileName)
        default:
            return nil
        }
    }

    private func post(from message: Message, channel: String) -> TelegramSignedInPost {
        let text: FormattedText?
        switch message.content {
        case .messageText(let content): text = content.text
        case .messageVideo(let content): text = content.caption
        case .messageDocument(let content): text = content.caption
        case .messagePhoto(let content): text = content.caption
        case .messageAnimation(let content): text = content.caption
        default: text = nil
        }
        let body = text?.text ?? ""
        var links: [TelegramSignedInPost.Link] = []
        var seen = Set<String>()
        func addLink(_ url: String) {
            let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.lowercased().hasPrefix("http"), seen.insert(trimmed).inserted else { return }
            links.append(.init(name: "", url: trimmed))
        }
        // Links the post carries: text-url entities, and bare addresses in the text.
        if let text {
            let ns = text.text as NSString
            for entity in text.entities {
                switch entity.type {
                case .textEntityTypeTextUrl(let link): addLink(link.url)
                case .textEntityTypeUrl:
                    let range = NSRange(location: entity.offset, length: entity.length)
                    if range.location + range.length <= ns.length { addLink(ns.substring(with: range)) }
                default: break
                }
            }
        }
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let ns = body as NSString
            for match in detector.matches(in: body, range: NSRange(location: 0, length: ns.length)) {
                if let url = match.url { addLink(url.absoluteString) }
            }
        }
        let firstLine = body.split(separator: "\n").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        let file = videoFile(of: message)
        let title = firstLine.isEmpty ? (file?.name.isEmpty == false ? file!.name : "@\(channel)") : String(firstLine.prefix(80))
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let date = message.date > 0 ? formatter.string(from: Date(timeIntervalSince1970: TimeInterval(message.date))) : ""
        return TelegramSignedInPost(
            id: Int(message.id), title: title, text: body, date: date,
            videoAddress: file != nil
                ? TelegramSignedIn.videoAddress(channel: channel, messageID: Int(message.id)) : nil,
            links: links,
            isAudio: file.map { CloudFile.isAudioTrack($0.name) } ?? false)
    }

    /// Bytes of a downloading file, waiting for them to arrive. A range past
    /// the downloaded prefix asks TDLib to fetch from there (a seek, or an
    /// mp4 whose index sits at the end), so playback does not wait for the
    /// whole file in order.
    private func read(fileID: Int, range: ClosedRange<Int64>) async throws -> Data {
        guard let client else { throw CancellationError() }
        let deadline = Date().addingTimeInterval(120)
        var asked = false
        while true {
            let file = try await client.getFile(fileId: fileID)
            let local = file.local
            let availableEnd: Int64
            if local.isDownloadingCompleted {
                availableEnd = max(file.size, file.expectedSize)
            } else if range.lowerBound >= local.downloadOffset {
                availableEnd = local.downloadOffset + local.downloadedPrefixSize
            } else {
                availableEnd = local.downloadOffset
            }
            if range.lowerBound < availableEnd, !local.path.isEmpty {
                let end = min(range.upperBound, availableEnd - 1)
                if let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: local.path)) {
                    defer { try? handle.close() }
                    try? handle.seek(toOffset: UInt64(range.lowerBound))
                    if let data = try? handle.read(upToCount: Int(end - range.lowerBound + 1)), !data.isEmpty {
                        return data
                    }
                }
            }
            if local.isDownloadingCompleted { throw CancellationError() }
            if !asked || !local.isDownloadingActive {
                asked = true
                // Fetch from where the player is reading when that is ahead
                // of the prefix; otherwise keep the sequential download going.
                let offset = range.lowerBound >= availableEnd ? range.lowerBound : Int64(0)
                _ = try? await client.downloadFile(fileId: fileID, limit: 0, offset: offset,
                                                   priority: 32, synchronous: false)
            }
            guard Date() < deadline else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(250))
        }
    }
    #endif

    private func waitForPhase(_ wanted: [Phase], seconds: TimeInterval, matchingPassword: Bool = false,
                              matchingQR: Bool = false) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            if wanted.contains(phase) { return }
            if matchingPassword, case .waitPassword = phase { return }
            if matchingQR, case .waitQR = phase { return }
            if case .failed(let text) = phase { throw failure(text) }
            guard Date() < deadline else {
                throw failure(L10n.text("Telegram did not answer in time. Check the network and try again."))
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }
}
