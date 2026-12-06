import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Folio

final class VideoImportTests: XCTestCase {
    private func makeMovie(at url: URL, type: AVFileType) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: type)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 96, AVVideoHeightKey: 64
        ])
        input.transform = CGAffineTransform(rotationAngle: .pi / 2)
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 96, 64, kCVPixelFormatType_32BGRA,
                                          nil, &buffer), kCVReturnSuccess)
        let frame = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(frame, [])
        memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)), 120, CVPixelBufferGetDataSize(frame))
        CVPixelBufferUnlockBaseAddress(frame, [])
        let pixels = CVReadOnlyPixelBuffer(unsafeBuffer: frame)
        try await receiver.append(pixels, with: .zero)
        try await receiver.append(pixels, with: CMTime(value: 1, timescale: 2))
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1))
        receiver.finish()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "")
    }

    @MainActor
    func testFinderPasteMovieProviderAndOutgoingDragPreservePlayableOriginals() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let board = NSPasteboard.withUniqueName()
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.register(defaults: ["analyzeImages": false])
        let store = LibraryStore(root: root, defaults: defaults)
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: root) }
        let folder = try XCTUnwrap(store.createFolder(name: "Видео"))
        let mp4 = root.appending(component: "Поворот.mp4")
        let mov = root.appending(component: "Поворот.mov")
        try await makeMovie(at: mp4, type: .mp4)
        try await makeMovie(at: mov, type: .mov)

        XCTAssertTrue(board.writeObjects([mp4 as NSURL]))
        await PlatformPaste.importImages(from: board, into: folder, store: store)
        let first = try XCTUnwrap(store.items(in: folder).first, store.errorMessage ?? "")
        XCTAssertTrue(first.isVideo)
        XCTAssertEqual(try XCTUnwrap(first.duration), 1, accuracy: 0.1)
        XCTAssertEqual(first.pixelWidth, 64)
        XCTAssertEqual(first.pixelHeight, 96)
        let poster = try XCTUnwrap(CGImageSourceCreateWithURL(store.thumbnailURL(for: first) as CFURL, nil))
        let thumbnail = try XCTUnwrap(CGImageSourceCreateImageAtIndex(poster, 0, nil))
        XCTAssertEqual(thumbnail.width, 64)
        XCTAssertEqual(thumbnail.height, 96)
        let original = store.originalURL(for: first)
        let data = try Data(contentsOf: mp4)
        try FileManager.default.removeItem(at: mp4)
        XCTAssertEqual(try Data(contentsOf: original), data)
        let playable = try await AVURLAsset(url: original).load(.isPlayable)
        XCTAssertTrue(playable)

        board.clearContents()
        XCTAssertTrue(board.writeObjects([MediaFileWriter(original)]))
        XCTAssertEqual(board.string(forType: .fileURL), original.absoluteString)
        XCTAssertEqual(board.data(forType: .init(UTType.mpeg4Movie.identifier)), data)
        XCTAssertFalse((board.types ?? []).contains(.tiff))

        let provider = NSItemProvider()
        provider.suggestedName = "Ролик.mov"
        provider.registerFileRepresentation(for: .quickTimeMovie, visibility: .all, openInPlace: false) { finish in
            finish(mov, false, nil)
            return nil
        }
        try await PlatformDrop.deliver(provider, to: store, folderID: folder)
        let second = try XCTUnwrap(store.items.first(where: { $0.format == "MOV" }), store.errorMessage ?? "")
        XCTAssertTrue(second.isVideo)
        let quickTimeBytes = try Data(contentsOf: mov)
        XCTAssertEqual(try Data(contentsOf: store.originalURL(for: second)), quickTimeBytes)

        // Video bytes win when the same pasteboard item also offers a still poster.
        board.clearContents()
        let entry = NSPasteboardItem()
        entry.setData(try Data(contentsOf: store.thumbnailURL(for: second)), forType: .init(UTType.jpeg.identifier))
        entry.setData(quickTimeBytes, forType: .init(UTType.quickTimeMovie.identifier))
        XCTAssertTrue(board.writeObjects([entry]))
        XCTAssertTrue(PlatformPaste.offersImagesWithoutText(board))
        await PlatformPaste.importImages(from: board, into: nil, store: store)
        XCTAssertNil(store.errorMessage)
        let reopened = LibraryStore(root: root, defaults: defaults)
        XCTAssertEqual(reopened.items.count, 2)
        XCTAssertEqual(reopened.items(in: folder).map(\.id).sorted(), [first.id, second.id].sorted())
        XCTAssertTrue(reopened.items.allSatisfy(\.isVideo))
    }
}
