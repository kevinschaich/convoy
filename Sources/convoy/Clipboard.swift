import AppKit

/// Mirrors plain text between the two pasteboards, so a copy on one side can be pasted on the other.
final class ClipboardSync {
    private let send: (Data) -> Void
    private var lastChangeCount = NSPasteboard.general.changeCount
    private var timer: Timer?

    init(send: @escaping (Data) -> Void) {
        self.send = send
    }

    /// Call on the main thread.
    func start(sendCurrent: Bool) {
        timer?.invalidate()
        lastChangeCount = NSPasteboard.general.changeCount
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
            let pasteboard = NSPasteboard.general
            guard pasteboard.string(forType: .string) != text else { return }
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            self.lastChangeCount = pasteboard.changeCount
        }
    }

    private func poll() {
        guard NSPasteboard.general.changeCount != lastChangeCount else { return }
        sendPasteboard()
    }

    private func sendPasteboard() {
        lastChangeCount = NSPasteboard.general.changeCount
        guard let text = NSPasteboard.general.string(forType: .string), text.utf8.count < 8_000_000 else { return }
        send(Data(text.utf8))
    }
}
