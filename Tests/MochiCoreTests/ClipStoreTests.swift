import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import MochiCore

private typealias T = PasteboardTypes

/// 每个测试一个临时目录，测完删掉。
private final class TempStore {
    let directory: URL
    let store: ClipStore

    init(maxImageBytes: Int = Classifier.maxImageBytes) throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "mochi-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = try ClipStore(directory: directory, maxImageBytes: maxImageBytes)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    var imageFiles: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "images").path)) ?? []
    }
}

private func text(_ string: String, at date: Date = .now, from app: String? = nil) -> PasteboardSnapshot {
    PasteboardSnapshot(items: [.init(types: [T.plainText], data: [T.plainText: Data(string.utf8)])],
                       sourceBundleID: app, sourceName: app, date: date)
}

/// 一张纯色的 TIFF。
private func tiff(width: Int, height: Int) throws -> Data {
    try imageData(width: width, height: height, type: .tiff)
}

func imageData(width: Int, height: Int, type: UTType, orientation: CGImagePropertyOrientation = .up) throws -> Data {
    let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(red: 0.8, green: 0.4, blue: 0.3, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = try #require(context.makeImage())
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation.rawValue] as CFDictionary)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
}

@Test func recordsAndListsNewestFirst() async throws {
    let t = try TempStore()
    let base = Date(timeIntervalSince1970: 1_000_000)
    try await t.store.record(text("first", at: base))
    try await t.store.record(text("second", at: base + 10, from: "com.apple.Safari"))
    let clips = try await t.store.list()
    #expect(clips.map(\.title) == ["second", "first"])
    #expect(clips[0].sourceBundleID == "com.apple.Safari")
    #expect(clips[0].characterCount == 6)
    #expect(clips[0].kind == .text)
}

@Test func sameContentIsBumpedNotDuplicated() async throws {
    let t = try TempStore()
    let base = Date(timeIntervalSince1970: 1_000_000)
    let first = try await t.store.record(text("same", at: base, from: "a"))
    try await t.store.record(text("other", at: base + 5))
    let again = try await t.store.record(text("same", at: base + 10, from: "b"))
    guard case .inserted(let id) = first else { Issue.record("第一次应该是新增"); return }
    #expect(again == .bumped(id))
    let clips = try await t.store.list()
    #expect(clips.map(\.title) == ["same", "other"])
    #expect(clips[0].firstCopiedAt == base)
    #expect(clips[0].lastCopiedAt == base + 10)
    #expect(clips[0].sourceBundleID == "b")
    #expect(try await t.store.count() == 2)
}

@Test func bumpReplacesFormats() async throws {
    let t = try TempStore()
    let html = PasteboardSnapshot(items: [.init(types: [T.plainText, T.html],
                                                data: [T.plainText: Data("x".utf8), T.html: Data("<b>x</b>".utf8)])])
    guard case .inserted(let id) = try await t.store.record(html) else { Issue.record("应该是新增"); return }
    #expect(try await t.store.formats(of: id) == [T.html: Data("<b>x</b>".utf8)])
    try await t.store.record(text("x"))
    #expect(try await t.store.formats(of: id).isEmpty)
}

@Test func skippedSnapshotsAreNotStored() async throws {
    let t = try TempStore()
    let secret = PasteboardSnapshot(items: [.init(types: [T.plainText, "org.nspasteboard.ConcealedType"],
                                                  data: [T.plainText: Data("hunter2".utf8)])])
    #expect(try await t.store.record(secret) == .skipped(.marked("org.nspasteboard.ConcealedType")))
    #expect(try await t.store.count() == 0)
}

