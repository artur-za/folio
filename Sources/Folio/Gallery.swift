import SwiftUI

struct ReferenceGallery: View {
    let store: LibraryStore
    let items: [LibraryItem]
    let folderID: UUID?
    let width: CGFloat
    let layout: GalleryLayout
    let open: (LibraryItem) -> Void
    let findSimilar: (LibraryItem) -> Void
    @AppStorage("tileWidth") private var tileWidth = 238.0
    @AppStorage("captions") private var captions = true

    private let gutter: CGFloat = 16
    private var listWidth: CGFloat { max(44, min(148, tileWidth * 0.32)) }

    var body: some View {
        let count = GalleryZoom.columns(for: tileWidth, in: width, spacing: gutter)
        let columnWidth = max(1, (width - CGFloat(count - 1) * gutter) / CGFloat(count))
        switch layout {
        case .mosaic:
            let plan = MosaicPlan(items: items, columns: count, columnWidth: columnWidth, gutter: gutter, captions: captions)
            MosaicViewport(plan: plan, width: width) { slot in
                card(items[slot.index], height: slot.imageHeight)
            }
        case .grid:
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: gutter), count: count), spacing: gutter) {
                ForEach(items) { item in card(item, height: columnWidth * 0.79) }
            }
        case .list:
            LazyVStack(spacing: 0) {
                ForEach(items) { item in
                    HStack(spacing: 15) {
                        Artwork(url: store.thumbnailURL(for: item), maxPixel: 320, fill: Color(folioHex: item.colorHex))
                            .frame(width: listWidth, height: listWidth * 0.69).clipShape(.rect(cornerRadius: 5))
                            .overlay { source(item) }
                            .overlay(alignment: .bottomTrailing) { videoBadge(item, compact: true) }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                            Text((item.tags + item.autoTags).prefix(4).joined(separator: " · ")).font(.caption).foregroundStyle(Color.white.opacity(0.74)).lineLimit(1)
                        }
                        Spacer()
                        Text(item.displayFormat).frame(width: 60, alignment: .leading)
                        Text("\(item.pixelWidth) × \(item.pixelHeight)").frame(width: 115, alignment: .trailing)
                        Text(fileSizeLabel(item.fileSize)).frame(width: 82, alignment: .trailing)
                        favorite(item)
                    }.font(.system(size: 11)).padding(.vertical, 7).contentShape(Rectangle()).onTapGesture { open(item) }
                        .overlay(alignment: .bottom) { Divider() }
                }
            }
        }
    }

    private func source(_ item: LibraryItem) -> some View {
        PlatformDragSource(fileURL: store.originalURL(for: item), thumbnail: nil, onClick: { open(item) },
                           onFindSimilar: item.isVideo ? nil : { findSimilar(item) }, loadThumbnail: {
            ArtworkCache.cachedImage(store.thumbnailURL(for: item), maxPixel: layout == .list ? 320 : 640)
        }, title: item.title, libraryCard: (store, item.id, folderID))
    }

    private func favorite(_ item: LibraryItem) -> some View {
        Button { store.toggleFavorite(item.id) } label: {
            Image(systemName: item.isFavorite ? "heart.fill" : "heart").frame(width: 26, height: 26)
                .foregroundStyle(item.isFavorite ? Palette.accent : Color.white.opacity(0.74))
        }.buttonStyle(.plain).help(item.isFavorite ? "Убрать из избранного" : "В избранное")
    }

    private func card(_ item: LibraryItem, height: CGFloat) -> some View {
        ReferenceCard(item: item, url: store.thumbnailURL(for: item), height: height, captions: captions,
                      open: { open(item) }, toggle: { store.toggleFavorite(item.id) }) {
            source(item)
        }
    }
}

// Compute the document extent from the file dimensions. Independent, variable-height
// lazy columns otherwise keep revising the outer scroll view’s estimated height mid-gesture.
private struct MosaicPlan {
    struct Slot: Identifiable {
        let id: UUID
        let index: Int
        let x, y, imageHeight: CGFloat
    }

    let slots: [Slot]
    let height: CGFloat
    let columnWidth: CGFloat
    let captionHeight: CGFloat
    let tallest: CGFloat

    init(items: [LibraryItem], columns: Int, columnWidth: CGFloat, gutter: CGFloat, captions: Bool) {
        self.columnWidth = columnWidth
        captionHeight = captions ? 29 : 0
        var bottoms = Array(repeating: CGFloat.zero, count: columns)
        var slots = [Slot]()
        slots.reserveCapacity(items.count)
        var highest: CGFloat = 0
        for (index, item) in items.enumerated() {
            var column = 0
            for other in 1..<columns where bottoms[other] < bottoms[column] { column = other }
            let imageHeight = columnWidth / min(2.15, max(0.60, item.aspectRatio))
            let cardHeight = imageHeight + captionHeight
            slots.append(Slot(id: item.id, index: index, x: CGFloat(column) * (columnWidth + gutter),
                              y: bottoms[column], imageHeight: imageHeight))
            highest = max(highest, cardHeight)
            bottoms[column] += cardHeight + gutter
        }
        self.slots = slots
        tallest = highest
        height = max(0, (bottoms.max() ?? 0) - gutter)
    }

