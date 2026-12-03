import AppKit

@MainActor
enum MenuBarReadout {
    private static let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium),
        .foregroundColor: NSColor.black
    ]

    static func image(download: String, fee: String) -> NSImage {
        let lines = [download as NSString, fee as NSString]
        let sizes = lines.map { $0.size(withAttributes: attributes) }
        let width = ceil(sizes.map(\.width).max() ?? 0)
        let size = NSSize(width: width + 4, height: 22)
        let image = NSImage(size: size, flipped: false) { bounds in
            for (index, line) in lines.enumerated() {
                let lineSize = sizes[index]
                let rowCenter = bounds.midY + (index == 0 ? 5.5 : -5.5)
                line.draw(at: NSPoint(x: (bounds.width - lineSize.width) / 2,
                                     y: rowCenter - lineSize.height / 2), withAttributes: attributes)
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Downloaded \(download), network cost \(fee) today"
        return image
    }
}