@Test func pinnedComeFirstAndSurvivePurgeAndClear() async throws {
    let t = try TempStore()
    let old = Date(timeIntervalSince1970: 1_000_000)
    guard case .inserted(let pinnedID) = try await t.store.record(text("pinned old", at: old)) else { Issue.record("应该是新增"); return }
    try await t.store.record(text("old", at: old + 1))
    try await t.store.record(text("new", at: .now))
    try await t.store.setPinned(true, id: pinnedID)
    #expect(try await t.store.list().map(\.title) == ["pinned old", "new", "old"])

    #expect(try await t.store.expiredCount(before: old + 100) == 1)
    #expect(try await t.store.purge(before: old + 100) == 1)
    #expect(try await t.store.list().map(\.title) == ["pinned old", "new"])

    #expect(try await t.store.deleteAllUnpinned() == 1)
    #expect(try await t.store.list().map(\.title) == ["pinned old"])

    try await t.store.setPinned(false, id: pinnedID)
    #expect(try await t.store.list()[0].isPinned == false)
}

@Test func searchIsCaseInsensitiveAndFindsChinese() async throws {
    let t = try TempStore()
    try await t.store.record(text("Hello World"))
    try await t.store.record(text("今天天气不错"))
    try await t.store.record(text("100% sure_thing"))
    #expect(try await t.store.list(matching: "hello").map(\.title) == ["Hello World"])
    #expect(try await t.store.list(matching: "天气").map(\.title) == ["今天天气不错"])
    // % 和 _ 按字面匹配，不当通配符
    #expect(try await t.store.list(matching: "0%").map(\.title) == ["100% sure_thing"])
    #expect(try await t.store.list(matching: "e_t").map(\.title) == ["100% sure_thing"])
    #expect(try await t.store.list(matching: "_").count == 1)
}

@Test func filterByKindAndPage() async throws {
    let t = try TempStore()
    let base = Date(timeIntervalSince1970: 1_000_000)
    for i in 0..<5 { try await t.store.record(text("t\(i)", at: base + Double(i))) }
    let file = PasteboardSnapshot(items: [.init(types: [T.fileURL], data: [T.fileURL: Data("file:///tmp/report.pdf".utf8)])],
                                  date: base + 10)
    try await t.store.record(file)

    let files = try await t.store.list(filter: .file)
    #expect(files.map(\.title) == ["report.pdf"])
    #expect(files[0].fileURLs == [URL(filePath: "/tmp/report.pdf")])
    #expect(try await t.store.list(matching: "report").count == 1)

    #expect(try await t.store.list(filter: .text, limit: 2).map(\.title) == ["t4", "t3"])
    #expect(try await t.store.list(filter: .text, limit: 2, offset: 2).map(\.title) == ["t2", "t1"])
}

private func imageSnapshot(_ data: [String: Data], from app: String? = nil) -> PasteboardSnapshot {
    PasteboardSnapshot(items: [.init(types: Array(data.keys), data: data)], sourceBundleID: app)
}

@Test(arguments: ["com.tencent.qq", "com.tencent.xinWeChat", "org.example.chat", nil])
func imageWithCacheURLSurvivesWithoutTheFile(app: String?) async throws {
    let t = try TempStore()
    // 微信给 TIFF，QQ 标成 TIFF 的数据实际可能是 JPEG。两者附带的 .png 文件都可能无权读取。
    let url = t.directory.appending(path: "abc.png")
    let data = try imageData(width: 40, height: 30, type: app == "com.tencent.qq" ? .jpeg : .tiff)
    try await t.store.record(imageSnapshot([T.fileURL: url.dataRepresentation, T.tiff: data], from: app))

    let clip = try #require(try await t.store.list().first)
    #expect(clip.kind == .image)
    #expect(clip.fileURLs.isEmpty)
    #expect(clip.sourceBundleID == app)
    #expect(clip.thumbnailURL.flatMap { Images.pixelSize($0) } == CGSize(width: 40, height: 30))
    let stored = try #require(clip.imageURL)
    let source = try #require(CGImageSourceCreateWithURL(stored as CFURL, nil))
    #expect(CGImageSourceGetType(source) as String? == T.png)
    #expect(Images.pixelSize(stored) == CGSize(width: 40, height: 30))
}

@Test func mislabeledJPEGIsConvertedToRealPNG() async throws {
    let t = try TempStore()
    let jpeg = try imageData(width: 60, height: 40, type: .jpeg)
    try await t.store.record(imageSnapshot([T.png: jpeg]))
    let url = try #require(try await t.store.list().first?.imageURL)
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    #expect(CGImageSourceGetType(source) as String? == T.png)
}

