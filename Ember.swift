import Foundation

// From the Spotlight reference on the 1470 × 956 desktop. Keep the top
// fixed, including when a query changes the number of visible results.
struct LauncherLayout {
    static let bar = CGRect(x: 0, y: 0, width: 520, height: 86)
    static let gap: CGFloat = 10
    static let inset: CGFloat = 9
    static let row: CGFloat = 56
    static let maxResults: CGFloat = 410
    private let top: CGFloat
    private let left: CGFloat
    let resultLimit: CGFloat

    init(screen: CGRect, visible: CGRect) {
        let margin: CGFloat = 12
        let width = Self.bar.width
        left = round(max(visible.minX, min(screen.midX - width/2, visible.maxX - width)))
        let ideal = screen.maxY - round(screen.height * 245 / 1331)
        top = min(visible.maxY - margin, max(ideal, visible.minY + margin + Self.bar.height + Self.gap + Self.maxResults))
        resultLimit = min(Self.maxResults, max(0, top - visible.minY - margin - Self.bar.height - Self.gap))
    }

    func frame(results: CGFloat) -> CGRect {
        let height = Self.bar.height + (results > 0 ? Self.gap + min(results, resultLimit) : 0)
        return CGRect(x: left, y: top - height, width: Self.bar.width, height: height)
    }
}

#if !TESTING
import AppKit
import SwiftUI
import Quartz

// Keep the field native. TextKit owns selection, IME composition, horizontal
// scrolling and the UTF-16 insertion index. Only the caret is drawn by Pulse.
final class EmberEditor: NSTextView {
    override var shouldDrawInsertionPoint: Bool { false }
}

private final class CaretOverlay: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class EmberBar: NSView {
    let field = NSTextField()
    let editor = EmberEditor(frame: .zero)
    private let caret = CALayer()
    private let material = NSVisualEffectView()
    private let accent = NSColor(srgbRed: 1, green: 0.32, blue: 0.37, alpha: 1)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 24
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        layer?.borderWidth = 0.7
        material.material = .hudWindow
        material.state = .active
        material.blendingMode = .behindWindow
        material.frame = bounds
        material.autoresizingMask = [.width, .height]
        material.wantsLayer = true
        material.layer?.cornerRadius = 24
        material.layer?.cornerCurve = .continuous
        material.layer?.masksToBounds = true
        addSubview(material)
        let tint = NSView(frame: bounds)
        tint.wantsLayer = true
        tint.autoresizingMask = [.width, .height]
        tint.layer?.backgroundColor = NSColor(srgbRed: 0.07, green: 0.068, blue: 0.076, alpha: 0.8).cgColor
        addSubview(tint)

