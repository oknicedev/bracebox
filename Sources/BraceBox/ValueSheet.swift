import AppKit

/// A sheet for editing an object or array as JSON text. `apply` returns an error message
/// to keep the sheet open, or nil when the edit was taken.
final class ValueSheet: NSObject, NSWindowDelegate {
    private static var open: [ValueSheet] = []

    private let panel: NSPanel
    private let textView: NSTextView
    private let errorLabel = NSTextField(labelWithString: "")
    private let apply: (String) -> String?
    private weak var parentWindow: NSWindow?

    static func present(on window: NSWindow, title: String, text: String, apply: @escaping (String) -> String?) {
        let s = ValueSheet(title: title, text: text, apply: apply)
        s.parentWindow = window
        open.append(s)
        window.beginSheet(s.panel) { _ in open.removeAll { $0 === s } }
        s.panel.makeFirstResponder(s.textView)
    }

    private init(title: String, text: String, apply: @escaping (String) -> String?) {
        self.apply = apply
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 680, height: 480), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        panel.minSize = NSSize(width: 420, height: 260)
        let scroll = NSTextView.scrollablePlainDocumentContentTextView()
        textView = scroll.documentView as! NSTextView
        super.init()

        textView.string = text
        textView.font = RowRenderer.shared.font
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.isHorizontallyResizable = true
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.hasHorizontalScroller = true
        scroll.borderType = .bezelBorder

        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        heading.lineBreakMode = .byTruncatingMiddle
        errorLabel.textColor = .systemRed
        errorLabel.lineBreakMode = .byTruncatingTail
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"
        let ok = NSButton(title: "Apply", target: self, action: #selector(applyEdit(_:)))
        ok.keyEquivalent = "\r"
        ok.keyEquivalentModifierMask = [.command]
        let hint = NSTextField(labelWithString: "⌘↩ to apply")
        hint.textColor = .tertiaryLabelColor
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        let buttons = NSStackView(views: [errorLabel, NSView(), hint, cancel, ok])
        buttons.orientation = .horizontal
        buttons.setHuggingPriority(.defaultHigh, for: .vertical)
        errorLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [heading, scroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        for v in [heading, scroll, buttons] { v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true }
        panel.contentView = stack
    }

    @objc private func cancel(_ sender: Any?) {
        parentWindow?.endSheet(panel, returnCode: .cancel)
    }

    @objc private func applyEdit(_ sender: Any?) {
        if let error = apply(textView.string) {
            errorLabel.stringValue = error
            NSSound.beep()
        } else {
            parentWindow?.endSheet(panel, returnCode: .OK)
        }
    }
}
