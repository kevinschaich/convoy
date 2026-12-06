#if os(macOS)
import AppKit

private typealias SystemPasteboard = NSPasteboard
#else
import UIKit

private typealias SystemPasteboard = UIPasteboard
#endif

/// Mirrors plain text between the two pasteboards, so a copy on one side can be pasted on the other.
final class ClipboardSync {
    private let send: (Data) -> Void
    private var lastChangeCount = SystemPasteboard.general.changeCount
    private var timer: Timer?

    init(send: @escaping (Data) -> Void) {
        self.send = send
    }

    /// Call on the main thread.
    func start(sendCurrent: Bool) {
        timer?.invalidate()
        lastChangeCount = SystemPasteboard.general.changeCount
        if sendCurrent { sendPasteboard() }
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.poll()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func receive(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            guard ClipboardSync.text != text else { return }
            ClipboardSync.text = text
            self.lastChangeCount = SystemPasteboard.general.changeCount
        }
    }

    private func poll() {
        guard SystemPasteboard.general.changeCount != lastChangeCount else { return }
        sendPasteboard()
    }

    private func sendPasteboard() {
        lastChangeCount = SystemPasteboard.general.changeCount
        guard let text = ClipboardSync.text, text.utf8.count < 8_000_000 else { return }
        send(Data(text.utf8))
    }

    /// The pasteboard's text. On an iPhone or iPad reading it shows the system's paste notice, so it
    /// is read only when the pasteboard says it holds text.
    private static var text: String? {
        get {
            #if os(macOS)
            return NSPasteboard.general.string(forType: .string)
            #else
            return UIPasteboard.general.hasStrings ? UIPasteboard.general.string : nil
            #endif
        }
        set {
            #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(newValue ?? "", forType: .string)
            #else
            UIPasteboard.general.string = newValue
            #endif
        }
    }
}