@Test func fallsBackToTIFFWhenPNGIsUnusable() async throws {
    let png = try imageData(width: 40, height: 30, type: .png)
    let raw = try tiff(width: 40, height: 30)
    for bad in [Data([1, 2, 3]), Data(png.prefix(50)), png + Data(count: 20_000)] {
        let t = try TempStore(maxImageBytes: 10_000)
        try await t.store.record(imageSnapshot([T.png: bad, T.tiff: raw]))
        let clip = try #require(try await t.store.list().first)
        #expect(clip.title == "图片 40×30")
        #expect(clip.imageURL.flatMap { Images.downsample($0, maxPixel: 40) } != nil)
        #expect(t.imageFiles.count == 2)
    }
}

@Test func corruptImageDoesNotCreateAnEmptyPreview() async throws {
    let t = try TempStore()
    #expect(try await t.store.record(imageSnapshot([T.png: Data([1, 2, 3])])) == .skipped(.invalidImage))
    #expect(try await t.store.count() == 0)
    #expect(t.imageFiles.isEmpty)
}

@Test(arguments: [UTType.bmp, .gif])
func singleBitmapFormatIsCaptured(type: UTType) async throws {
    let t = try TempStore()
    let data = try imageData(width: 40, height: 30, type: type)
    #expect(T.captured.contains(type.identifier))
    try await t.store.record(imageSnapshot([type.identifier: data]))
    let clip = try #require(try await t.store.list().first)
    #expect(clip.imageURL.flatMap { Images.pixelSize($0) } == CGSize(width: 40, height: 30))
}

@Test func keepsAnimationWhenGIFAlsoOffersStillPreview() async throws {
    let t = try TempStore()
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 2, nil))
    let raw = try tiff(width: 40, height: 30)
    let source = try #require(CGImageSourceCreateWithData(raw as CFData, nil))
    for _ in 0..<2 { CGImageDestinationAddImageFromSource(destination, source, 0, nil) }
    #expect(CGImageDestinationFinalize(destination))
    try await t.store.record(imageSnapshot([UTType.gif.identifier: data as Data, T.tiff: raw]))
    let url = try #require(try await t.store.list().first?.imageURL)
    let saved = try Data(contentsOf: url)
    #expect(Images.type(of: saved) == UTType.gif.identifier)
    #expect(saved == data as Data)
}

@Test func retainsCompressedOriginalWhenPNGWouldExceedLimit() async throws {
    let context = try #require(CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    // 让 PNG 比 JPEG 大。用固定图案，避免随机数导致测试不稳定。
    for y in 0..<128 {
        for x in 0..<128 {
            context.setFillColor(red: CGFloat((x * y) % 256) / 255, green: 0.5, blue: 0.2, alpha: 1)
            context.fill(CGRect(x: x, y: y, width: 1, height: 1))
        }
    }
    let jpeg = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(jpeg, T.jpeg as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), [kCGImageDestinationLossyCompressionQuality: 0.4] as CFDictionary)
    #expect(CGImageDestinationFinalize(destination))
    let t = try TempStore(maxImageBytes: jpeg.length)
    try await t.store.record(imageSnapshot([T.jpeg: jpeg as Data]))
    let clip = try #require(try await t.store.list().first)
    let url = try #require(clip.imageURL)
    let saved = try Data(contentsOf: url)
    #expect(saved == jpeg as Data)
    #expect(Images.type(of: saved) == T.jpeg)
    #expect(clip.byteSize == jpeg.length)
}

