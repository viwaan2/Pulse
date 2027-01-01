import Foundation
import CryptoKit

enum Kind: UInt8, Codable, Sendable {
    case app = 1, file, folder

    var label: String {
        switch self {
        case .app: return "Application"
        case .file: return "File"
        case .folder: return "Folder"
        }
    }
}

struct Entry: Identifiable, Sendable {
    let id: URL
    let kind: Kind
    var name: String {
        (kind == .app ? id.deletingPathExtension() : id).lastPathComponent
    }
    var parent: String { (id.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath }
}

private let searchLocale = Locale(identifier: "en_US_POSIX")
private func normalized(_ text: String) -> String {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: searchLocale)
        .precomposedStringWithCanonicalMapping
        .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}

struct Query: Sendable {
    let kind: UInt8
    let key: [UInt32]

    init(_ input: String) {
        var text = normalized(input)
        var scope: UInt8 = 0
        for (prefix, category) in [("app:", Kind.app), ("file:", .file), ("folder:", .folder)] {
            if text.hasPrefix(prefix) {
                scope = category.rawValue
                text = String(text.dropFirst(prefix.count).drop(while: { $0.isWhitespace }))
                break
            }
        }
        kind = scope
        key = text.unicodeScalars.map(\.value)
    }
}

// Only successful launches count. Keep a bounded local history of path
// digests and counts, never queries, file contents or a list of raw paths.
struct History: Codable, Sendable {
    private var recent: [String] = []
    private var counts: [String: Int] = [:]
    private static let storage = "Pulse.history.v1"
    private func digest(_ url: URL) -> String {
        Data(SHA256.hash(data: Data(url.path.utf8))).base64EncodedString()
    }
    static func load() -> History {
        guard let data = UserDefaults.standard.data(forKey: storage),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return History() }
        return value
    }
    mutating func record(_ url: URL) {
        let id = digest(url)
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
        counts[id] = min(10, counts[id, default: 0] + 1)
        if recent.count > 128 { counts.removeValue(forKey: recent.removeLast()) }
    }
    func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.storage)
    }
    func boost(_ url: URL) -> UInt64 {
        guard !recent.isEmpty else { return 0 }
        let id = digest(url)
        guard let count = counts[id], let position = recent.firstIndex(of: id) else { return 0 }
        return UInt64(15 * count + max(0, 100 - 5 * position))
    }
}

struct Hit: Sendable {
    let entry: Entry
    let score: UInt64
}

enum SearchError: Error { case ranker(Int32) }

// One native call per block. Neither the query nor the names have to be
// converted again for every comparison. Each block returns at most 7 hits.
struct SearchBlock: Sendable {
    private(set) var entries: [Entry] = []
    private var names: [UInt32] = []
    private var offsets: [UInt64] = [0]
    private var kinds: [UInt8] = []
    private var boosts: [UInt64] = []

    mutating func add(_ entry: Entry, history: History) {
        entries.append(entry)
        names.append(contentsOf: normalized(entry.name).unicodeScalars.map(\.value))
        offsets.append(UInt64(names.count))
        kinds.append(entry.kind.rawValue)
        boosts.append(history.boost(entry.id))
    }

    func best(_ query: Query) throws -> [Hit] {
        if query.key.isEmpty || entries.isEmpty { return [] }
        var ids = [UInt64](repeating: 0, count: 7)
        var scores = [UInt64](repeating: 0, count: 7)
        let count = pulse_rank(query.key, query.key.count, names, names.count,
                               offsets, offsets.count, kinds, kinds.count, boosts, boosts.count,
                               query.kind, &ids, 7, &scores, 7)
        let error = blood_last_trap_code()
        guard error == 0 else { throw SearchError.ranker(error) }
        return (0..<Int(count)).map { Hit(entry: entries[Int(ids[$0])], score: scores[$0]) }
    }
}

func search(_ query: Query, in blocks: [SearchBlock]) throws -> [Entry] {
    if query.key.isEmpty { return [] }
    var best: [Hit] = []
    for block in blocks {
        try Task.checkCancellation()
        best += try block.best(query)
        best.sort { $0.score > $1.score }
        if best.count > 7 { best.removeLast(best.count - 7) }
    }
    return best.map(\.entry)
}

enum Catalog {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static var defaults: [URL] {
        let fm = FileManager.default
        let folders: [FileManager.SearchPathDirectory] = [.desktopDirectory, .documentDirectory,
            .downloadsDirectory, .picturesDirectory, .musicDirectory, .moviesDirectory]
        let standard = folders.compactMap { fm.urls(for: $0, in: .userDomainMask).first }
        let projects = ["Developer", "Projects"].map { home.appendingPathComponent($0, isDirectory: true) }
        return standard + projects.filter { fm.fileExists(atPath: $0.path) }
    }
    static let applications = FileManager.default.urls(for: .applicationDirectory,
        in: [.localDomainMask, .systemDomainMask, .userDomainMask])
    static let ignored = Set(["node_modules", "__pycache__", "DerivedData"])


    static func scan(roots: [URL], includeApps: Bool, history: History, emit: (SearchBlock) -> Void) -> Int {
        let index = DirectoryIndex(roots: roots, includeApps: includeApps, history: history)
        index.reconcile()
        let state = index.snapshot
        state.blocks.forEach(emit)
        return state.skipped
    }
}