    // Successive slots always start in the shortest column, so their Y coordinates are sorted.
    func slots(in band: Int) -> ArraySlice<Slot> {
        func lowerBound(_ y: CGFloat) -> Int {
            var low = 0, high = slots.count
            while low < high {
                let mid = low + (high - low) / 2
                if slots[mid].y < y { low = mid + 1 } else { high = mid }
            }
            return low
        }
        let y = CGFloat(band) * Self.bandHeight
        return slots[lowerBound(y)..<lowerBound(y + Self.bandHeight)]
    }

    static let bandHeight: CGFloat = 128
}

private struct MosaicBand<Card: View>: View {
    let index: Int
    let plan: MosaicPlan
    let width: CGFloat
    @ViewBuilder let card: (MosaicPlan.Slot) -> Card

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(plan.slots(in: index)) { slot in
                card(slot)
                    .frame(width: plan.columnWidth, height: slot.imageHeight + plan.captionHeight, alignment: .top)
                    .offset(x: slot.x, y: slot.y)
            }
        }
        .frame(width: width, height: plan.height, alignment: .topLeading)
    }
}

private struct MosaicViewport<Card: View>: View {
    let plan: MosaicPlan
    let width: CGFloat
    @ViewBuilder let card: (MosaicPlan.Slot) -> Card
    @State private var bands = 0..<9

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(bands, id: \.self) { index in
                MosaicBand(index: index, plan: plan, width: width, card: card)
            }
        }
        .frame(width: width, height: plan.height, alignment: .topLeading)
        .onGeometryChange(for: Range<Int>.self) { proxy in
            guard let viewport = proxy.bounds(of: .scrollView(axis: .vertical)) else { return 0..<9 }
            let step = MosaicPlan.bandHeight
            let start = max(0, Int(floor((viewport.minY - plan.tallest) / step)) - 1)
            let end = max(start, Int(ceil(viewport.maxY / step)) + 1)
            return start..<end
        } action: { bands = $0 }
    }
}

@ViewBuilder private func videoBadge(_ item: LibraryItem, compact: Bool = false) -> some View {
    if item.isVideo {
        HStack(spacing: 4) {
            Image(systemName: "play.fill").font(.system(size: compact ? 7 : 9, weight: .bold))
            if !compact, let duration = item.duration, duration.isFinite {
                let seconds = Int(duration.rounded(.down))
                Text(seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
                     : String(format: "%d:%02d", seconds / 60, seconds % 60))
                    .monospacedDigit()
            }
        }.font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
            .padding(.horizontal, compact ? 4 : 7).padding(.vertical, compact ? 3 : 4)
            .background(.black.opacity(0.65), in: Capsule())
            .padding(compact ? 3 : 7).allowsHitTesting(false)
            .accessibilityLabel("Видео")
    }
}

private struct ReferenceCard<Drag: View>: View {
    let item: LibraryItem
    let url: URL
    let height: CGFloat
    let captions: Bool
    let open: () -> Void
    let toggle: () -> Void
    @ViewBuilder let source: () -> Drag
    @State private var hovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Artwork(url: url, fill: Color(folioHex: item.colorHex))
                .frame(height: height)
                .clipShape(.rect(cornerRadius: 12))
                .overlay { source() }
                .overlay(alignment: .bottomTrailing) { videoBadge(item) }
                .overlay(alignment: .topTrailing) {
                    if hovered || item.isFavorite {
                        Button(action: toggle) {
                            Image(systemName: item.isFavorite ? "heart.fill" : "heart")
                                .font(.system(size: 12, weight: .semibold)).frame(width: 28, height: 28)
                                .foregroundStyle(item.isFavorite ? Color(folioHex: "A93626") : Color.black)
                                .background(.white.opacity(0.91), in: Circle())
                        }.buttonStyle(.plain).padding(8)
                        .help(item.isFavorite ? "Убрать из избранного" : "В избранное")
                    }
                }
            if captions {
                HStack(spacing: 6) {
                    Text(item.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    Spacer(minLength: 3)
                    Text(item.displayFormat).font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.74))
                }.padding(.horizontal, 2).frame(height: 29)
                    .contentShape(Rectangle()).onTapGesture(perform: open)
            }
        }.onHover { hovered = $0 }
    }
}
