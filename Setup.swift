import Foundation

// A missing preference means first launch. An empty array deliberately indexes apps only.
struct SearchFolders {
    private static let key = "Pulse.searchFolders.v1"
    let urls: [URL]

    init(_ urls: [URL]) {
        var seen = Set<String>()
        self.urls = urls.map(\.standardizedFileURL).filter { seen.insert($0.path).inserted }
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(urls.map { ($0.path as NSString).abbreviatingWithTildeInPath }, forKey: Self.key)
    }

    static func load(from defaults: UserDefaults = .standard) -> Self? {
        guard let paths = defaults.stringArray(forKey: key) else { return nil }
        return Self(paths.compactMap { path in
            guard path.hasPrefix("/") || path.hasPrefix("~/") || path == "~" else { return nil }
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        })
    }
}

#if !TESTING
import SwiftUI
import ServiceManagement

@MainActor
struct SetupView: View {
    @ObservedObject var model: SearchModel
    let first: Bool
    let finish: () -> Void
    @State private var folders: [URL]
    @State private var selected: Set<String>
    @State private var login: Bool
    @State private var started = false
    @State private var loginIssue: String?
    private let accent = Color(red: 1, green: 0.32, blue: 0.37)

    init(model: SearchModel, saved: SearchFolders?, finish: @escaping () -> Void) {
        self.model = model
        self.first = saved == nil
        self.finish = finish
        let chosen = saved?.urls ?? Catalog.defaults
        _folders = State(initialValue: SearchFolders(Catalog.defaults + chosen).urls)
        _selected = State(initialValue: Set(chosen.map(\.path)))
        let status = SMAppService.mainApp.status
        _login = State(initialValue: saved == nil || status == .enabled)
    }

    private func addFolders() {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = true
        picker.prompt = "Add to Pulse"
        guard picker.runModal() == .OK else { return }
        folders = SearchFolders(picker.urls + folders).urls
        selected.formUnion(picker.urls.map { $0.standardizedFileURL.path })
    }

    private func apply() {
        let service = SMAppService.mainApp
        loginIssue = nil
        do {
            if login && service.status != .enabled && service.status != .requiresApproval {
                try service.register()
            }
            if !login && service.status == .enabled { try service.unregister() }
            if login && service.status == .requiresApproval {
                loginIssue = "Allow Pulse in Login Items to start it automatically."
            } else if login && service.status != .enabled {
                loginIssue = "Pulse isn’t registered. Move Pulse to Applications and try again."
            } else if !login && service.status == .enabled {
                loginIssue = "Turn off Pulse in Login Items to disable automatic startup."
            }
        } catch {
            loginIssue = "Couldn’t change login settings. \(error.localizedDescription)"
        }
        let choice = SearchFolders(folders.filter { selected.contains($0.path) })
        choice.save()
        started = true
        model.start(folders: choice)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "waveform").font(.system(size: 24, weight: .medium)).foregroundStyle(accent)
                    .accessibilityHidden(true)
                Text(started ? (model.indexing ? "Indexing your Mac" : "Pulse is ready")
                     : (first ? "Welcome to Pulse" : "Pulse settings"))
                    .font(.system(size: 25, weight: .semibold))
            }
            if !started {
                Text("Apps are always searchable. Choose folders to search by name, including their subfolders. macOS may ask for access. Your index stays on this Mac.")
                    .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(folders, id: \.path) { folder in
                            Toggle(isOn: Binding(get: { selected.contains(folder.path) }, set: { value in
                                if value { selected.insert(folder.path) } else { selected.remove(folder.path) }
                            })) {
                                HStack {
                                    Image(systemName: "folder").foregroundStyle(.secondary)
                                    Text((folder.path as NSString).abbreviatingWithTildeInPath)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                            }.toggleStyle(.checkbox).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 6).help(folder.path)
                        }
                    }.padding(10)
                }.background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                HStack {
                    Button("Add Folder…", action: addFolders)
                    Spacer()
                    Button(selected.isEmpty ? "Select All" : "Apps Only") {
                        selected = selected.isEmpty ? Set(folders.map(\.path)) : []
                    }
                }
                Divider()
                HStack {
                    Toggle("Open Pulse at login", isOn: $login).toggleStyle(.checkbox)
                    Spacer()
                    Button(first ? "Start Indexing" : "Save Changes", action: apply)
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
            } else {
                Spacer()
                if model.indexing {
                    ProgressView(value: Double(model.completedRoots), total: Double(max(1, model.rootCount)))
                    Text("Checked \(model.completedRoots) of \(model.rootCount) locations")
                    Text("If macOS asks, choose which folders Pulse can access.").foregroundStyle(.secondary)
                } else {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 36)).foregroundStyle(accent)
                    Text(model.shortcutUnavailable ? "Use the waveform in the menu bar. Option–Space is already in use." :
                            "Press ⌥ Space to search from anywhere.").font(.title3)
                }
                Text("\(model.total) items indexed").foregroundStyle(.secondary)
                if model.skipped > 0 {
                    Text("\(model.skipped) locations skipped. Review folder access in System Settings → Privacy & Security.")
                }
                if let loginIssue {
                    Text(loginIssue).foregroundStyle(.orange)
                    Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                }
                Spacer()
                HStack {
                    if !model.indexing {
                        Button("Edit Folders") { started = false }
                    }
                    Spacer()
                    Button(model.indexing ? "Continue in Background" : "Open Pulse", action: finish)
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
            }
        }.padding(24).tint(accent).background(Color(white: 0.105)).preferredColorScheme(.dark)
    }
}
#endif
