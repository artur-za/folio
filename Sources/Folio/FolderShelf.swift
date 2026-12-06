import SwiftUI

private struct FolderBack: Shape {
    func path(in r: CGRect) -> Path {
        let w = r.width, h = r.height
        var p = Path()
        p.move(to: CGPoint(x: 0, y: 13))
        p.addQuadCurve(to: CGPoint(x: 13, y: 0), control: .zero)
        p.addLine(to: CGPoint(x: w * 0.35, y: 0))
        p.addCurve(to: CGPoint(x: w * 0.47, y: 10), control1: CGPoint(x: w * 0.41, y: 0), control2: CGPoint(x: w * 0.41, y: 10))
        p.addLine(to: CGPoint(x: w - 13, y: 10))
        p.addQuadCurve(to: CGPoint(x: w, y: 23), control: CGPoint(x: w, y: 10))
        p.addLine(to: CGPoint(x: w, y: h - 14))
        p.addQuadCurve(to: CGPoint(x: w - 14, y: h), control: CGPoint(x: w, y: h))
        p.addLine(to: CGPoint(x: 14, y: h))
        p.addQuadCurve(to: CGPoint(x: 0, y: h - 14), control: CGPoint(x: 0, y: h))
        p.closeSubpath()
        return p
    }
}

private struct Pocket: Shape {
    func path(in r: CGRect) -> Path {
        let w = r.width, h = r.height
        var p = Path()
        p.move(to: CGPoint(x: 0, y: 12))
        p.addQuadCurve(to: CGPoint(x: 12, y: 0), control: .zero)
        p.addCurve(to: CGPoint(x: w * 0.59, y: 6), control1: CGPoint(x: w * 0.21, y: 0), control2: CGPoint(x: w * 0.40, y: 6))
        p.addLine(to: CGPoint(x: w - 12, y: 6))
        p.addQuadCurve(to: CGPoint(x: w, y: 18), control: CGPoint(x: w, y: 6))
        p.addLine(to: CGPoint(x: w, y: h - 14))
        p.addQuadCurve(to: CGPoint(x: w - 14, y: h), control: CGPoint(x: w, y: h))
        p.addLine(to: CGPoint(x: 14, y: h))
        p.addQuadCurve(to: CGPoint(x: 0, y: h - 14), control: CGPoint(x: 0, y: h))
        p.closeSubpath()
        return p
    }
}

let folderColors = ["EAA380", "A8B49B", "B4A3C9", "8FB7C0", "D1B776", "B5A69A", "A2AEC5"]

enum FolderTint {
    private struct Sample {
        let index: Int
        let angle: Double
        let chroma: Double
        let saturation: Double
        let weight: Double
    }

    static func resolve(_ items: [LibraryItem], manual: String?) -> Color {
        if let manual { return Color(folioHex: manual) }
        let neutral = Color(folioHex: "D8DDE0")
        // The three visible prints carry the most weight. Using the stored metadata
        // keeps the shelf independent of decoding thumbnails or loading originals.
        let samples: [Sample] = items.prefix(12).enumerated().compactMap { index, item in
            let hex = item.colorHex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            guard hex.count == 6, let rgb = UInt32(hex, radix: 16) else { return nil }
            let color = NSColor(srgbRed: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255,
                                blue: Double(rgb & 255) / 255, alpha: 1)
            let saturation = color.saturationComponent
            let chroma = saturation * color.brightnessComponent
            guard chroma > 0.075 else { return nil }
            let prominence = index < 3 ? 1.0 : 0.35
            return Sample(index: index, angle: color.hueComponent * 2 * .pi, chroma: chroma,
                          saturation: saturation, weight: prominence * sqrt(chroma))
        }
        guard !samples.isEmpty else { return neutral }

        // Find the strongest group on the hue wheel. Opposite colors (such as
        // a cobalt poster and orange ink) should not average into a grey-brown.
        func affinity(_ a: Double, _ b: Double) -> Double {
            let alignment = max(0, cos(a - b))
            return alignment * alignment
        }
        // The last of the three prints is visibly in front. An identifiable
        // cover color should win even when the rest of the folder is varied.
        let coverIndex = min(3, items.count) - 1
        let cover = samples.first { $0.index == coverIndex && $0.chroma >= 0.11 && $0.saturation >= 0.24 }
        let anchor = cover?.angle ?? samples.map { sample in
            (sample.angle, samples.reduce(0.0) { $0 + affinity(sample.angle, $1.angle) * $1.weight })
        }.max { $0.1 < $1.1 }!.0

        var x = cover.map { 2 * cos($0.angle) } ?? 0
        var y = cover.map { 2 * sin($0.angle) } ?? 0
        var strength = 0.0, total = 0.0
        for sample in samples {
            let w = sample.weight * affinity(anchor, sample.angle)
            x += cos(sample.angle) * w
            y += sin(sample.angle) * w
            strength += sample.saturation * w
            total += w
        }
        let hue = (atan2(y, x) / (2 * .pi) + 1).truncatingRemainder(dividingBy: 1)
        return Color(hue: hue, saturation: 0.10 + 0.12 * strength / total, brightness: 0.95)
    }
}

