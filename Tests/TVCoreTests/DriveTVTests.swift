import Foundation
import Testing
@testable import TVCore

/// The TV-app interface both drives share (Yingxia's QuarkTV route): signed requests,
/// token-rejection detection, and old saves still loading.
@Test func driveTVRequestIsSigned() {
    let client = DriveTV.client(.uc)
    let request = DriveTV.request(client, path: "/file",
                                  query: [("method", "download"), ("fid", "abc")],
                                  accessToken: "tok", deviceID: "dev1")
    let url = request.url!.absoluteString
    #expect(url.hasPrefix("https://open-api-drive.uc.cn/file?"))
    #expect(url.contains("access_token=tok"))
    #expect(url.contains("device_id=dev1"))
    #expect(url.contains("activity_rect=%7B%7D"))
    #expect(url.contains("method=download"))
    let stamp = request.value(forHTTPHeaderField: "x-pan-tm")!
    #expect(url.contains("req_id=\(DriveTV.requestID(deviceID: "dev1", time: stamp))"))
    #expect(request.value(forHTTPHeaderField: "x-pan-client-id") == client.clientID)
    #expect((request.value(forHTTPHeaderField: "x-pan-token") ?? "").count == 64)
    let quark = DriveTV.request(DriveTV.client(.quark), path: "/oauth/authorize", query: [],
                                accessToken: "", deviceID: "dev2")
    #expect(quark.url!.absoluteString.hasPrefix("https://open-api-drive.quark.cn/oauth/authorize?"))
}

@Test func driveTVFailureAndTokenRejection() {
    #expect(DriveTV.failure(["status": 0], status: 200) == nil)
    #expect(DriveTV.failure(["errno": 11003, "error_info": "用户未确认授权"], status: 200)?.errno == 11003)
    #expect(DriveTV.failure([:], status: 400)?.errno == 400)
    #expect(DriveTV.tokenRejected(["errno": 10001]))
    #expect(DriveTV.tokenRejected(["errno": 11001]))
    #expect(DriveTV.tokenRejected(["error_info": "access token invalid"]))
    #expect(!DriveTV.tokenRejected(["errno": 11003]))
}

@Test func driveTVOldSavesStillLoad() throws {
    // A save from before quarkTv / expires existed.
    let old = try JSONDecoder().decode(CloudDriveAccounts.self, from: Data(
        #"{"quarkCookie":"","ucCookie":"","ucToken":"","token":"","ucTv":{"refreshToken":"r","deviceID":"d"}}"#.utf8))
    #expect(old.quarkTv == nil)
    #expect(old.ucTv?.refreshToken == "r")
    #expect(old.ucTv?.expires == nil)
    var accounts = CloudDriveAccounts()
    accounts.quarkTv = UcTvAccount(refreshToken: "qr", accessToken: "qa", deviceID: "qd",
                                   expires: Date(timeIntervalSince1970: 1_800_000_000))
    let round = try JSONDecoder().decode(CloudDriveAccounts.self, from: JSONEncoder().encode(accounts))
    #expect(round.quarkTv == accounts.quarkTv)
    // Backup merge carries the Quark TV sign-in too.
    var restored = CloudDriveAccounts()
    let merged = restored.merge(from: accounts)
    #expect(merged)
    #expect(restored.quarkTv == accounts.quarkTv)
}
