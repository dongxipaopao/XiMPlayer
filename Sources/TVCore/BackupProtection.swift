import CommonCrypto
import CryptoKit
import Foundation

/// The backup password envelope (#T602, 打包前闸门): a backup that carries sign-ins never travels or rests as
/// plaintext. Export encrypts the whole file with a backup password the user sets (PBKDF2-SHA256, 250k rounds,
/// AES-256-GCM, random salt and nonce per file), so the tvOS local-HTTP hop only ever serves ciphertext and the
/// phone page / share sheet / Files copy are equally safe. Restore asks for the password. Nothing here is
/// logged. v1 plaintext backups still decode through SubscriptionBackup.decode for reading only; new exports
/// are always encrypted.
public enum BackupProtection {
    /// The envelope as it sits in the file: metadata in the clear, every secret inside `ciphertext`.
    public struct Envelope: Codable, Sendable {
        public struct Protection: Codable, Sendable {
            public var kdf = "pbkdf2-sha256"
            public var rounds = 250_000
            public var salt: String
            public var cipher = "aes-256-gcm"
            public var nonce: String
            public var ciphertext: String
        }
        public var app = "XiMPlayer"
        public var kind = "subscriptions-backup"
        public var version = 2
        public var created = Date()
        public var platform = ""
        public var protection: Protection
    }

    /// True when the text is a locked backup envelope (vs a v1 plaintext file, vs not a backup at all).
    public static func isProtected(_ text: String) -> Bool {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["app"] as? String).map(SubscriptionBackup.acceptedApps.contains) == true, object["kind"] as? String == "subscriptions-backup" else { return false }
        return object["protection"] is [String: Any]
    }

    /// The floor the screens enforce before they even call encrypt: six characters, on any keyboard.
    public static func acceptable(_ password: String) -> Bool {
        password.count >= 6
    }

    /// The one thing that can fail besides encoding: the KDF refusing valid input (practically unreachable).
    public enum BackupProtectionError: Error { case keyDerivationFailed }

    /// Encrypts an encoded backup with the user's password. The password never leaves the call.
    public static func encrypt(_ backup: SubscriptionBackup, password: String) throws -> Data {
        let plain = try backup.encoded()
        let salt = Data((0 ..< 16).map { _ in UInt8.random(in: .min ... .max) })
        let rounds = 250_000
        guard let key = key(password: password, salt: salt, rounds: rounds) else { throw BackupProtectionError.keyDerivationFailed }
        let nonce = AES.GCM.Nonce()
        let sealed = try AES.GCM.seal(plain, using: key, nonce: nonce)
        var envelope = Envelope(protection: .init(salt: salt.base64EncodedString(),
                                                  nonce: Data(nonce).base64EncodedString(),
                                                  ciphertext: (sealed.ciphertext + sealed.tag).base64EncodedString()))
        envelope.platform = backup.platform
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(envelope)
    }

    /// Opens an envelope with the password. Nil on a wrong password, a damaged file, or a file that is not an
    /// envelope at all (a v1 plaintext backup decodes through SubscriptionBackup.decode instead).
    public static func decrypt(_ text: String, password: String) -> SubscriptionBackup? {
        guard let data = text.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let envelope = try? decoder.decode(Envelope.self, from: data),
              SubscriptionBackup.acceptedApps.contains(envelope.app), envelope.kind == "subscriptions-backup",
              envelope.protection.kdf == "pbkdf2-sha256", envelope.protection.cipher == "aes-256-gcm",
              let salt = Data(base64Encoded: envelope.protection.salt),
              let nonceData = Data(base64Encoded: envelope.protection.nonce),
              let combined = Data(base64Encoded: envelope.protection.ciphertext), combined.count > 16,
              let key = key(password: password, salt: salt, rounds: envelope.protection.rounds),
              let nonce = try? AES.GCM.Nonce(data: nonceData) else { return nil }
        let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: Data(combined.dropLast(16)), tag: Data(combined.suffix(16)))
        guard let box, let plain = try? AES.GCM.open(box, using: key) else { return nil }
        return SubscriptionBackup.decode(String(decoding: plain, as: UTF8.self))
    }

    /// PBKDF2-HMAC-SHA256 through CommonCrypto (CryptoKit has no password KDF). Nil only on a parameter error.
    private static func key(password: String, salt: Data, rounds: Int) -> SymmetricKey? {
        var derived = Data(repeating: 0, count: 32)
        let status: Int32 = derived.withUnsafeMutableBytes { derivedBytes in
            password.withCString { passwordBytes in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         passwordBytes, strlen(passwordBytes),
                                         saltBytes.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(rounds),
                                         derivedBytes.baseAddress, derivedBytes.count)
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        let key = SymmetricKey(data: derived)
        derived.resetBytes(in: derived.indices)
        return key
    }
}