struct FolderTile: View {
    let store: LibraryStore
    let folder: LibraryFolder
    let items: [LibraryItem]
    let selected: Bool
    let select: () -> Void
    let edit: () -> Void
    let delete: () -> Void
    let moveLeft: (() -> Void)?
    let moveRight: (() -> Void)?
    @State private var targeted = false
    @State private var hover = false

    private var symbol: String {
        switch folder.rule {
        case .favorites: "heart"
        case .recent: "clock.arrow.circlepath"
        case nil: "folder"
        default: "sparkles"
        }
    }

    var body: some View {
        let tone = FolderTint.resolve(items, manual: folder.tintHex)
        Button(action: select) {
            GeometryReader { geo in
                let w = geo.size.width - 10, h = geo.size.height - 8
                ZStack(alignment: .bottom) {
                    FolderBack().fill(tone.opacity(items.isEmpty ? 0.31 : 0.54))
                        .overlay { FolderBack().stroke(.white.opacity(0.35), lineWidth: 0.75) }
                        .frame(width: w - 4, height: h * 0.85)
                    if !items.isEmpty {
                        ForEach(Array(items.prefix(3).enumerated()), id: \.element.id) { slot, item in
                            let angle = [-9.0, 7.0, -3.0][slot]
                            let position = [-0.20, 0.215, 0.015][slot]
                            Artwork(url: store.thumbnailURL(for: item), maxPixel: 320)
                                .frame(width: w * 0.48, height: h * 0.70)
                                .clipShape(.rect(cornerRadius: 4))
                                .padding(2).background(Color(white: 0.96), in: .rect(cornerRadius: 6))
                                .shadow(color: .black.opacity(0.16), radius: 2, y: 1)
                                .rotationEffect(.degrees(angle))
                                .offset(x: w * position, y: -h * (slot == 2 ? 0.28 : 0.20))
                        }
                    }
                    Pocket().fill(LinearGradient(colors: [tone.mix(with: .white, by: 0.22), tone],
                                                 startPoint: .top, endPoint: .bottom))
                        .overlay {
                            Pocket().stroke(.white.opacity(targeted || selected ? 0.95 : hover ? 0.8 : 0.47),
                                            lineWidth: targeted || selected ? 2 : 0.75)
                        }
                        .overlay(alignment: .bottom) {
                            HStack(alignment: .lastTextBaseline, spacing: 5) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
                                        .opacity(0.72)
                                    Text(folder.name).font(.system(size: 13, weight: .semibold))
                                        .lineLimit(1).truncationMode(.tail)
                                }
                                Spacer(minLength: 0)
                                Text("\(items.count)").font(.system(size: 11, weight: .medium))
                                    .monospacedDigit().opacity(0.75)
                            }
                            .foregroundStyle(Color(white: 0.12))
                            .padding(.horizontal, 12).padding(.bottom, 9)
                        }
                        .frame(width: w, height: h * 0.54)
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
                .shadow(color: .black.opacity(0.16), radius: 3, y: 2)
            }
            .frame(height: 110).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel("\(folder.name), \(items.count)")
        .help("\(folder.rule == nil ? "Папка" : "Смарт-папка") «\(folder.name)». Сюда можно перетащить файл.")
        .contextMenu {
            Button("Изменить папку", action: edit)
            Button("Сдвинуть влево") { moveLeft?() }.disabled(moveLeft == nil)
            Button("Сдвинуть вправо") { moveRight?() }.disabled(moveRight == nil)
            Divider()
            Button("Удалить папку…", role: .destructive, action: delete)
        }
        .onDrop(of: PlatformDrop.types, isTargeted: $targeted) { PlatformDrop.receive($0, store: store, folderID: folder.id) }
    }
}
