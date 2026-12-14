import AppKit

/// A search field that shows the match count ("3 of 12") at its right end, inside the field.
final class CountingSearchField: NSSearchField {
    override class var cellClass: AnyClass? {
        get { CountingSearchFieldCell.self }
        set {}
    }

    var countCell: CountingSearchFieldCell? { cell as? CountingSearchFieldCell }

    /// "" hides the count.
    var countText: String {
        get { countCell?.countText ?? "" }
        set {
            guard let c = countCell, c.countText != newValue else { return }
            let oldWidth = c.countWidth
            c.countText = newValue
            // While typing, the field editor keeps its frame: shrink or grow it by the change.
            if let ed = currentEditor(), let clip = ed.superview, clip !== self {
                var f = clip.frame
                f.size.width = max(10, f.width - (c.countWidth - oldWidth))
                clip.frame = f
            }
            needsDisplay = true
        }
    }
}

final class CountingSearchFieldCell: NSSearchFieldCell {
    var countText = ""

    private var attrs: [NSAttributedString.Key: Any] {
        [.font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
         .foregroundColor: NSColor.secondaryLabelColor]
    }

    var countWidth: CGFloat {
        countText.isEmpty ? 0 : ceil((countText as NSString).size(withAttributes: attrs).width) + 8
    }

    override func searchTextRect(forBounds rect: NSRect) -> NSRect {
        var r = super.searchTextRect(forBounds: rect)
        r.size.width = max(20, r.width - countWidth)
        return r
    }

    override func drawInterior(withFrame frame: NSRect, in view: NSView) {
        super.drawInterior(withFrame: frame, in: view)
        guard !countText.isEmpty else { return }
        let full = super.searchTextRect(forBounds: frame)
        let s = countText as NSString
        let size = s.size(withAttributes: attrs)
        s.draw(at: NSPoint(x: full.maxX - size.width - 2, y: frame.midY - size.height / 2), withAttributes: attrs)
    }
}
