import Foundation

struct IndexSnapshot: Sendable {
    let blocks: [SearchBlock]
    let completedRoots: Int
    let rootCount: Int
    let skipped: Int
    let cacheFailed: Bool
    var count: Int { blocks.reduce(0) { $0 + $1.entries.count } }
}

// All mutation happens on a single utility queue. Unchanged pages share their
// packed Blood arrays with in-flight queries through Swift copy-on-write.
final class DirectoryIndex {
    private struct Page {
        let listing: Listing
        let appsOnly: Bool
        let blocks: [SearchBlock]
    }
    private var completedRoots = 0
    private var pages = [String: Page]()
    private var skipped = Set<String>()
    private var store: IndexStore?
    private var cached = [String: Listing]()
    private var changes = [String: Listing]()
    private var removed = Set<String>()
    private var failed = false
    private var history: History
    private let roots: [(path: String, appsOnly: Bool)]
    private(set) var revision = 0
    private(set) var reads = 0
    var watched: [String] { roots.map(\.path) }
    var snapshot: IndexSnapshot {
        IndexSnapshot(blocks: pages.keys.sorted().flatMap { pages[$0]!.blocks },
                      completedRoots: completedRoots, rootCount: roots.count,
                      skipped: skipped.count, cacheFailed: failed)
    }

    init(roots: [URL], includeApps: Bool, history: History, cache: URL? = nil) {
        self.history = history
        var list: [(String, Bool)] = []
        func add(_ url: URL, _ appsOnly: Bool) {
            let path = url.standardizedFileURL.path
            if !list.contains(where: { $0.0 == path || (!$0.1 && path.hasPrefix($0.0 == "/" ? "/" : $0.0 + "/")) }) {
                list.append((path, appsOnly))
            }
        }
        for url in roots.sorted(by: { $0.path.count < $1.path.count }) { add(url, false) }
        if includeApps { for url in Catalog.applications { add(url, true) } }
        self.roots = list
        if let cache {
            do {
                let db = try IndexStore(at: cache)
                cached = try db.load()
                store = db
            } catch { failed = true }
        }
    }

    // Compare directory identity and nanosecond mtime. A changed directory
    // needs only one non-recursive listing; existing subdirectories keep their pages.
    private func stamp(_ path: String) -> String? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return "\(info.st_dev):\(info.st_ino):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
    }

    private func read(_ path: String, stamp: String) throws -> Listing {
        reads += 1
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .isRegularFileKey]
        let urls = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path, isDirectory: true),
                                                             includingPropertiesForKeys: Array(keys))
        var children: [Listing.Child] = []
        for url in urls {
            let name = url.lastPathComponent
            guard !name.hasPrefix(".") else { continue }
            guard let info = try? url.resourceValues(forKeys: keys) else { skipped.insert(path); continue }
            let kind: Kind
            if url.pathExtension.lowercased() == "app" && (info.isDirectory == true || info.isSymbolicLink == true) {
                kind = .app
            } else if info.isSymbolicLink == true { continue }
            else if info.isDirectory == true && info.isPackage != true {
                if Catalog.ignored.contains(name) || url.path == IndexStore.location.deletingLastPathComponent().path { continue }
                kind = .folder
            } else if info.isRegularFile == true || info.isPackage == true { kind = .file }
            else { continue }
            children.append(.init(name: name, kind: kind))
        }
        return Listing(stamp: stamp, children: children.sorted { $0.name < $1.name })
    }

    private func packed(_ path: String, _ listing: Listing, _ appsOnly: Bool) -> [SearchBlock] {
        var blocks: [SearchBlock] = []
        var block = SearchBlock()
        for child in listing.children where !appsOnly || child.kind == .app {
            let url = URL(fileURLWithPath: (path as NSString).appendingPathComponent(child.name),
                          isDirectory: child.kind != .file)
            block.add(Entry(id: url, kind: child.kind), history: history)
            if block.entries.count == 2048 { blocks.append(block); block = SearchBlock() }
        }
        if !block.entries.isEmpty { blocks.append(block) }
        return blocks
    }

    private func discard(_ path: String) {
        skipped.remove(path)
        guard let old = pages.removeValue(forKey: path) else { return }
        revision += 1
        changes[path] = nil
        removed.insert(path)
        for child in old.listing.children where child.kind == .folder {
            discard((path as NSString).appendingPathComponent(child.name))
        }
    }

    private func visit(_ path: String, appsOnly: Bool, recursive: Bool, force: Bool) {
        let old = pages[path]
        guard let time = stamp(path) else {
            let denied = errno == EACCES || errno == EPERM
            discard(path)
            if denied || roots.contains(where: { $0.path == path && !$0.appsOnly }) { skipped.insert(path) }
            return
        }
        let previous = old?.listing ?? cached[path]
        var listing: Listing
        if !force, !skipped.contains(path), let previous, previous.stamp == time {
            listing = previous
        } else {
            skipped.remove(path)
            do { listing = try read(path, stamp: time) }
            catch { discard(path); skipped.insert(path); return }
        }
        if old == nil || listing != old?.listing {
            let page = Page(listing: listing, appsOnly: appsOnly,
                            blocks: packed(path, listing, appsOnly))
            pages[path] = page
            revision += 1
            if listing != previous { changes[path] = listing }
            if let old {
                let folders = Set(listing.children.filter { $0.kind == .folder }.map(\.name))
                for child in old.listing.children where child.kind == .folder && !folders.contains(child.name) {
                    discard((path as NSString).appendingPathComponent(child.name))
                }
            }
        }
        if recursive || old == nil || listing != old?.listing {
            for child in listing.children where child.kind == .folder {
                let sub = (path as NSString).appendingPathComponent(child.name)
                if roots.contains(where: { $0.path == sub }) { continue }
                if recursive || pages[sub] == nil {
                    visit(sub, appsOnly: appsOnly, recursive: true, force: force && recursive)
                }
            }
        }
    }

    private func commit() {
        do { try store?.save(changed: changes, removed: removed) }
        catch { failed = true; store = nil }
        changes.removeAll()
        removed.removeAll()
    }

    func reconcile(force: Bool = false, progress: ((IndexSnapshot) -> Void)? = nil) {
        completedRoots = 0
        for root in roots.sorted(by: { $0.appsOnly && !$1.appsOnly }) {
            visit(root.path, appsOnly: root.appsOnly, recursive: true, force: force)
            completedRoots += 1
            progress?(snapshot)
        }
        removed.formUnion(cached.keys.filter { pages[$0] == nil })
        cached.removeAll()
        commit()
    }

    func update(directories: Set<String>) {
        for path in directories.sorted() {
            if let page = pages[path] {
                visit(path, appsOnly: page.appsOnly, recursive: false, force: true)
            } else if let root = roots.first(where: { $0.path == path }) {
                visit(path, appsOnly: root.appsOnly, recursive: true, force: true)
            }
        }
        commit()
    }

    func record(_ url: URL) {
        history.record(url)
        history.save()
        let path = url.deletingLastPathComponent().path
        if let page = pages[path] {
            pages[path] = Page(listing: page.listing, appsOnly: page.appsOnly,
                               blocks: packed(path, page.listing, page.appsOnly))
        }
    }
}
