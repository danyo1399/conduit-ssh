import Foundation
import NIOCore
import NIOPosix
import Citadel

/// Turns library errors into messages that make sense in the UI.
enum ErrorDescription {
    static func describe(_ error: Error) -> String {
        switch error {
        case is AuthenticationFailed:
            return "Authentication failed. Check the username, password or key."
        case let error as SSHClientError:
            switch error {
            case .allAuthenticationOptionsFailed:
                return "Authentication failed. Check the username, password or key."
            case .unsupportedPasswordAuthentication:
                return "The server does not accept password authentication."
            case .unsupportedPrivateKeyAuthentication:
                return "The server does not accept public key authentication."
            case .unsupportedHostBasedAuthentication:
                return "The server requires host based authentication, which is not supported."
            case .channelCreationFailed:
                return "The server refused to open a channel."
            }
        case let error as SFTPError:
            switch error {
            case .errorStatus(let status):
                return status.message.isEmpty ? "SFTP error: \(status.errorCode)" : status.message
            case .connectionClosed:
                return "The SFTP connection was closed."
            case .unsupportedVersion:
                return "The server's SFTP version is not supported."
            default:
                return "SFTP error: \(error)"
            }
        case let error as NIOConnectionError:
            if let dnsError = error.dnsAAAAError ?? error.dnsAError {
                return "Could not resolve host: \(dnsError)"
            }
            if let first = error.connectionErrors.first {
                return "Could not connect to \(error.host):\(error.port): \(describe(first.error))"
            }
            return "Could not connect to \(error.host):\(error.port)."
        case let error as IOError:
            return error.description
        case let error as ChannelError:
            if case .connectTimeout = error {
                return "The connection timed out."
            }
            return "Connection error: \(error)"
        case let error as LocalizedError where error.errorDescription != nil:
            return error.errorDescription!
        default:
            let text = String(describing: error)
            return text.isEmpty ? error.localizedDescription : text
        }
    }
}
