import Foundation

/// Trusted server host keys, keyed by "host:port", in OpenSSH public key format.
/// This is the app's own known_hosts; the sandbox cannot read ~/.ssh/known_hosts.
final class KnownHostsStore: @unchecked Sendable {
    static let shared = KnownHostsStore()

    struct Entry: Codable, Hashable {
        var hostKey: String
        var addedAt: Date
    }

    private let fileName = "known_hosts.json"
    private let lock = NSLock()
    private var entries: [String: Entry]

    private init() {
        entries = AppStorageLocation.load([String: Entry].self, from: fileName) ?? [:]
    }

    static func identifier(host: String, port: Int) -> String {
        "\(host.lowercased()):\(port)"
    }

    func hostKey(host: String, port: Int) -> String? {
        lock.lock(); defer { lock.unlock() }
        return entries[Self.identifier(host: host, port: port)]?.hostKey
    }

    func trust(hostKey: String, host: String, port: Int) {
        lock.lock()
        entries[Self.identifier(host: host, port: port)] = Entry(hostKey: hostKey, addedAt: Date())
        let snapshot = entries
        lock.unlock()
        AppStorageLocation.save(snapshot, to: fileName)
    }

    func forget(host: String, port: Int) {
        lock.lock()
        entries.removeValue(forKey: Self.identifier(host: host, port: port))
        let snapshot = entries
        lock.unlock()
        AppStorageLocation.save(snapshot, to: fileName)
    }

    struct Row: Identifiable, Hashable {
        let id: String
        let entry: Entry
    }

    var all: [Row] {
        lock.lock(); defer { lock.unlock() }
        return entries.map { Row(id: $0.key, entry: $0.value) }.sorted { $0.id < $1.id }
    }

    func forget(id: String) {
        lock.lock()
        entries.removeValue(forKey: id)
        let snapshot = entries
        lock.unlock()
        AppStorageLocation.save(snapshot, to: fileName)
    }
}
