import Foundation
import CryptoKit

// Urus pasangan kunci SSH Ed25519. Simpan seed (32 bytes) dalam Keychain.
enum SSHKeyManager {
    static let publicKeyType = "ssh-ed25519"

    // Jana kunci baru dan simpan seed dalam Keychain. Pulang kunci awam OpenSSH.
    static func generate() throws -> String {
        let key = Curve25519.Signing.PrivateKey()
        let seed = key.rawRepresentation
        try KeychainService.save(seed, for: .privateKeySeed)
        return openSSHPublicKey(from: key.publicKey.rawRepresentation)
    }

    // Baca seed dari Keychain dan bina semula kunci peribadi.
    static func loadPrivateKey() -> Curve25519.Signing.PrivateKey? {
        guard let seed = KeychainService.load(.privateKeySeed) else { return nil }
        guard seed.count == 32 else { return nil }
        return try? Curve25519.Signing.PrivateKey(rawRepresentation: seed)
    }

    static func hasKey() -> Bool {
        KeychainService.load(.privateKeySeed) != nil
    }

    static func publicKeyString() -> String? {
        guard let privateKey = loadPrivateKey() else { return nil }
        return openSSHPublicKey(from: privateKey.publicKey.rawRepresentation)
    }

    // Format kunci awam mengikut spesifikasi OpenSSH.
    static func openSSHPublicKey(from publicKeyBytes: Data) -> String {
        // Format blob: string "ssh-ed25519" + string (32 bytes raw key).
        var blob = Data()
        appendSSHString(&blob, "ssh-ed25519")
        appendSSHString(&blob, publicKeyBytes)
        let base64 = blob.base64EncodedString()
        return "ssh-ed25519 \(base64) filesync@iphone"
    }

    private static func appendSSHString(_ data: inout Data, _ string: String) {
        let bytes = Data(string.utf8)
        appendUInt32(&data, UInt32(bytes.count))
        data.append(bytes)
    }

    private static func appendSSHString(_ data: inout Data, _ bytes: Data) {
        appendUInt32(&data, UInt32(bytes.count))
        data.append(bytes)
    }

    private static func appendUInt32(_ data: inout Data, _ value: UInt32) {
        var v = value.bigEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }
}
