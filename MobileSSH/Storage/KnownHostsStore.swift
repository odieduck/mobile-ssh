import Foundation
import CryptoKit
import NIOSSH

enum KnownHostsStore {
    private static let defaultsKey = "knownHosts"
    private static let lock = NSLock()

    /// OpenSSH-style SHA256 fingerprint (`SHA256:<base64, unpadded>`).
    static func fingerprint(_ hostKey: NIOSSHPublicKey) -> String {
        let openSSH = String(openSSHPublicKey: hostKey)
        let parts = openSSH.split(separator: " ")
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else {
            return "SHA256:unknown"
        }
        let digest = SHA256.hash(data: blob)
        let b64 = Data(digest).base64EncodedString()
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
        return "SHA256:\(b64)"
    }

    static func knownFingerprint(for identity: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let dict = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String]
        return dict?[identity]
    }

    static func save(fingerprint: String, for identity: String) {
        lock.lock()
        defer { lock.unlock() }
        var dict = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String]) ?? [:]
        dict[identity] = fingerprint
        UserDefaults.standard.set(dict, forKey: defaultsKey)
    }

    static func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }

    static var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String])?.count ?? 0
    }
}
