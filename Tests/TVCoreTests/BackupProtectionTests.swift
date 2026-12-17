import Foundation
import Testing
@testable import TVCore

/// #T602: every account here is made up; no real cookie, token or password ever enters a test.
private func fakeBackup() -> SubscriptionBackup {
    var backup = SubscriptionBackup()
    backup.platform = "tvos"
    backup.subscriptions = [SubscriptionBackup.Entry(address: "https://fake.example/list.json", name: "Fake", enabled: true, rank: 0)]
    backup.importedFiles = ["fake.txt": "FakeChannel,http://fake.example/stream"]
    var accounts = CloudDriveAccounts()
    accounts.quarkCookie = "FAKE-COOKIE-NOT-REAL"
    backup.cloudDriveAccounts = accounts
    return backup
}

@Test func encryptedBackupRoundTripsWithTheRightPassword() throws {
    let data = try BackupProtection.encrypt(fakeBackup(), password: "fake-pass-1")
    let text = String(decoding: data, as: UTF8.self)
    #expect(BackupProtection.isProtected(text))
    // The ciphertext never contains a sign-in or a subscription address in the clear.
    #expect(!text.contains("FAKE-COOKIE-NOT-REAL"))
    #expect(!text.contains("fake.example"))
    // A locked file is not mistaken for a plaintext backup.
    #expect(SubscriptionBackup.decode(text) == nil)
    let opened = BackupProtection.decrypt(text, password: "fake-pass-1")
    #expect(opened?.subscriptions.first?.address == "https://fake.example/list.json")
    #expect(opened?.cloudDriveAccounts?.quarkCookie == "FAKE-COOKIE-NOT-REAL")
    #expect(opened?.importedFiles["fake.txt"] == "FakeChannel,http://fake.example/stream")
}

@Test func wrongPasswordAndTamperingBothFailClosed() throws {
    let text = String(decoding: try BackupProtection.encrypt(fakeBackup(), password: "fake-pass-1"), as: UTF8.self)
    #expect(BackupProtection.decrypt(text, password: "fake-pass-2") == nil)
    #expect(BackupProtection.decrypt(text, password: "") == nil)
    // Change an authenticated byte, not a Base64 padding bit or unrelated envelope text.
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    var envelope = try decoder.decode(BackupProtection.Envelope.self, from: Data(text.utf8))
    var ciphertext = try #require(Data(base64Encoded: envelope.protection.ciphertext))
    try #require(!ciphertext.isEmpty)
    ciphertext[ciphertext.startIndex] ^= 1
    envelope.protection.ciphertext = ciphertext.base64EncodedString()
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let tampered = String(decoding: try encoder.encode(envelope), as: UTF8.self)
    #expect(BackupProtection.isProtected(tampered))
    #expect(BackupProtection.decrypt(tampered, password: "fake-pass-1") == nil)
    // A plaintext v1 file is not an envelope and never opens through the password path.
    let plain = String(decoding: try fakeBackup().encoded(), as: UTF8.self)
    #expect(!BackupProtection.isProtected(plain))
    #expect(BackupProtection.decrypt(plain, password: "fake-pass-1") == nil)
    #expect(SubscriptionBackup.decode(plain) != nil)
}

@Test func twoExportsOfTheSameBackupDiffer() throws {
    let first = try BackupProtection.encrypt(fakeBackup(), password: "fake-pass-1")
    let second = try BackupProtection.encrypt(fakeBackup(), password: "fake-pass-1")
    // Random salt and nonce per file: identical inputs never give identical files.
    #expect(first != second)
}

@Test func passwordFloorIsSixCharacters() {
    #expect(!BackupProtection.acceptable("12345"))
    #expect(BackupProtection.acceptable("123456"))
}
