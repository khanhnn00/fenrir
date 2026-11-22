import AppKit

/// Text view that tints the line holding the caret.
final class EditorTextView: NSTextView {
    static let lineTint = NSColor(red: 0.94, green: 0.96, blue: 1.0, alpha: 1)

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let lm = layoutManager, selectedRange().length == 0 else { return }
        let len = (string as NSString).length
        let loc = selectedRange().location
        var r: NSRect
        if loc >= len, lm.extraLineFragmentRect != .zero {
            r = lm.extraLineFragmentRect
        } else if len == 0 {
            return
        } else {
            let glyph = lm.glyphIndexForCharacter(at: min(loc, len - 1))
            r = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        }
        r.origin.x = 0
        r.size.width = bounds.width
        r.origin.y += textContainerOrigin.y
        EditorTextView.lineTint.setFill()
        r.intersection(rect).fill()
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        needsDisplay = true
    }
}

/// Line-number gutter next to the text view.
final class LineNumberRuler: NSRulerView {
    private let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    private weak var textView: NSTextView?

    init(scrollView: NSScrollView, textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 44
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: NSText.didChangeNotification, object: textView)
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func refresh() { needsDisplay = true }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        NSColor(white: 0.97, alpha: 1).setFill()
        bounds.fill()
        NSColor(white: 0.88, alpha: 1).setFill()
        NSRect(x: bounds.maxX - 1, y: bounds.minY, width: 1, height: bounds.height).fill()
        guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
        let ns = tv.string as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: NSColor(white: 0.55, alpha: 1)]
        let originY = tv.textContainerOrigin.y
        let visible = tv.visibleRect
        let glyphs = lm.glyphRange(forBoundingRect: visible, in: tc)

        // line number of the first visible paragraph = paragraphs ending before it, plus one
        var line = 1
        let firstChar = glyphs.length > 0 ? lm.characterIndexForGlyph(at: glyphs.location) : 0
        var p = 0
        while p < firstChar {
            let r = ns.lineRange(for: NSRange(location: p, length: 0))
            if NSMaxRange(r) <= firstChar { line += 1 }
            p = NSMaxRange(r)
        }

        func draw(_ n: Int, _ frag: NSRect) {
            let str = NSAttributedString(string: "\(n)", attributes: attrs)
            let size = str.size()
            let y = frag.origin.y + originY - visible.origin.y + (frag.height - size.height) / 2
            str.draw(at: NSPoint(x: bounds.width - 8 - size.width, y: y))
        }
        var idx = glyphs.location
        while idx < NSMaxRange(glyphs) {
            var eff = NSRange()
            let frag = lm.lineFragmentRect(forGlyphAt: idx, effectiveRange: &eff)
            let chars = lm.characterRange(forGlyphRange: eff, actualGlyphRange: nil)
            let para = ns.lineRange(for: NSRange(location: chars.location, length: 0))
            if para.location == chars.location { draw(line, frag); line += 1 }
            idx = NSMaxRange(eff)
        }
        if lm.extraLineFragmentRect != .zero, NSMaxRange(glyphs) >= lm.numberOfGlyphs {
            draw(line, lm.extraLineFragmentRect)
        }
        let digits = String(max(line, 1)).count
        let want = max(36, CGFloat(digits) * 8 + 22)
        if abs(want - ruleThickness) > 0.5 { DispatchQueue.main.async { self.ruleThickness = want } }
    }
}
