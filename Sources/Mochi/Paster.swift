import AppKit
import ApplicationServices
import Carbon.HIToolbox
import MochiCore

/// 把历史里的一条写回剪切板，需要时再替用户按一下 ⌘V。
@MainActor
final class Paster {
    enum Outcome {
        case written
        /// 文件条目里有的文件不在了；一个都不在时什么都没写。
        case missingFiles(missing: Int, total: Int)
        /// 已经取消，或需要手动粘贴。显示提示并停止发送 ⌘V。
        case notice(String)
        case failed
    }

    private let store: ClipStore
    private let pasteboard: NSPasteboard
    private let recorder: Recorder
    /// 跑调试脚本时不发 ⌘V：脚本写的是有名字的剪切板，发了会把用户剪切板上的东西粘进前台应用。
    var isQuiet = false
    private var hasPromptedForTrust = false

    init(store: ClipStore, pasteboard: NSPasteboard, recorder: Recorder) {
        self.store = store
        self.pasteboard = pasteboard
        self.recorder = recorder
    }

    #if DEBUG
    /// 调试脚本截「有权限」的样子用（`Drive` 的 trusted）。跑脚本时本来就不发 ⌘V。
    var pretendsTrusted = false
    #endif

    /// 发 ⌘V 要辅助功能权限。
    var canPaste: Bool {
        #if DEBUG
        if pretendsTrusted { return true }
        #endif
        return AXIsProcessTrusted()
    }

    /// 弹系统的授权提示（「Mochi 想要使用辅助功能控制这台电脑」，带去系统设置的按钮）。每次启动最多弹一次，不反复打扰。
    func requestPermissionOnce() {
        guard !hasPromptedForTrust, !isQuiet else { return }
        hasPromptedForTrust = true
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 写回剪切板。文本带上存下的 RTF、HTML、网址（`plainText` 时只写纯文本，`format` 时只写这一种）；
    /// 图片按实际格式写回；文件写文件 URL（`plainText` 时写路径，一行一个）。写完挪到历史最前，和再复制一遍一样。
    /// `newline`（按顺序粘贴）：文本只写纯文本，末尾没有换行就加一个。`touches` 为 false 时不挪到最前（按顺序粘贴）。
    func write(_ clip: Clip, plainText: Bool = false, format: String? = nil, newline: Bool = false, touches: Bool = true) async -> Outcome {
        let item = NSPasteboardItem()
        var outcome = Outcome.written
        var urls: [URL] = []
        var pasteTarget: NSRunningApplication?
        do {
            switch clip.kind {
            case .text:
                guard let text = try await store.text(of: clip.id) else { return .failed }
                if let format, format != PasteboardTypes.plainText {
                    guard let data = try await store.formats(of: clip.id)[format] else { return .failed }
                    item.setData(data, forType: NSPasteboard.PasteboardType(format))
                } else {
                    item.setString(newline && !text.hasSuffix("\n") ? text + "\n" : text, forType: .string)
                    if !plainText && !newline && format == nil {
                        for (type, data) in try await store.formats(of: clip.id) {
                            item.setData(data, forType: NSPasteboard.PasteboardType(type))
                        }
                    }
                }
            case .image:
                guard let url = clip.imageURL else { return .failed }
                let data = try Data(contentsOf: url)
                guard let type = Images.type(of: data),
                      item.setData(data, forType: NSPasteboard.PasteboardType(type)) else { return .failed }
            case .file:
                if !plainText, recorder.containsOriginalFiles(clip) {
                    return await finish(.written, clip: clip, touches: touches)
                }
                if plainText {
                    urls = clip.fileURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
                } else {
                    let change = pasteboard.changeCount
                    pasteTarget = NSWorkspace.shared.frontmostApplication
                    urls = try await filesForPaste(clip)
                    guard pasteboard.changeCount == change else {
                        return .notice("剪切板已变化，请重新选择要粘贴的文件")
                    }
                }
                if urls.count < clip.fileURLs.count {
                    outcome = .missingFiles(missing: clip.fileURLs.count - urls.count, total: clip.fileURLs.count)
                }
                if urls.isEmpty { return outcome }
                if plainText {
                    item.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
                    urls = []
                }
            }
        } catch is CancellationError {
            return .notice("未授权读取视频")
        } catch is VideoAccessError {
            return .notice("无法读取视频，请从原应用另存后复制")
        } catch {
            log.error("read clip for paste failed: \(error, privacy: .public)")
            return .failed
        }

        pasteboard.clearContents()
        let ok = urls.isEmpty ? pasteboard.writeObjects([item]) : pasteboard.writeObjects(urls as [NSURL])
        recorder.ignoreCurrentChange()
        guard ok else { return .failed }
        let result = await finish(outcome, clip: clip, touches: touches)
        if let target = pasteTarget, !target.isActive {
            return .notice("文件已复制，请回到目标应用按 ⌘V")
        }
        return result
    }

    private func filesForPaste(_ clip: Clip) async throws -> [URL] {
        var authorized: URL?
        var requested = Set<String>()
        while true {
            do {
                return try await store.filesForPaste(clip, authorized: authorized)
            } catch let error as VideoAccessError {
                guard requested.insert(error.url.path).inserted else { throw error }
                authorized = try await selectVideo(error)
            }
        }
    }

    private func selectVideo(_ error: VideoAccessError) async throws -> URL {
        let original = error.url
        let target = NSWorkspace.shared.frontmostApplication
        let panel = NSOpenPanel()
        panel.directoryURL = original.deletingLastPathComponent()
        panel.nameFieldStringValue = original.lastPathComponent
        panel.message = "Mochi 无法读取原视频。请选择「\(original.lastPathComponent)」，允许保存一份副本用于粘贴。删除历史记录时会一起删除副本。"
        panel.prompt = "允许读取"
        NSApp.activate()
        let response = panel.runModal()
        if let target, target != .current {
            target.activate()
            try await Task.sleep(for: .milliseconds(100))
        }
        guard response == .OK, let url = panel.url else { throw CancellationError() }
        guard error.matches(url) else { throw error }
        return url
    }

    private func finish(_ outcome: Outcome, clip: Clip, touches: Bool) async -> Outcome {
        guard touches else { return outcome }
        do {
            try await store.touch(id: clip.id)
        } catch {
            log.error("touch failed: \(error, privacy: .public)")
        }
        return outcome
    }

    /// 替用户按 ⌘V。面板收起以后前台应用本来就是激活的，等一下让键盘焦点回到它的窗口再发。
    /// 给了 `pid`（⌥↵ 粘贴且不关闭面板）就直接发给那个进程：面板还开着、拿着键盘，发到系统的事件流里会落到面板上。
    func sendPasteKeystroke(to pid: pid_t? = nil) async {
        guard !isQuiet else {
            print("paster: 不发 ⌘V（调试脚本）\(pid.map { "，目标进程 \($0)" } ?? "")")
            return
        }
        try? await Task.sleep(for: .milliseconds(pid == nil ? 30 : 50))
        let source = CGEventSource(stateID: .combinedSessionState)
        let key = CGKeyCode(kVK_ANSI_V)
        for keyDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: keyDown)
            // 明着设成只有 ⌘：用户这时可能还按着 ⇧、⌥、⌃（⌃⌘↵、⌥↵），不能变成别的组合。
            event?.flags = .maskCommand
            if let pid {
                event?.postToPid(pid)
            } else {
                event?.post(tap: .cghidEventTap)
            }
        }
    }
}
