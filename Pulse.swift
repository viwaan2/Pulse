import SwiftUI
import AppKit

@MainActor
final class SearchModel: ObservableObject {
    @Published var query = "" { didSet { selection = 0; hits = []; update() } }
    @Published var selection = 0
    @Published private(set) var hits: [Entry] = []
    @Published private(set) var indexing = false
    @Published private(set) var searching = false
    @Published private(set) var total = 0
    @Published private(set) var skipped = 0
    @Published var message = ""
    @Published private(set) var indexNote = ""
    @Published var shortcutUnavailable = false
    var dismiss: () -> Void = {}
    @Published private(set) var completedRoots = 0
    @Published private(set) var rootCount = 0
    private var roots: [URL]
    private let includeApps: Bool
    private let cache: URL?
    private let watch: Bool
    private var session: IndexSession?
    private var generation = 0
    private var blocks: [SearchBlock] = []
    private var searchTask: Task<Void, Never>?

    init(roots: [URL] = Catalog.defaults, includeApps: Bool = true, cache: URL? = nil, watch: Bool = false) {
        self.roots = roots
        self.includeApps = includeApps
        self.cache = cache
        self.watch = watch
    }

    func start(folders: SearchFolders? = nil) {
        stop()
        if let folders { roots = folders.urls }
        blocks = []
        hits = []
        selection = 0
        searching = false
        total = 0
        skipped = 0
        completedRoots = 0
        rootCount = roots.count + (includeApps ? Catalog.applications.count : 0)
        indexing = true
        let token = generation
        let worker = IndexSession(watch: watch) { [weak self] state, busy, polling in
            DispatchQueue.main.async { [weak self] in
                guard let self, token == self.generation else { return }
                self.completedRoots = state.completedRoots
                self.rootCount = state.rootCount
                self.blocks = state.blocks
                self.total = state.count
                self.skipped = state.skipped
                self.indexing = busy
                self.indexNote = [state.cacheFailed ? "Memory only" : "", polling ? "Polling" : ""]
                    .filter { !$0.isEmpty }.joined(separator: " · ")
                self.update()
            }
        }
        session = worker
        worker.start(roots: roots, includeApps: includeApps, cache: cache)
    }

    func stop() {
        generation += 1
        session?.stop()
        session = nil
        searchTask?.cancel()
    }

    func refresh() {
        guard let session else { start(); return }
        indexing = true
        session.refresh()
    }

    func update() {
        searchTask?.cancel()
        message = ""
        let input = Query(query)
        guard !input.key.isEmpty, !blocks.isEmpty else { hits = []; selection = 0; searching = false; return }
        searching = true
        searchTask = Task { [blocks] in
            let worker = Task.detached(priority: .userInitiated) { try search(input, in: blocks) }
            do {
                let results = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: { worker.cancel() }
                guard !Task.isCancelled else { return }
                let previous = hits.indices.contains(selection) ? hits[selection].id : nil
                hits = results
                selection = selection > 0 ? (hits.firstIndex { $0.id == previous } ?? 0) : 0
            } catch {
                guard !Task.isCancelled else { return }
                message = "Search failed. Refresh to try again."
            }
            searching = false

        }
    }

    func open(_ entry: Entry) {
        NSWorkspace.shared.open(entry.id, configuration: .init()) { _, error in
            DispatchQueue.main.async {
                if let error { self.message = error.localizedDescription; return }
                self.session?.record(entry.id)
                self.dismiss()
            }
        }
    }
}

#if !TESTING
@main
struct Pulse {
    @MainActor static func main() {
        var args = Array(CommandLine.arguments.dropFirst())
        if !args.isEmpty {
            var roots = SearchFolders.load()?.urls ?? Catalog.defaults
            var includeApps = true
            if args.first == "--root" {
                guard args.count >= 3 else { fputs("Usage: Pulse --root DIR QUERY\n", stderr); exit(2) }
                roots = [URL(fileURLWithPath: args[1], isDirectory: true)]
                includeApps = false
                args.removeFirst(2)
            }
            let query = Query(args.joined(separator: " "))
            if query.key.isEmpty { return }
            if query.kind == Kind.app.rawValue && includeApps { roots = [] }
            var blocks: [SearchBlock] = []
            let errors = Catalog.scan(roots: roots, includeApps: includeApps, history: History.load()) { blocks.append($0) }
            if errors > 0 { fputs("Skipped \(errors) inaccessible locations.\n", stderr) }
            do {
                for result in try search(query, in: blocks) {
                    print(result.kind == .app ? result.name : result.id.path)
                }
            } catch { fputs("Search failed: \(error)\n", stderr); exit(1) }
            return
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = LauncherController()
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }
}
#endif
