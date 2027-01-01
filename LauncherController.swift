#if !TESTING
import SwiftUI
import AppKit
import Carbon.HIToolbox
import Quartz
import Combine

private final class LauncherPanel: NSPanel, QLPreviewPanelDataSource {
    override var canBecomeKey: Bool { true }
    var handleKey: ((NSEvent) -> Bool)?
    var previewURL: URL?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleKey?(event) == true { return }
        super.sendEvent(event)
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { previewURL != nil }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = self }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = nil }
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewURL == nil ? 0 : 1 }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        previewURL as NSURL?
    }
}

@MainActor
final class LauncherController: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate, NSMenuDelegate {
    private let model = SearchModel(cache: IndexStore.location, watch: true)
    private var setupWindow: NSWindow?
    private let bar = EmberBar(frame: LauncherLayout.bar)
    private let panel = LauncherPanel(contentRect: LauncherLayout.bar,
                                      styleMask: [.borderless], backing: .buffered, defer: false)
    private var results: NSHostingView<EmberResults>?
    private var status: NSStatusItem!
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var observation: AnyCancellable?
    private var pending: DispatchWorkItem?
    private var layout: LauncherLayout?
    private var targetHeight = LauncherLayout.bar.height
    private var presented = false
    private var navigated = false
    private var motion: Bool { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.dismiss = { [weak self] in self?.hide() }
        panel.title = "Pulse"
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.hidesOnDeactivate = false
        panel.delegate = self
        panel.handleKey = { [weak self] in self?.handle($0) ?? false }
        bar.field.delegate = self
        bar.autoresizingMask = [.minYMargin]
        panel.contentView?.addSubview(bar)
        panel.initialFirstResponder = bar.field
        observation = model.objectWillChange.sink { [weak self] in self?.scheduleResults() }
        configureMenus()
        model.shortcutUnavailable = !registerShortcut()
        if model.shortcutUnavailable { status.button?.toolTip = "Pulse · ⌥ Space is unavailable" }
        guard let folders = SearchFolders.load() else { settings(); return }
        model.start(folders: folders)
        let event = NSAppleEventManager.shared().currentAppleEvent
        let login = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == keyAELaunchedAsLogInItem
            || event?.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) != nil
        if !login { show() }
    }

    private func configureMenus() {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Pulse")
        status.button?.toolTip = "Pulse"
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(withTitle: "Pulse", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        for (title, action, key) in [("Show Pulse", #selector(show), ""),
                                     ("Search Folders & Login…", #selector(settings), ","),
                                     ("Refresh Index", #selector(refresh), "r"),
                                     ("Quit Pulse", #selector(quit), "q")] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: key).target = self
        }
        status.menu = menu
        let main = NSMenu()
        let item = main.addItem(withTitle: "Pulse", action: nil, keyEquivalent: "")
        item.submenu = NSMenu()
        for entry in menu.items.dropFirst(3) {
            item.submenu?.addItem(entry.copy() as! NSMenuItem)
        }
        let edit = main.addItem(withTitle: "Edit", action: nil, keyEquivalent: "")
        edit.submenu = NSMenu(title: "Edit")
        for (label, action, key) in [("Cut", "cut:", "x"), ("Copy", "copy:", "c"),
                                     ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            edit.submenu?.addItem(withTitle: label, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        NSApp.mainMenu = main
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        var details = [model.indexing ? "Indexing…" : "\(model.total) indexed"]
        if model.skipped > 0 { details.append("\(model.skipped) skipped") }
        if !model.indexNote.isEmpty { details.append(model.indexNote) }
        details.append(model.shortcutUnavailable ? "⌥ Space unavailable" : "⌥ Space")
        menu.items.first?.title = details.joined(separator: " · ")
    }

    private func registerShortcut() -> Bool {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                    EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size,
                                    nil, &id) == noErr, id.signature == 0x504C5345, id.id == 1
            else { return OSStatus(eventNotHandledErr) }
            DispatchQueue.main.async { (NSApp.delegate as? LauncherController)?.toggle() }
            return noErr
        }, 1, &spec, nil, &handler)
        guard installed == noErr else { return false }
        return RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey), EventHotKeyID(signature: 0x504C5345, id: 1),
                                   GetApplicationEventTarget(), 0, &hotKey) == noErr
    }

    func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? {
        // The search bar is the only editable control in this panel. AppKit
        // may ask on behalf of the cell instead of the field itself.
        sender === panel ? bar.editor : nil
    }

    func controlTextDidChange(_ notification: Notification) {
        navigated = false
        model.query = bar.field.stringValue
        bar.syncCaret()
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard !bar.editor.hasMarkedText() else { return false }
        let modifiers = event.modifierFlags.intersection([.shift, .option, .command, .control])
        let item = model.hits.indices.contains(model.selection) ? model.hits[model.selection] : nil
        if modifiers == .command && event.keyCode == kVK_Return, let item {
            NSWorkspace.shared.activateFileViewerSelecting([item.id])
            hide()
            return true
        }
        guard modifiers.isEmpty else { return false }
        switch Int(event.keyCode) {
        case kVK_Escape: hide()
        case kVK_UpArrow, kVK_DownArrow:
            let delta = event.keyCode == kVK_UpArrow ? -1 : 1
            model.selection = max(0, min(model.hits.count - 1, model.selection + delta))
            navigated = true
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if let item { model.open(item) }
        case kVK_Space:
            // Preserve spaces in multi-word queries until the user navigates.
            guard let item, item.kind == .file, navigated || model.hits.count == 1 else { return false }
            preview(item)
        default: return false
        }
        return true
    }

    private func preview(_ entry: Entry) {
        guard entry.kind == .file else { return }
        panel.previewURL = entry.id
        guard let quickLook = QLPreviewPanel.shared() else { panel.previewURL = nil; return }
        quickLook.updateController()
        quickLook.reloadData()
        quickLook.makeKeyAndOrderFront(nil)
    }

    private func scheduleResults() {
        guard presented else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.displayResults() }
        pending = work
        DispatchQueue.main.async(execute: work)
    }

    private func displayResults() {
        guard presented, let layout else { return }
        let hasQuery = !Query(model.query).key.isEmpty
        // The published search completion schedules the next update.
        if hasQuery && model.searching && model.hits.isEmpty { return }
        let entries = model.message.isEmpty ? model.hits : []
        let message = !model.message.isEmpty ? model.message : model.indexing ? "Indexing…" : "No matches"
        let rows = CGFloat(max(1, entries.count)) * LauncherLayout.row + 2 * LauncherLayout.inset
        let height = !hasQuery && model.message.isEmpty ? 0 : min(rows, layout.resultLimit)
        let destination = layout.frame(results: height)
        let total = destination.height
        let first = results == nil
        if height > 0 {
            let content = EmberResults(items: entries, selection: model.selection, message: message,
                open: { [weak self] entry in
                    guard let self, model.hits.contains(where: { $0.id == entry.id }) else { return }
                    model.open(entry)
                }, preview: { [weak self] in self?.preview($0) })
            let host: NSHostingView<EmberResults>
            if let results {
                host = results
                host.rootView = content
            } else {
                host = NSHostingView(rootView: content)
                host.sizingOptions = []
                host.autoresizingMask = [.minYMargin]
                host.alphaValue = 0
                panel.contentView?.addSubview(host, positioned: .below, relativeTo: bar)
                results = host
            }
            host.frame = NSRect(x: 0, y: panel.frame.height - total, width: bar.frame.width, height: height)
        } else {
            results?.removeFromSuperview()
            results = nil
        }
        if total != targetHeight {
            targetHeight = total
            if motion {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = first ? 0.22 : 0.16
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    panel.animator().setFrame(destination, display: true)
                    results?.animator().alphaValue = 1
                } completionHandler: { [weak self] in self?.panel.invalidateShadow() }
            } else {
                panel.setFrame(destination, display: true)
                results?.alphaValue = 1
            }
        }
    }

    private func toggle() {
        if presented { hide() } else { show() }
    }

    @objc private func show() {
        if setupWindow?.isVisible == true || SearchFolders.load() == nil { settings(); return }
        if !presented {
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
            let layout = LauncherLayout(screen: screen.frame, visible: screen.visibleFrame)
            self.layout = layout
            presented = true
            targetHeight = LauncherLayout.bar.height
            panel.setFrame(layout.frame(results: 0), display: true)
            panel.alphaValue = motion ? 0 : 1
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        bar.focus()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = motion ? 0.20 : 0
            panel.animator().alphaValue = 1
        }
    }

    private func hide() {
        guard presented else { return }
        presented = false
        pending?.cancel()
        if panel.previewURL != nil { QLPreviewPanel.shared()?.orderOut(nil); panel.previewURL = nil }
        bar.stopBlinking()
        panel.orderOut(nil)
        panel.makeFirstResponder(nil)
        bar.field.stringValue = ""
        model.query = ""
        navigated = false
        results?.removeFromSuperview()
        results = nil
        if NSApp.isActive { NSApp.hide(nil) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { hide(); return false }
    func windowDidBecomeKey(_ notification: Notification) {
        panel.previewURL = nil
        DispatchQueue.main.async { [weak self] in self?.bar.syncCaret() }
    }
    func windowDidResignKey(_ notification: Notification) {
        guard panel.isVisible && panel.previewURL == nil && NSApp.modalWindow == nil else { return }
        hide()
    }
    func applicationDidResignActive(_ notification: Notification) {
        hide()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }

    @objc private func settings() {
        if presented { hide() }
        NSApp.activate(ignoringOtherApps: true)
        if let window = setupWindow, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let frame = NSScreen.main?.visibleFrame ?? .zero
        let rect = NSRect(x: 0, y: 0, width: min(490, frame.width - 20), height: min(560, frame.height - 48))
        let window = NSWindow(contentRect: rect, styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Pulse"
        window.appearance = NSAppearance(named: .darkAqua)
        let view = SetupView(model: model, saved: SearchFolders.load()) { [weak self, weak window] in
            window?.close()
            self?.setupWindow = nil
            self?.show()
        }
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        host.frame = rect
        window.contentView = host
        window.center()
        setupWindow = window
        window.makeKeyAndOrderFront(nil)
    }
    @objc private func refresh() {
        if SearchFolders.load() == nil { settings() } else { model.refresh() }
    }
    @objc private func quit() { NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification: Notification) {
        model.stop()
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }
}
#endif
