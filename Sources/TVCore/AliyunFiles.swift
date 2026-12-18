import Foundation

/// Aliyun Drive （阿里云盘） through its web API, signed in with the refresh token saved under
/// Cloud Drive Accounts. The token is exchanged for an access token and the drive's ids; a
/// rotated refresh token is saved back. A folder and a file are known by their id; the top
/// folder is "root". Files hand over as stored, from a signed link.
actor AliyunFiles {
    static let shared = AliyunFiles()
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36"

    private let session: URLSession
    private var accessToken = ""
    private var driveID = ""
    private var signedIn = ""

    init(session: URLSession? = nil) {
        self.session = session ?? {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpShouldSetCookies = false
            configuration.timeoutIntervalForRequest = 20
            return URLSession(configuration: configuration)
        }()
    }

    private var name: String { L10n.text("Aliyun Drive") }

    func list(_ folder: String) async throws -> [CloudFile] {
        var files: [CloudFile] = []
        var marker = ""
        var seenMarkers = Set<String>()
        for _ in 0..<50 {
            var body: [String: Any] = ["drive_id": try await drive(), "parent_file_id": folder,
                                       "limit": 100, "order_by": "name", "order_direction": "ASC"]
            if !marker.isEmpty { body["marker"] = marker }
            let answer = try await call("https://api.aliyundrive.com/adrive/v3/file/list", body)
            let items = answer["items"] as? [[String: Any]] ?? []
            files += items.compactMap(Self.file)
            marker = answer["next_marker"] as? String ?? ""
            if items.isEmpty || marker.isEmpty || !seenMarkers.insert(marker).inserted { break }
        }
        return files
    }

    /// A listing row: `file_id`, `name`, `type` (folder or file), `size`, `updated_at`.
    static func file(_ item: [String: Any]) -> CloudFile? {
        guard let id = item["file_id"] as? String, let name = item["name"] as? String, !name.isEmpty else { return nil }
        let folder = (item["type"] as? String) == "folder"
        let modified = (item["updated_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
        return CloudFile(id: id, name: name, isFolder: folder,
                         size: folder ? 0 : (item["size"] as? NSNumber)?.int64Value ?? 0, modified: modified)
    }

    func stream(_ id: String, name: String) async throws -> URL {
        guard CloudFile.playsOriginal(name) else { throw CloudFilesError.unsupportedFormat((name as NSString).pathExtension) }
        let source = try await link(id, name: name)
        return CloudStreams.register(source, parallel: DriveThreads.aliyun.count) { [self] in try? await link(id, name: name) }
    }

    /// The file's signed download link.
    func link(_ id: String, name: String) async throws -> CloudStreams.Source {
        let answer = try await call("https://api.aliyundrive.com/v2/file/get_download_url",
                                    ["drive_id": try await drive(), "file_id": id])
        guard let address = answer["url"] as? String, let url = URL(string: address) else {
            throw TVError.unsupported(L10n.text("%@ didn't return a link for this file. Try again.", self.name))
        }
        let headers = ["User-Agent": Self.userAgent, "Referer": "https://www.aliyundrive.com/"]
        return CloudStreams.Source(url: url, headers: headers,
                                   length: (answer["size"] as? NSNumber)?.intValue ?? 0, name: name)
    }

    /// Deletes a file or folder (to Aliyun's recycle bin).
    func delete(_ id: String) async throws {
        _ = try await call("https://api.aliyundrive.com/v2/file/trash",
                           ["drive_id": try await drive(), "file_id": id])
    }

    /// The resource drive's id, signing in first when needed.
    private func drive() async throws -> String {
        _ = try await token()
        return driveID
    }

    /// A live access token: the saved refresh token exchanged, a rotated one saved back.
    private func token() async throws -> String {
        let saved = ((try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()).token
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !saved.isEmpty else { throw CloudFilesError.signInRequired(name) }
        if saved != signedIn { signedIn = saved; accessToken = ""; driveID = "" }
        if !accessToken.isEmpty, !driveID.isEmpty { return accessToken }
        var request = URLRequest(url: URL(string: "https://auth.aliyundrive.com/v2/account/token")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["grant_type": "refresh_token", "refresh_token": saved])
        let (data, response) = try await session.data(for: request)
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard let access = answer["access_token"] as? String, !access.isEmpty,
              let drive = (answer["resource_drive_id"] as? String).flatMap({ $0.isEmpty ? nil : $0 })
                ?? (answer["default_drive_id"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) else {
            Diagnostics.shared.record(.warning, "files", "aliyun token status=\((response as? HTTPURLResponse)?.statusCode ?? 0)")
            throw CloudFilesError.signInRequired(name)
        }
        accessToken = access
        driveID = drive
        if let rotated = answer["refresh_token"] as? String, !rotated.isEmpty, rotated != saved {
            signedIn = rotated
            var accounts = (try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()
            if accounts.token == saved { accounts.token = rotated; try? accounts.save() }
        }
        return access
    }

    private func call(_ address: String, _ body: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: address)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + (try await token()), forHTTPHeaderField: "Authorization")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.aliyundrive.com/", forHTTPHeaderField: "Referer")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if (200..<300).contains(status), answer["code"] == nil { return answer }
        let code = answer["code"] as? String ?? ""
        let message = answer["message"] as? String ?? ""
        Diagnostics.shared.record(.warning, "files", "aliyun \(URL(string: address)?.path ?? "") status=\(status) code=\(code) \(message)")
        if status == 401 || code.contains("Token") || code.contains("token") {
            accessToken = ""; driveID = ""
            throw CloudFilesError.signInRequired(name)
        }
        if !message.isEmpty { throw TVError.unsupported(L10n.text("%@ says: %@", name, message)) }
        throw TVError.http(status)
    }
}
