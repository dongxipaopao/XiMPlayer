import Foundation

/// A drive signed in as its TV app (`DriveTV`): tokens bound to the device id the
/// sign-in code was asked for with. Kept under its UC name; Quark's TV sign-in is
/// the same shape (`CloudDriveAccounts.quarkTv`).
public struct UcTvAccount: Codable, Sendable, Equatable {
    public var refreshToken: String
    public var accessToken: String?
    public var deviceID: String
    /// When `accessToken` runs out; nil when the drive didn't say (older saves omit it).
    public var expires: Date?
    public init(refreshToken: String, accessToken: String? = nil, deviceID: String, expires: Date? = nil) {
        self.refreshToken = refreshToken; self.accessToken = accessToken
        self.deviceID = deviceID; self.expires = expires
    }
}

/// UC's TV token, the second UC sign-in — now the UC half of `DriveTV` (the TV-app
/// interface upstream Yingxia uses for Quark and UC originals). This wrapper keeps
/// the entry points the accounts page and plugins already call.
public enum UcTvToken {
    public typealias Session = DriveTV.Session
    public typealias Poll = DriveTV.Poll

    public static var isSaved: Bool { DriveTV.isSignedIn(.uc) }
    public static func account() -> UcTvAccount? { DriveTV.savedAccount(.uc) }
    public static func start() async throws -> Session { try await DriveTV.uc.start() }
    public static func poll(_ session: Session) async throws -> Poll { try await DriveTV.uc.poll(session) }

    /// The original link for a file in the viewer's own UC drive, through the TV
    /// app's API: no membership needed. Nil when no TV token is saved.
    public static func download(_ fid: String, name: String, expectedSize: Int64 = 0) async throws -> CloudStreams.Source? {
        try await DriveTV.uc.original(fid, name: name, expectedSize: expectedSize)
    }
}
