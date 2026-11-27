import Foundation

/// One entry in a remote directory listing.
struct RemoteFile: Identifiable, Hashable {
    enum Kind: Hashable {
        case directory, file, symlink, other
    }

    var id: String { path }
    let name: String
    let path: String
    let kind: Kind
    let size: UInt64?
    let modified: Date?
    let permissions: UInt32?
    let owner: String?

    var isDirectory: Bool { kind == .directory }

    /// `ls -l` style permission string, e.g. "drwxr-xr-x".
    var permissionString: String {
        guard let permissions else { return "" }
        let type: Character
        switch kind {
        case .directory: type = "d"
        case .symlink: type = "l"
        case .file: type = "-"
        case .other: type = "?"
        }
        let chars: [Character] = ["r", "w", "x"]
        var result = String(type)
        for shift in stride(from: 8, through: 0, by: -1) {
            let set = permissions & (1 << UInt32(shift)) != 0
            result.append(set ? chars[(8 - shift) % 3] : "-")
        }
        return result
    }

    var sizeDescription: String {
        guard kind != .directory, let size else { return "--" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file)
    }

    // Values used by Table column sorting.
    var sortSize: UInt64 { kind == .directory ? 0 : (size ?? 0) }
    var sortDate: Date { modified ?? .distantPast }
    var sortKind: Int { kind == .directory ? 0 : 1 }
}

enum RemotePath {
    static func join(_ base: String, _ name: String) -> String {
        if base.isEmpty { return name }
        if base.hasSuffix("/") { return base + name }
        return base + "/" + name
    }

    static func parent(of path: String) -> String {
        guard path != "/" else { return "/" }
        var trimmed = path
        while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let slash = trimmed.lastIndex(of: "/") else { return "/" }
        let parent = String(trimmed[..<slash])
        return parent.isEmpty ? "/" : parent
    }

    static func lastComponent(of path: String) -> String {
        var trimmed = path
        while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed.split(separator: "/").last.map(String.init) ?? trimmed
    }

    /// Path prefixes for a breadcrumb bar: "/a/b" -> ["/", "/a", "/a/b"].
    static func breadcrumbs(for path: String) -> [(name: String, path: String)] {
        var result: [(name: String, path: String)] = [(name: "/", path: "/")]
        var current = ""
        for part in path.split(separator: "/") {
            current += "/" + part
            result.append((name: String(part), path: current))
        }
        return result
    }
}