@Test func recopyRestoresMissingImageAndKeepsPinnedEntry() async throws {
    let t = try TempStore()
    let snapshot = imageSnapshot([T.tiff: try tiff(width: 40, height: 30)])
    try await t.store.record(snapshot)
    let first = try #require(try await t.store.list().first)
    try await t.store.setPinned(true, id: first.id)
    try await t.store.rename(id: first.id, to: "示意图")
    try FileManager.default.removeItem(at: #require(first.imageURL))
    try FileManager.default.removeItem(at: #require(first.thumbnailURL))
    #expect(try await t.store.record(snapshot) == .bumped(first.id))
    let saved = try #require(try await t.store.list().first)
    #expect(saved.isPinned)
    #expect(saved.customTitle == "示意图")
    #expect(saved.imageURL.flatMap { Images.pixelSize($0) } == CGSize(width: 40, height: 30))
    #expect(saved.thumbnailURL.flatMap { Images.pixelSize($0) } == CGSize(width: 40, height: 30))
}

private func files(_ urls: [URL]) -> PasteboardSnapshot {
    PasteboardSnapshot(items: urls.map { .init(types: [T.fileURL], data: [T.fileURL: $0.dataRepresentation]) })
}

@Test func temporaryVideoSurvivesSourceRemovalAndReopening() async throws {
    let t = try TempStore()
    let movie = t.directory.appending(path: "聊天 视频.mp4")
    let bytes = Data("video payload".utf8)
    try bytes.write(to: movie)
    try await t.store.record(files([movie]))
    try FileManager.default.removeItem(at: movie)
    let reopened = try ClipStore(directory: t.directory)
    let clip = try #require(try await reopened.list().first)
    #expect(clip.kind == .file)
    #expect(clip.fileURLs == [movie])
    let saved = try #require(try await reopened.filesForPaste(clip).first)
    #expect(saved.lastPathComponent == movie.lastPathComponent)
    #expect(try Data(contentsOf: saved) == bytes)
    try await reopened.delete(id: clip.id)
    #expect(!FileManager.default.fileExists(atPath: saved.path))
}

@Test func videoCopiesAreLimitedToLocalTemporaryAndAppFiles() {
    let container = URL.libraryDirectory.appending(path: "Containers/org.example.chat/Data/Documents/temp")
    #expect(VideoCache.needsCopy(container.appending(path: "chat.MP4")))
    #expect(VideoCache.needsCopy(container.appending(path: "chat.mov")))
    #expect(!VideoCache.needsCopy(container.appending(path: "report.pdf")))
    #expect(!VideoCache.needsCopy(URL.moviesDirectory.appending(path: "movie.mp4")))
    #expect(!VideoCache.needsCopy(URL(string: "file://server/tmp/chat.mp4")!))
}

@Test func protectedClipboardDoesNotSaveTemporaryVideo() async throws {
    let t = try TempStore()
    let url = t.directory.appending(path: "private.mp4")
    try Data([1, 2]).write(to: url)
    var snapshot = files([url])
    snapshot.items[0].types.append("org.nspasteboard.ConcealedType")
    #expect(try await t.store.record(snapshot) == .skipped(.marked("org.nspasteboard.ConcealedType")))
    #expect(!FileManager.default.fileExists(atPath: t.directory.appending(path: "videos").path))
}

@Test func oldVideoEntryCanBeRecoveredOnPasteAndPurged() async throws {
    let t = try TempStore()
    let url = t.directory.appending(path: "old.mp4")
    // 旧记录只有路径，模拟记录时还无法读取文件，粘贴时才可用。
    try await t.store.record(files([url]))
    let clip = try #require(try await t.store.list().first)
    #expect(try await t.store.filesForPaste(clip).isEmpty)
    try Data([1, 2, 3]).write(to: url)
    let saved = try #require(try await t.store.filesForPaste(clip).first)
    #expect(saved != url)
    try await t.store.setPinned(true, id: clip.id)
    #expect(try await t.store.purge(before: .distantFuture) == 0)
    #expect(try Data(contentsOf: saved) == Data([1, 2, 3]))
    try await t.store.setPinned(false, id: clip.id)
    #expect(try await t.store.purge(before: .distantFuture) == 1)
    #expect(try await t.store.filesForPaste(clip).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: saved.path))
    #expect(try Data(contentsOf: url) == Data([1, 2, 3]))
}

@Test func repeatedVideoCopyRefreshesBytesAndKeepsOtherFilesInOrder() async throws {
    let t = try TempStore()
    let a = t.directory.appending(path: "one")
    let b = t.directory.appending(path: "two")
    for folder in [a, b] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    let first = a.appending(path: "same.mov"), last = b.appending(path: "same.mov")
    let pdf = t.directory.appending(path: "report.pdf")
    try Data([1]).write(to: first)
    try Data([2]).write(to: pdf)
    try Data([3]).write(to: last)
    let snapshot = files([first, pdf, last])
    try await t.store.record(snapshot)
    let clip = try #require(try await t.store.list().first)
    try Data([4]).write(to: first)
    #expect(try await t.store.record(snapshot) == .bumped(clip.id))
    let urls = try await t.store.filesForPaste(clip)
    #expect(urls.map(\.lastPathComponent) == ["same.mov", "report.pdf", "same.mov"])
    #expect(urls[1] == pdf)
    #expect(try urls.map { try Data(contentsOf: $0) } == [Data([4]), Data([2]), Data([3])])
    try await t.store.deleteAllUnpinned()
    #expect(!FileManager.default.fileExists(atPath: urls[0].path))
    #expect(!FileManager.default.fileExists(atPath: urls[2].path))
    #expect(try Data(contentsOf: first) == Data([4]))
    #expect(try Data(contentsOf: last) == Data([3]))
}

@Test func imageDeduplicationIgnoresChangingCacheURLs() async throws {
    let t = try TempStore()
    let png = try imageData(width: 40, height: 30, type: .png)
    for name in ["a.png", "b.png"] {
        let url = t.directory.appending(path: name)
        try await t.store.record(imageSnapshot([T.fileURL: url.dataRepresentation, T.png: png]))
    }
    #expect(try await t.store.count() == 1)
    #expect(t.imageFiles.count == 2)
}

@Test func rotatedPhotoSizeMatchesItsPreview() async throws {
    let t = try TempStore()
    let jpeg = try imageData(width: 60, height: 40, type: .jpeg, orientation: .right)
    try await t.store.record(imageSnapshot([T.jpeg: jpeg]))
    let clip = try #require(try await t.store.list().first)
    #expect(clip.title == "图片 40×60")
    #expect(clip.imageURL.flatMap { Images.pixelSize($0) } == CGSize(width: 40, height: 60))
    #expect(clip.thumbnailURL.flatMap { Images.pixelSize($0) } == CGSize(width: 40, height: 60))
}

@Test func imagesAreStoredAsPNGFilesAndDeletedWithTheClip() async throws {
    let t = try TempStore()
    let snapshot = PasteboardSnapshot(items: [.init(types: [T.tiff], data: [T.tiff: try tiff(width: 40, height: 30)])])
    guard case .inserted(let id) = try await t.store.record(snapshot) else { Issue.record("应该是新增"); return }

    let clip = try #require(try await t.store.list().first)
    #expect(clip.kind == .image)
    #expect(clip.imageWidth == 40 && clip.imageHeight == 30)
    #expect(clip.title == "图片 40×30")
    let url = try #require(clip.imageURL)
    #expect(url.pathExtension == "png")
    #expect(FileManager.default.fileExists(atPath: url.path))
    #expect(clip.byteSize == (try Data(contentsOf: url)).count)
    let thumbnail = try #require(clip.thumbnailURL.flatMap { Images.downsample($0, maxPixel: 1000) })
    #expect(thumbnail.width == 40 && thumbnail.height == 30)
    #expect(t.imageFiles.count == 2)

    try await t.store.delete(id: id)
    #expect(try await t.store.count() == 0)
    #expect(t.imageFiles.isEmpty)
}

/// 存储上限比的是转好的 PNG，不是剪切板上的原始 TIFF。
@Test func imageLimitAppliesToStoredPNG() async throws {
    let raw = try tiff(width: 400, height: 300)
    let t = try TempStore(maxImageBytes: 10_000)
    #expect(raw.count > 10_000)
    let snapshot = PasteboardSnapshot(items: [.init(types: [T.tiff], data: [T.tiff: raw])])
    guard case .inserted = try await t.store.record(snapshot) else { Issue.record("应该是新增"); return }
    let clip = try #require(try await t.store.list().first)
    #expect(clip.byteSize <= 10_000)
}

@Test func imageStillTooLargeAfterConversionIsSkipped() async throws {
    let t = try TempStore(maxImageBytes: 10)
    let snapshot = PasteboardSnapshot(items: [.init(types: [T.tiff], data: [T.tiff: try tiff(width: 40, height: 30)])])
    #expect(try await t.store.record(snapshot) == .skipped(.tooLarge))
    #expect(try await t.store.count() == 0)
    #expect(t.imageFiles.isEmpty)
}

@Test func thumbnailIsShrunkAndCanBeMadeLater() async throws {
    let t = try TempStore()
    try await t.store.record(PasteboardSnapshot(items: [.init(types: [T.tiff], data: [T.tiff: try tiff(width: 400, height: 300)])]))
    let clip = try #require(try await t.store.list().first)
    let thumbnailURL = try #require(clip.thumbnailURL)
    let stored = try #require(Images.downsample(thumbnailURL, maxPixel: 1000))
    #expect(stored.width == ClipStore.thumbnailPixels && stored.height == 72)

    // 没存小图的老条目：用时从原图生成，存下来。
    try FileManager.default.removeItem(at: thumbnailURL)
    let imageURL = try #require(clip.imageURL)
    let made = try #require(ClipStore.makeThumbnail(of: imageURL, at: thumbnailURL))
    #expect(made.width == ClipStore.thumbnailPixels)
    #expect(FileManager.default.fileExists(atPath: thumbnailURL.path))
}

@Test func reopeningKeepsData() async throws {
    let t = try TempStore()
    try await t.store.record(text("persisted"))
    let reopened = try ClipStore(directory: t.directory)
    #expect(try await reopened.list().map(\.title) == ["persisted"])
    #expect(try await reopened.text(of: try await reopened.list()[0].id) == "persisted")
}

@Test func linkOnlyWhenWholeTextIsOneURL() async throws {
    let t = try TempStore()
    try await t.store.record(text("https://example.com/a?b=1"))
    try await t.store.record(text("看这个 https://example.com"))
    // 比标题（300 字）长的网址按全文认；超过 2048 字节的不认。
    try await t.store.record(text("https://example.com/" + String(repeating: "a", count: 400)))
    try await t.store.record(text("https://example.com/" + String(repeating: "a", count: 2100)))
    let clips = try await t.store.list()
    #expect(clips.map(\.isLink) == [false, true, false, true])
}

@Test func touchMovesToTopAndKeepsSource() async throws {
    let t = try TempStore()
    let base = Date(timeIntervalSince1970: 1_000_000)
    try await t.store.record(text("old", at: base, from: "com.apple.Safari"))
    try await t.store.record(text("new", at: base + 10))
    let old = try #require(try await t.store.list().last)
    try await t.store.touch(id: old.id, at: base + 20)
    let clips = try await t.store.list()
    #expect(clips.map(\.title) == ["old", "new"])
    #expect(clips[0].sourceBundleID == "com.apple.Safari")
    #expect(clips[0].firstCopiedAt == base)
}

@Test func unpinnedCountSkipsPinned() async throws {
    let t = try TempStore()
    try await t.store.record(text("a"))
    try await t.store.record(text("b"))
    try await t.store.record(text("c"))
    let first = try #require(try await t.store.list().first)
    try await t.store.setPinned(true, id: first.id)
    #expect(try await t.store.unpinnedCount() == 2)
}

@Test func movePinnedSwapsWithNeighbor() async throws {
    let t = try TempStore()
    var ids: [String: Int64] = [:]
    for name in ["a", "b", "c", "d"] {
        guard case .inserted(let id) = try await t.store.record(text(name)) else { Issue.record("应该是新增"); return }
        ids[name] = id
    }
    for name in ["a", "b", "c"] {
        try await t.store.setPinned(true, id: ids[name]!)
        try await Task.sleep(for: .milliseconds(2))
    }
    // 后置顶的在上面
    #expect(try await t.store.list().map(\.title) == ["c", "b", "a", "d"])
    #expect(try await t.store.movePinned(id: ids["a"]!, up: true))
    #expect(try await t.store.list().map(\.title) == ["c", "a", "b", "d"])
    #expect(try await t.store.movePinned(id: ids["c"]!, up: false))
    #expect(try await t.store.list().map(\.title) == ["a", "c", "b", "d"])
    // 已经在头上、底下，没置顶的
    #expect(try await !t.store.movePinned(id: ids["a"]!, up: true))
    #expect(try await !t.store.movePinned(id: ids["b"]!, up: false))
    #expect(try await !t.store.movePinned(id: ids["d"]!, up: true))
}

@Test func deleteCopiedSinceSkipsPinnedAndOlder() async throws {
    let t = try TempStore()
    let base = Date(timeIntervalSince1970: 1_000_000)
    try await t.store.record(text("old", at: base))
    try await t.store.record(text("recent", at: base + 10))
    guard case .inserted(let pinnedID) = try await t.store.record(text("recent pinned", at: base + 20)) else { Issue.record("应该是新增"); return }
    try await t.store.setPinned(true, id: pinnedID)
    #expect(try await t.store.deleteCopied(since: base + 5) == 1)
    #expect(Set(try await t.store.list().map(\.title)) == ["old", "recent pinned"])
}

@Test func clearCanStayInOneKind() async throws {
    let t = try TempStore()
    try await t.store.record(text("words"))
    try await t.store.record(PasteboardSnapshot(items: [.init(types: [T.tiff], data: [T.tiff: try tiff(width: 40, height: 30)])],
                                                sourceBundleID: nil, sourceName: nil, date: .now))
    #expect(try await t.store.unpinnedCount(filter: .image) == 1)
    #expect(try await t.store.unpinnedCount() == 2)
    #expect(try await t.store.deleteAllUnpinned(filter: .image) == 1)
    #expect(try await t.store.list().map(\.title) == ["words"])
    #expect(t.imageFiles.isEmpty)
}

@Test func formatTypesListsStoredFormats() async throws {
    let t = try TempStore()
    let snapshot = PasteboardSnapshot(items: [.init(types: [T.plainText, T.rtf, T.html],
                                                    data: [T.plainText: Data("hi".utf8), T.rtf: Data("{\\rtf1 hi}".utf8),
                                                           T.html: Data("<b>hi</b>".utf8)])],
                                      sourceBundleID: nil, sourceName: nil, date: .now)
    guard case .inserted(let id) = try await t.store.record(snapshot) else { Issue.record("应该是新增"); return }
    #expect(try await t.store.formatTypes(of: id) == [T.html, T.rtf])
}

@Test func renameShowsAndSearchesTheName() async throws {
    let t = try TempStore()
    guard case .inserted(let id) = try await t.store.record(text("ssh deploy@10.0.3.12")) else { Issue.record("应该是新增"); return }
    try await t.store.rename(id: id, to: "  生产服务器  ")
    #expect(try await t.store.list().first?.customTitle == "生产服务器")
    #expect(try await t.store.list(matching: "生产").map(\.id) == [id])
    #expect(try await t.store.list(matching: "deploy").map(\.id) == [id])
    try await t.store.rename(id: id, to: " ")
    #expect(try await t.store.list().first?.customTitle == nil)
}

@Test func editTextDropsFormatsAndMergesDuplicates() async throws {
    let t = try TempStore()
    let rich = PasteboardSnapshot(items: [.init(types: [T.plainText, T.html],
                                                data: [T.plainText: Data("draft".utf8), T.html: Data("<b>draft</b>".utf8)])])
    guard case .inserted(let id) = try await t.store.record(rich) else { Issue.record("应该是新增"); return }
    try await t.store.record(text("final"))
    try await t.store.setPinned(true, id: id)
    try await t.store.editText(id: id, to: "final")
    let clips = try await t.store.list()
    #expect(clips.count == 1)
    #expect(clips[0].id == id)
    #expect(clips[0].isPinned)
    #expect(clips[0].title == "final")
    #expect(clips[0].characterCount == 5)
    #expect(try await t.store.text(of: id) == "final")
    #expect(try await t.store.formats(of: id).isEmpty)
    #expect(try await t.store.list(matching: "fin").map(\.id) == [id])
    // 改过的内容再复制一遍，合并到这一条
    #expect(try await t.store.record(text("final")) == .bumped(id))
}

@Test func migratesVersionOneDatabase() async throws {
    let t = try TempStore()
    try await t.store.record(text("old row"))
    let db = try Database(path: t.directory.appending(path: "mochi.sqlite").path)
    try db.execute("ALTER TABLE clips DROP COLUMN custom_title; ALTER TABLE clips DROP COLUMN category; PRAGMA user_version = 1;")
    let reopened = try ClipStore(directory: t.directory)
    let clips = try await reopened.list()
    #expect(clips.map(\.title) == ["old row"])
    #expect(clips[0].customTitle == nil)
    try await reopened.rename(id: clips[0].id, to: "named")
    #expect(try await reopened.list()[0].customTitle == "named")
}

@Test func textCategoriesAreFilters() async throws {
    let t = try TempStore()
    let base = Date(timeIntervalSince1970: 1_000_000)
    for (i, string) in ["hello", "https://example.com/a", "me@example.com", " #FF6347 ", "rgb(1 2 3)"].enumerated() {
        try await t.store.record(text(string, at: base + Double(i)))
    }
    #expect(try await t.store.list(filter: .text).map(\.title) == ["hello"])
    #expect(try await t.store.list(filter: .link).map(\.title) == ["https://example.com/a"])
    #expect(try await t.store.list(filter: .email).map(\.title) == ["me@example.com"])
    #expect(try await t.store.list(filter: .color).map(\.title) == ["rgb(1 2 3)", " #FF6347 "])
    #expect(try await t.store.list(filter: .link)[0].isLink)
    #expect(try await t.store.unpinnedCount(filter: .color) == 2)
    #expect(try await t.store.deleteAllUnpinned(filter: .color) == 2)
    #expect(try await t.store.list().count == 3)
}

@Test func editingTextRedoesItsCategory() async throws {
    let t = try TempStore()
    guard case .inserted(let id) = try await t.store.record(text("hello")) else { Issue.record("应该是新增"); return }
    try await t.store.editText(id: id, to: "#abc")
    #expect(try await t.store.list()[0].category == .color)
    try await t.store.editText(id: id, to: "#abc is a color")
    #expect(try await t.store.list()[0].category == .plain)
}

@Test func migrationFillsInCategories() async throws {
    let t = try TempStore()
    let base = Date(timeIntervalSince1970: 1_000_000)
    try await t.store.record(text("plain words", at: base))
    try await t.store.record(text("https://example.com", at: base + 1))
    try await t.store.record(text("#fff", at: base + 2))
    let db = try Database(path: t.directory.appending(path: "mochi.sqlite").path)
    try db.execute("ALTER TABLE clips DROP COLUMN category; PRAGMA user_version = 2;")
    let reopened = try ClipStore(directory: t.directory)
    #expect(try await reopened.list().map(\.category) == [.color, .link, .plain])
    #expect(try await reopened.list(filter: .text).map(\.title) == ["plain words"])
}

@Test func sequenceGoesToOlderUnpinnedClips() async throws {
    let t = try TempStore()
    let base = Date(timeIntervalSince1970: 1_000_000)
    for (i, title) in ["a", "b", "pinned", "c"].enumerated() {
        guard case .inserted(let id) = try await t.store.record(text(title, at: base + Double(i))) else { continue }
        if title == "pinned" { try await t.store.setPinned(true, id: id) }
    }
    var titles: [String] = []
    var last: Int64?
    while let clip = try await t.store.unpinnedClip(before: last) {
        titles.append(clip.title)
        last = clip.id
    }
    #expect(titles == ["c", "b", "a"])
}
