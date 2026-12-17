import Foundation
import UniformTypeIdentifiers

public struct VideoAccessError: Error {
    public let url: URL

    public func matches(_ selected: URL) -> Bool {
        url.resolvingSymlinksInPath().path == selected.resolvingSymlinksInPath().path
    }
}

/// 应用的临时视频可能只有发出它的应用能读，也可能随时被清理。历史里仍展示原路径。
struct VideoCache {
    let directory: URL
    private let manager = FileManager.default

    static func needsCopy(_ url: URL) -> Bool {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost" else { return false }
        let ext = url.pathExtension.lowercased()
        guard UTType(filenameExtension: ext)?.conforms(to: .movie) == true || ext == "mkv" else { return false }
        let path = url.standardizedFileURL.path
        let library = URL.libraryDirectory.path
        return path.hasPrefix(library + "/Containers/") || path.hasPrefix(library + "/Group Containers/")
            || path.hasPrefix(library + "/Caches/") || path.hasPrefix(URL.temporaryDirectory.standardizedFileURL.path + "/")
            || path.hasPrefix("/private/tmp/") || path.hasPrefix("/tmp/")
    }

    private func folder(_ id: Int64) -> URL {
        directory.appending(path: String(id), directoryHint: .isDirectory)
    }

    func remove(_ id: Int64) {
        try? manager.removeItem(at: folder(id))
    }

    /// 同一路径可能被源应用重复使用。只有成功取到新文件才替换已有副本。
    func record(_ urls: [URL], id: Int64) {
        for (index, url) in urls.enumerated() where Self.needsCopy(url) {
            // 记录时只做同卷克隆，不在后台搬运大文件。没有权限时留到用户粘贴再处理。
            _ = try? copy(url, id: id, index: index, refreshing: true)
        }
    }

    func forPaste(_ urls: [URL], id: Int64, authorized: URL?) throws -> [URL] {
        var result: [URL] = []
        for (index, url) in urls.enumerated() {
            if Self.needsCopy(url) {
                do {
                    let source: URL
                    if let authorized, VideoAccessError(url: url).matches(authorized) {
                        source = authorized
                    } else {
                        source = url
                    }
                    result.append(try copy(source, id: id, index: index, refreshing: false))
                } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                    continue
                } catch CocoaError.fileReadNoPermission, CocoaError.fileWriteNoPermission {
                    throw VideoAccessError(url: url)
                }
            } else if manager.fileExists(atPath: url.path) {
                result.append(url)
            }
        }
        return result
    }

    private func copy(_ url: URL, id: Int64, index: Int, refreshing: Bool) throws -> URL {
        let parent = folder(id).appending(path: String(index), directoryHint: .isDirectory)
        let target = parent.appending(component: url.lastPathComponent)
        if !refreshing, manager.isReadableFile(atPath: target.path) { return target }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { return url }
        try manager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // 暂存文件和目标在同一目录，复制中断时不能留下一个下次会误用的半截视频。
        let staging = parent.appending(component: UUID().uuidString)
        defer { try? manager.removeItem(at: staging) }
        if clonefile(url.path, staging.path, UInt32(CLONE_NOFOLLOW)) != 0 {
            guard !refreshing else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try manager.copyItem(at: url, to: staging)
        }
        guard rename(staging.path, target.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return target
    }
}
