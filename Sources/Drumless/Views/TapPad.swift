import AppKit
import SwiftUI

/// A big tap button that registers on the press, like a drum pad, and stamps each tap with the
/// input event's own time: a busy main thread can't make a tap late.
struct TapPad: NSViewRepresentable {
    var label: String
    var detail: String
    var onTap: (TimeInterval) -> Void

    func makeNSView(context: Context) -> TapPadView {
        let v = TapPadView()
        v.onTap = onTap
        v.label = label
        v.detail = detail
        return v
    }

    func updateNSView(_ v: TapPadView, context: Context) {
        v.onTap = onTap
        if v.label != label || v.detail != detail {
            v.label = label
            v.detail = detail
            v.needsDisplay = true
        }
    }
}

final class TapPadView: NSView {
    var onTap: ((TimeInterval) -> Void)?
    var label = "TAP"
    var detail = ""
    private var lit = false
    private var unlightWork: DispatchWorkItem?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Tap tempo")
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 88, height: 46) }

    override func mouseDown(with event: NSEvent) {
        onTap?(event.timestamp)
        lit = true
        needsDisplay = true
        unlightWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.lit = false; self?.needsDisplay = true }
        unlightWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09, execute: w)
    }

    override func accessibilityPerformPress() -> Bool {
        onTap?(ProcessInfo.processInfo.systemUptime)
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: r, xRadius: 9, yRadius: 9)
        let accent = NSColor.controlAccentColor
        (lit ? accent : accent.withAlphaComponent(0.16)).setFill()
        path.fill()
        accent.withAlphaComponent(lit ? 1 : 0.55).setStroke()
        path.lineWidth = 1.5
        path.stroke()
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        let fg = lit ? NSColor.white : NSColor.labelColor
        let big: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 16, weight: .heavy), .foregroundColor: fg, .paragraphStyle: para]
        let small: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold),
                                                    .foregroundColor: lit ? NSColor.white : NSColor.secondaryLabelColor, .paragraphStyle: para]
        let h1 = (label as NSString).size(withAttributes: big).height
        let h2 = detail.isEmpty ? 0 : (detail as NSString).size(withAttributes: small).height
        let top = r.midY + (h1 + h2) / 2
        (label as NSString).draw(in: NSRect(x: r.minX, y: top - h1, width: r.width, height: h1), withAttributes: big)
        if !detail.isEmpty {
            (detail as NSString).draw(in: NSRect(x: r.minX, y: top - h1 - h2, width: r.width, height: h2), withAttributes: small)
        }
    }
}
