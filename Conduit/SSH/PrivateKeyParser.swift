import Foundation
import Crypto
import NIOSSH
import Citadel

/// A private key that has been parsed (and decrypted, if needed).
struct ParsedPrivateKey {
    let algorithm: String
    /// OpenSSH one-line public key.
    let publicKey: String
    let fingerprint: String
    /// Builds a Citadel auth method for a given username.
    let authenticationMethod: (_ username: String) -> SSHAuthenticationMethod
}

enum PrivateKeyParser {
    enum ParseError: LocalizedError {
        case passphraseRequired
        case wrongPassphrase
        case unsupported(String)
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .passphraseRequired:
                return "This key is encrypted. Enter its passphrase."
            case .wrongPassphrase:
                return "The passphrase is incorrect, or the key file is damaged."
            case .unsupported(let message), .invalid(let message):
                return message
            }
        }
    }

    /// Supported inputs:
    /// - OpenSSH format (`BEGIN OPENSSH PRIVATE KEY`) Ed25519 and RSA keys, unencrypted or
    ///   encrypted with the ssh-keygen defaults (bcrypt + aes256-ctr / aes128-ctr).
    /// - PEM / PKCS#8 ECDSA keys (P-256, P-384, P-521), unencrypted.
    static func parse(_ text: String, passphrase: String?) throws -> ParsedPrivateKey {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----") {
            return try parseOpenSSH(trimmed, passphrase: passphrase)
        }

        if trimmed.contains("Proc-Type: 4,ENCRYPTED") || trimmed.contains("BEGIN ENCRYPTED PRIVATE KEY") {
            throw ParseError.unsupported(
                "Encrypted PEM keys are not supported. Convert the key to OpenSSH format with:\n"
                + "ssh-keygen -p -f <keyfile>"
            )
        }

        if trimmed.contains("BEGIN EC PRIVATE KEY") || trimmed.contains("BEGIN PRIVATE KEY") {
            if let key = try? P256.Signing.PrivateKey(pemRepresentation: trimmed) {
                return make(algorithm: "ECDSA P-256", nioKey: NIOSSHPrivateKey(p256Key: key)) {
                    .p256(username: $0, privateKey: key)
                }
            }
            if let key = try? P384.Signing.PrivateKey(pemRepresentation: trimmed) {
                return make(algorithm: "ECDSA P-384", nioKey: NIOSSHPrivateKey(p384Key: key)) {
                    .p384(username: $0, privateKey: key)
                }
            }
            if let key = try? P521.Signing.PrivateKey(pemRepresentation: trimmed) {
                return make(algorithm: "ECDSA P-521", nioKey: NIOSSHPrivateKey(p521Key: key)) {
                    .p521(username: $0, privateKey: key)
                }
            }
            throw ParseError.unsupported("Only ECDSA keys are supported in PEM format.")
        }

        if trimmed.contains("BEGIN RSA PRIVATE KEY") {
            throw ParseError.unsupported(
                "Legacy PEM RSA keys are not supported. Convert the key to OpenSSH format with:\n"
                + "ssh-keygen -p -f <keyfile>"
            )
        }

        throw ParseError.invalid("This does not look like a private key. Paste the contents of the private key file (not the .pub file).")
    }

    private static func parseOpenSSH(_ text: String, passphrase: String?) throws -> ParsedPrivateKey {
        let encrypted = isEncryptedOpenSSHKey(text)
        if encrypted && (passphrase ?? "").isEmpty {
            throw ParseError.passphraseRequired
        }
        let decryptionKey = encrypted ? passphrase.map { Data($0.utf8) } : nil

        let type: SSHKeyType
        do {
            type = try SSHKeyDetection.detectPrivateKeyType(from: text)
        } catch {
            throw ParseError.invalid("Could not read the key: \(error.localizedDescription)")
        }

        do {
            switch type {
            case .ed25519:
                let key = try Curve25519.Signing.PrivateKey(sshEd25519: text, decryptionKey: decryptionKey)
                return make(algorithm: "ED25519", nioKey: NIOSSHPrivateKey(ed25519Key: key)) {
                    .ed25519(username: $0, privateKey: key)
                }
            case .rsa:
                let key = try Insecure.RSA.PrivateKey(sshRsa: text, decryptionKey: decryptionKey)
                return make(algorithm: "RSA", nioKey: NIOSSHPrivateKey(custom: key)) {
                    .rsa(username: $0, privateKey: key)
                }
            default:
                throw ParseError.unsupported(
                    "\(type.description) keys in OpenSSH format are not supported yet. Use an Ed25519 key, "
                    + "or export the ECDSA key as PEM with: ssh-keygen -p -m PEM -f <keyfile>"
                )
            }
        } catch let error as ParseError {
            throw error
        } catch {
            if encrypted { throw ParseError.wrongPassphrase }
            throw ParseError.invalid("Could not read the key: \(error)")
        }
    }

    /// Reads the cipher name from the openssh-key-v1 header.
    static func isEncryptedOpenSSHKey(_ text: String) -> Bool {
        let body = text
            .replacingOccurrences(of: "-----BEGIN OPENSSH PRIVATE KEY-----", with: "")
            .replacingOccurrences(of: "-----END OPENSSH PRIVATE KEY-----", with: "")
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
        guard let data = Data(base64Encoded: body) else { return false }
        let magic = Array("openssh-key-v1".utf8) + [0]
        let bytes = [UInt8](data)
        guard bytes.count > magic.count + 4, Array(bytes[0..<magic.count]) == magic else { return false }
        var offset = magic.count
        let length = bytes[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
        offset += 4
        guard length > 0, bytes.count >= offset + length else { return false }
        let cipher = String(decoding: bytes[offset..<offset + length], as: UTF8.self)
        return cipher != "none"
    }

    private static func make(
        algorithm: String,
        nioKey: NIOSSHPrivateKey,
        auth: @escaping (String) -> SSHAuthenticationMethod
    ) -> ParsedPrivateKey {
        let publicKey = String(openSSHPublicKey: nioKey.publicKey)
        return ParsedPrivateKey(
            algorithm: algorithm,
            publicKey: publicKey,
            fingerprint: fingerprint(ofOpenSSHPublicKey: publicKey) ?? "",
            authenticationMethod: auth
        )
    }

    /// OpenSSH style SHA256 fingerprint of a "type base64 [comment]" public key.
    static func fingerprint(ofOpenSSHPublicKey key: String) -> String? {
        let parts = key.split(separator: " ")
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { return nil }
        let digest = SHA256.hash(data: blob)
        let base64 = Data(digest).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
        return "SHA256:" + base64
    }

    /// A new unencrypted Ed25519 key in OpenSSH format.
    static func generateEd25519(comment: String) -> String {
        Curve25519.Signing.PrivateKey().makeSSHRepresentation(comment: comment)
    }
}
