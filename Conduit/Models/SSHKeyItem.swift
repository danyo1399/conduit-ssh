import Foundation

/// Metadata for a private key kept in the Keychain. The key material and any
/// passphrase are stored as separate Keychain items keyed by `id`.
struct SSHKeyItem: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    /// Human readable algorithm, e.g. "ED25519".
    var algorithm: String
    /// OpenSSH one-line public key ("ssh-ed25519 AAAA… comment"), for copying to servers.
    var publicKey: String
    /// SHA256 fingerprint in OpenSSH format ("SHA256:…").
    var fingerprint: String
    var hasPassphrase: Bool
    var createdAt = Date()
}