        editor.isFieldEditor = true
        editor.isRichText = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        let font = NSFont.systemFont(ofSize: 22)
        field.font = font
        let placeholderStyle = NSMutableParagraphStyle()
        placeholderStyle.firstLineHeadIndent = 6
        field.placeholderAttributedString = NSAttributedString(string: "summon anything ;)",
            attributes: [.font: font, .foregroundColor: accent.withAlphaComponent(0.62),
                         .paragraphStyle: placeholderStyle])
        field.textColor = NSColor(white: 0.975, alpha: 1)
        field.setAccessibilityLabel("Search apps, files and folders")
        field.setAccessibilityHelp("Use up and down to select a result, Return to open, Escape to hide.")
        let height = ceil(field.intrinsicContentSize.height)
        field.frame = NSRect(x: 37, y: floor((bounds.height - height)/2), width: bounds.width - 74, height: height)
        addSubview(field)
        caret.bounds = CGRect(x: 0, y: 0, width: 2, height: 26)
        caret.cornerRadius = 0.5
        caret.backgroundColor = accent.cgColor
        caret.isHidden = true
        // AppKit reorders the backing layers when it installs a field editor.
        // Use a separate, click-through sibling so the caret stays above the tint.
        let overlay = CaretOverlay(frame: bounds)
        overlay.wantsLayer = true
        overlay.layer?.zPosition = 10
        overlay.layer?.addSublayer(caret)
        addSubview(overlay)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(syncCaret), name: NSTextView.didChangeSelectionNotification, object: editor)
        center.addObserver(self, selector: #selector(syncCaret), name: NSText.didChangeNotification, object: editor)
    }

    required init?(coder: NSCoder) { fatalError() }

    func focus() {
        window?.makeFirstResponder(field)
        editor.insertionPointColor = .clear
        editor.selectedTextAttributes = [.backgroundColor: NSColor.systemRed.withAlphaComponent(0.36),
                                         .foregroundColor: NSColor.white]
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        if let clip = editor.superview as? NSClipView {
            clip.postsBoundsChangedNotifications = true
            center.addObserver(self, selector: #selector(syncCaret), name: NSView.boundsDidChangeNotification, object: clip)
        }
        syncCaret()
    }

    func stopBlinking() {
        caret.removeAllAnimations()
        caret.isHidden = true
    }

    @objc func syncCaret() {
        guard let window, let editor = field.currentEditor() as? NSTextView,
              editor.selectedRange().length == 0, !editor.hasMarkedText() else { stopBlinking(); return }
        editor.insertionPointColor = .clear
        let insertion = editor.firstRect(forCharacterRange: editor.selectedRange(), actualRange: nil)
        let x = editor.string.isEmpty ? field.frame.minX - 2 : convert(window.convertFromScreen(insertion), from: nil).minX + 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        caret.isHidden = false
        caret.position = CGPoint(x: min(max(field.frame.minX - 2, x), field.frame.maxX + 2), y: bounds.midY)
        CATransaction.commit()
        caret.removeAnimation(forKey: "expand")
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let blink = CAKeyframeAnimation(keyPath: "transform.scale.y")
        blink.values = [1, 1, 0, 0, 1, 1]
        blink.keyTimes = [0, 0.1, 0.4, 0.6, 0.9, 1]
        blink.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: 5)
        blink.duration = 1.3
        blink.beginTime = caret.convertTime(CACurrentMediaTime(), from: nil) + 0.65
        blink.repeatCount = 10
        caret.add(blink, forKey: "expand")
    }
}

struct EmberResults: View {
    let items: [Entry]
    let selection: Int
    let message: String
    let open: (Entry) -> Void
    let preview: (Entry) -> Void

    var body: some View {
        Group {
            if items.isEmpty {
                Text(message).font(.system(size: 15)).foregroundStyle(.white.opacity(0.8))
                    .lineLimit(2).padding(.horizontal, 18)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                                EmberRow(item: item, selected: i == selection,
                                         open: { open(item) }, preview: { preview(item) })
                                    .id(item.id)
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .onChange(of: items[selection].id) { _, id in proxy.scrollTo(id) }
                }
            }
        }
        .padding(LauncherLayout.inset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(red: 0.09, green: 0.086, blue: 0.098).opacity(0.965))
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(.white.opacity(0.16), lineWidth: 0.7))
        .environment(\.colorScheme, .dark)
    }
}

private struct EmberRow: View {
    let item: Entry
    let selected: Bool
    let open: () -> Void
    let preview: () -> Void
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var category: String {
        switch item.kind {
        case .app: return "App"
        case .folder: return "Folder"
        case .file:
            let ext = item.id.pathExtension
            if ext.isEmpty || ext.count > 9 { return "File" }
            return ext.lowercased() == "swift" ? "Swift" : ext.uppercased()
        }
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 15) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: item.id.path))
                    .resizable().scaledToFit().frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).font(.system(size: 17, weight: .medium))
                        .lineLimit(1).truncationMode(.middle)
                    if selected || item.kind != .app {
                        Text(item.parent).font(.system(size: 13)).foregroundStyle(.white.opacity(0.61))
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 0)
                Text(category).font(.system(size: 13)).foregroundStyle(.white.opacity(0.61)).fixedSize()
            }
            .foregroundStyle(.white.opacity(0.96))
            .padding(.horizontal, 14)
            .frame(height: LauncherLayout.row)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 12)
                .fill(selected ? Color(red: 0.64, green: 0.18, blue: 0.26).opacity(0.31)
                    : Color.white.opacity(hovered ? 0.065 : 0)))
        }
        .buttonStyle(.plain).focusable(false)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(item.id.path)
        .contextMenu {
            if item.kind == .file { Button("Quick Look", action: preview) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.id]) }
        }
    }
}
#endif
