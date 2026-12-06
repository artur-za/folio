import SwiftUI

enum GalleryZoom {
    static let widths = [130.0, 170.0, 210.0, 250.0, 310.0, 390.0, 490.0]

    static func level(for storedWidth: Double) -> Int {
        widths.indices.min { abs(widths[$0] - storedWidth) < abs(widths[$1] - storedWidth) } ?? 3
    }

    static func columns(for storedWidth: Double, in width: CGFloat, spacing: CGFloat) -> Int {
        let level = level(for: storedWidth)
        var columns = 0
        // Quantize on whole columns. Reserve at least one column of difference
        // between stops even when rounding would give the same grid twice.
        for target in widths[level...].reversed() {
            columns = max(columns + 1, Int((width + spacing) / (target + spacing)))
        }
        return columns
    }
}

struct GalleryZoomSlider: View {
    @AppStorage("tileWidth") private var tileWidth = 238.0

    var body: some View {
        let widths = GalleryZoom.widths
        let current = GalleryZoom.level(for: tileWidth)
        let level = Binding<Double>(get: { Double(current) }, set: {
            tileWidth = widths[min(max(0, Int($0.rounded())), widths.count - 1)]
        })
        HStack(spacing: 5) {
            Image(systemName: "square.grid.3x3").accessibilityHidden(true)
            Slider(value: level, in: 0...Double(widths.count - 1), step: 1) {
                Text("Масштаб галереи")
            }.labelsHidden().controlSize(.small)
                .accessibilityValue("Уровень \(current + 1) из \(widths.count)")
            Image(systemName: "square.grid.2x2").accessibilityHidden(true)
        }.font(.system(size: 10, weight: .medium)).help("Масштаб галереи")
    }
}
