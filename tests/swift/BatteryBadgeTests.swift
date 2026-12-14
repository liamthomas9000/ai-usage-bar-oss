import AppKit

struct BatteryBadgeTests {
    static var count = 0

    static func check(_ value: @autoclosure () -> Bool, _ message: String) {
        count += 1
        precondition(value(), message)
    }

    static func matches(_ actual: NSColor, _ expected: NSColor) -> Bool {
        // Rasterize the reference through AppKit too: wide-gamut system colours
        // can differ from their direct RGB components after TIFF conversion.
        let reference = NSImage(size: NSSize(width: 3, height: 3), flipped: false) { rect in
            expected.withAlphaComponent(actual.alphaComponent).setFill()
            rect.fill()
            return true
        }
        let referenceBitmap = NSBitmapImageRep(data: reference.tiffRepresentation!)!
        guard let a = actual.usingColorSpace(.deviceRGB),
            let e = referenceBitmap.colorAt(x: 1, y: 1)?.usingColorSpace(.deviceRGB)
        else { return false }
        return abs(a.redComponent - e.redComponent) < 0.04
            && abs(a.greenComponent - e.greenComponent) < 0.04
            && abs(a.blueComponent - e.blueComponent) < 0.04
            && a.alphaComponent > 0.3
    }

    static func main() {
        let cases: [(Int?, Bool, NSColor, String)] = [
            (55, false, .white, "Unplugged healthy battery is white"),
            (100, false, .white, "Full and no longer charging is white"),
            (25, false, .white, "25 percent is not below 25"),
            (24, false, .systemYellow, "24 percent is yellow"),
            (10, false, .systemYellow, "10 percent is not below 10"),
            (9, false, .systemRed, "9 percent is red"),
            (0, false, .systemRed, "Empty battery still has a red outline"),
            (55, true, .systemGreen, "Active charging is green"),
            (24, true, .systemGreen, "Charging takes priority over low charge"),
            (9, true, .systemGreen, "Charging takes priority over critical charge"),
            (nil, true, .white, "Missing reading is neutral"),
            (-1, true, .white, "Negative reading is neutral"),
            (101, true, .white, "Out of range reading is neutral"),
        ]
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
                for (percent, charging, expected, message) in cases {
                    let image = BatteryBadge.image(
                        text: percent.map(String.init) ?? "--", percent: percent, charging: charging)
                    let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
                    // The terminal remains coloured even when the charge fill is empty.
                    let x = Int(32 * Double(bitmap.pixelsWide) / 34)
                    let y = bitmap.pixelsHigh / 2
                    check(matches(bitmap.colorAt(x: x, y: y)!, expected), message + " in " + appearance.rawValue)
                    check(
                        image.size == NSSize(width: 34, height: 18) && !image.isTemplate,
                        "Badge stays compact and keeps its colour")
                    if let percent, percent > 0, percent <= 100 {
                        let fillX = Int(4 * Double(bitmap.pixelsWide) / 34)
                        check(matches(bitmap.colorAt(x: fillX, y: y)!, expected), "Fill matches outline: " + message)
                    }
                }
            }
        }
        print("\(count) rendered battery badge checks passed")
    }
}
