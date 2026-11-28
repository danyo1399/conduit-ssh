import Foundation
import NIOCore
import NIOSSH

/// What the user is asked when a server's host key is not already trusted.
struct HostKeyChallenge: Identifiable {
    enum Kind {
        /// First connection to this host:port.
        case unknown
        /// The host presented a different key than the one saved. Could be a reinstall, or an attack.
        case changed(previousFingerprint: String)
    }

    let id = UUID()
    let host: String
    let port: Int
    let kind: Kind
    let keyType: String
    let fingerprint: String
}

struct HostKeyRejected: LocalizedError {
    var errorDescription: String? { "The server's host key was not accepted." }
}

/// Trust-on-first-use host key checking against `KnownHostsStore`, like OpenSSH's
/// StrictHostKeyChecking=ask.
final class HostKeyVerifier: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let host: String
    private let port: Int
    private let ask: @Sendable (HostKeyChallenge) async -> Bool

    init(host: String, port: Int, ask: @escaping @Sendable (HostKeyChallenge) async -> Bool) {
        self.host = host
        self.port = port
        self.ask = ask
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let presented = String(openSSHPublicKey: hostKey)
        let fingerprint = PrivateKeyParser.fingerprint(ofOpenSSHPublicKey: presented) ?? "unknown"
        let keyType = presented.split(separator: " ").first.map(String.init) ?? "unknown"

        let kind: HostKeyChallenge.Kind
        if let known = KnownHostsStore.shared.hostKey(host: host, port: port) {
            if known == presented {
                validationCompletePromise.succeed(())
                return
            }
            let previous = PrivateKeyParser.fingerprint(ofOpenSSHPublicKey: known) ?? "unknown"
            kind = .changed(previousFingerprint: previous)
        } else {
            kind = .unknown
        }

        let challenge = HostKeyChallenge(
            host: host, port: port, kind: kind, keyType: keyType, fingerprint: fingerprint
        )
        let host = self.host
        let port = self.port
        let ask = self.ask
        Task {
            if await ask(challenge) {
                KnownHostsStore.shared.trust(hostKey: presented, host: host, port: port)
                validationCompletePromise.succeed(())
            } else {
                validationCompletePromise.fail(HostKeyRejected())
            }
        }
    }
}
