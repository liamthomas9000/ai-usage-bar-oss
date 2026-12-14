import AppKit

/// A compact, exact charge number inside a battery silhouette.
/// Unknown charge stays unfilled; it never looks like a full battery.
enum BatteryBadge {
    static func image(text: String, percent: Int?, charging: Bool) -> NSImage {
        let valid = percent.flatMap { (0...100).contains($0) ? $0 : nil }
        // Charging wins over the level warnings. Unavailable readings stay neutral.
        let tint: NSColor =
            valid.map { charging ? .systemGreen : $0 < 10 ? .systemRed : $0 < 25 ? .systemYellow : .white } ?? .white
        let image = NSImage(size: NSSize(width: 34, height: 18), flipped: false) { bounds in
            let body = NSRect(x: 1, y: 2, width: 29, height: 14)
            let outline = NSBezierPath(roundedRect: body, xRadius: 3.8, yRadius: 3.8)
            tint.withAlphaComponent(0.62).setStroke()
            outline.lineWidth = 1.4
            outline.stroke()
            tint.withAlphaComponent(0.55).setFill()
            NSBezierPath(roundedRect: NSRect(x: 31.3, y: 6, width: 2, height: 6), xRadius: 1, yRadius: 1).fill()

            if let valid, valid > 0 {
                tint.withAlphaComponent(0.38).setFill()
                NSBezierPath(
                    roundedRect: NSRect(x: 3, y: 4, width: 25 * Double(valid) / 100, height: 10), xRadius: 2, yRadius: 2
                ).fill()
            }
            let label = NSAttributedString(
                string: text,
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold),
                    .foregroundColor: NSColor.labelColor,
                ])
            let size = label.size()
            label.draw(at: NSPoint(x: body.midX - size.width / 2, y: bounds.midY - size.height / 2))
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "Battery charge \(text)"
        return image
    }
}
