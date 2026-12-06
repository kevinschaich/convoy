import SwiftTerm
import UIKit

/// An SSH session in Convoy itself: a full-screen terminal (SwiftTerm) on a login shell on the server,
/// signed in with this device's own key, so no other app is needed. Hold to select (drag while holding to
/// select more), then Copy; Paste is on the keyboard's row and in the same menu. Links open with a tap.
final class TerminalViewController: UIViewController, TerminalViewDelegate, UIEditMenuInteractionDelegate {
    private let target: SSHTarget
    private let terminal = TerminalView(frame: .zero)
    private let queue = DispatchQueue(label: "convoy.terminal")
    private var session: SSHSession?
    private var shell: SSHShell?
    private var ended = false
    private lazy var editMenu = UIEditMenuInteraction(delegate: self)
    private var selectionAnchor: Position?
    private var controlButton: UIButton?

    /// The terminal in a navigation controller of its own, full screen, with the host as its title.
    static func presented(for target: SSHTarget) -> UIViewController {
        let navigation = UINavigationController(rootViewController: TerminalViewController(target: target))
        navigation.modalPresentationStyle = .fullScreen
        navigation.overrideUserInterfaceStyle = .dark
        return navigation
    }

    private init(target: SSHTarget) {
        self.target = target
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = target.host.hasSuffix(".local") ? String(target.host.dropLast(6)) : target.host
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            systemItem: .done, primaryAction: UIAction { [weak self] _ in self?.end() })
        view.backgroundColor = Self.background

        terminal.translatesAutoresizingMaskIntoConstraints = false
        terminal.terminalDelegate = self
        let size: CGFloat = traitCollection.userInterfaceIdiom == .pad ? 14 : 12.5
        terminal.font = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        terminal.nativeBackgroundColor = Self.background
        terminal.nativeForegroundColor = UIColor(white: 0.9, alpha: 1)
        terminal.caretColor = .systemBlue
        terminal.selectedTextBackgroundColor = UIColor.systemBlue.withAlphaComponent(0.45)
        terminal.installColors(Self.palette)
        terminal.linkHighlightMode = .always
        terminal.linkColor = UIColor(red: 0.45, green: 0.68, blue: 1, alpha: 1)
        terminal.inputAccessoryView = makeKeyRow()
        view.addSubview(terminal)

        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            terminal.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 10),
            terminal.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -10),
            terminal.topAnchor.constraint(equalTo: guide.topAnchor, constant: 6),
            terminal.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -4),
        ])

        // Selecting is ours: SwiftTerm's long press shows UIMenuController's menu, which iOS no longer draws.
        for gesture in terminal.gestureRecognizers ?? [] where gesture is UILongPressGestureRecognizer {
            gesture.isEnabled = false
        }
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
        hold.minimumPressDuration = 0.35
        terminal.addGestureRecognizer(hold)
        terminal.addInteraction(editMenu)
        // A tap on a web address the shell printed opens it: SwiftTerm finds plain addresses only under a
        // hovering pointer, which a finger never is. A tap elsewhere ends a selection.
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        terminal.addGestureRecognizer(tap)

        NotificationCenter.default.addObserver(
            forName: .terminalViewControlModifierReset, object: terminal, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.showControl(false) } }

        terminal.feed(text: "\u{1b}[2mConnecting to \(target.destination)…\u{1b}[0m\r\n")
        connect()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        terminal.becomeFirstResponder()
    }

    // MARK: the session

    private func connect() {
        let size = terminal.terminalDimensions
        let target = self.target
        queue.async { [weak self] in
            do {
                let session = try SSHSession.open(target, signIn: .key)
                let feeder = self?.terminal.feedSender
                let shell = try session.shell(
                    cols: max(size.cols, 20), rows: max(size.rows, 5),
                    output: { bytes in feeder?.feed(byteArray: bytes[...]) },
                    closed: { DispatchQueue.main.async { self?.shellEnded() } })
                DispatchQueue.main.async {
                    guard let self, !self.ended else { return shell.close() }
                    self.session = session
                    self.shell = shell
                    let now = self.terminal.terminalDimensions
                    if now != size { shell.resize(cols: now.cols, rows: now.rows) }
                }
            } catch {
                DispatchQueue.main.async {
                    self?.terminal.feed(text: "\r\n\u{1b}[31mCould not open a session on \(target.host): \(Self.describe(error))\u{1b}[0m\r\n")
                }
            }
        }
    }

    private static func describe(_ error: Error) -> String {
        switch error as? SSHSession.Failure {
        case .refused?: return "it refused this device's key (Set Up SSH on its tile)."
        case .connectionRefused?: return "Remote Login is off."
        case .hostKeyChanged?: return "its SSH host key has changed."
        default: return "it could not be reached."
        }
    }

    private func shellEnded() {
        guard !ended else { return }
        terminal.feed(text: "\r\n\u{1b}[2m[Session ended]\u{1b}[0m\r\n")
        shell = nil
    }

    private func end() {
        ended = true
        let shell = self.shell, session = self.session
        queue.async {
            shell?.close()
            session?.close()
        }
        dismiss(animated: true)
    }

    // MARK: selecting, copying, pasting

    /// The buffer position under a point of the terminal.
    private func position(at point: CGPoint) -> Position? {
        let snapshot = terminal.terminalStateSnapshot()
        let dimensions = snapshot.dimensions
        guard dimensions.cols > 0, dimensions.rows > 0, terminal.bounds.width > 0 else { return nil }
        let col = min(max(Int(point.x / (terminal.bounds.width / CGFloat(dimensions.cols))), 0), dimensions.cols - 1)
        let row = min(max(Int(point.y / (terminal.bounds.height / CGFloat(dimensions.rows))), 0), dimensions.rows - 1)
        return Position(col: col, row: snapshot.viewportRow + row)
    }

    @objc private func held(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: terminal)
        guard let here = position(at: point) else { return }
        switch gesture.state {
        case .began:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            let word = wordBounds(at: here)
            selectionAnchor = word.start
            terminal.setSelectionRange(start: word.start, end: word.end)
        case .changed:
            guard let anchor = selectionAnchor else { return }
            let forward = (here.row, here.col) >= (anchor.row, anchor.col)
            terminal.setSelectionRange(start: forward ? anchor : here, end: forward ? here : anchor)
        case .ended:
            selectionAnchor = nil
            editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
        default:
            selectionAnchor = nil
        }
    }

    /// The word (a run of characters that are not spaces) under a position, or just that position.
    private func wordBounds(at position: Position) -> (start: Position, end: Position) {
        let snapshot = terminal.terminalStateSnapshot()
        let screenRow = position.row - snapshot.viewportRow
        guard let text = terminal.visibleRowsText(screenRow..<(screenRow + 1)).first else { return (position, position) }
        let characters = Array(text)
        guard characters.indices.contains(position.col), characters[position.col] != " " else { return (position, position) }
        var start = position.col, end = position.col
        while start > 0, characters[start - 1] != " " { start -= 1 }
        while end < characters.count - 1, characters[end + 1] != " " { end += 1 }
        return (Position(col: start, row: position.row), Position(col: end, row: position.row))
    }

    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        var items: [UIMenuElement] = []
        if terminal.hasActiveSelection {
            items.append(UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in self?.copySelection() })
        }
        if UIPasteboard.general.hasStrings {
            items.append(UIAction(title: "Paste", image: UIImage(systemName: "doc.on.clipboard")) { [weak self] _ in self?.pasteClipboard() })
        }
        items.append(UIAction(title: "Select All", image: UIImage(systemName: "selection.pin.in.out")) { [weak self] _ in
            guard let self else { return }
            self.terminal.selectAll(nil)
            self.editMenu.presentEditMenu(with: configuration)
        })
        return UIMenu(children: items)
    }

    private func copySelection() {
        if let text = terminal.getSelection(), !text.isEmpty {
            UIPasteboard.general.string = text.replacingOccurrences(of: #" +\n"#, with: "\n", options: .regularExpression)
        }
        terminal.clearSelection()
    }

    private func pasteClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        terminal.clearSelection()
        terminal.pasteText(text)
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        if terminal.hasActiveSelection {
            terminal.clearSelection()
            return
        }
        let dimensions = terminal.terminalDimensions
        guard dimensions.cols > 0, dimensions.rows > 0, terminal.bounds.width > 0 else { return }
        let point = gesture.location(in: terminal)
        let row = Int(point.y / (terminal.bounds.height / CGFloat(dimensions.rows)))
        let col = Int(point.x / (terminal.bounds.width / CGFloat(dimensions.cols)))
        if let url = Self.link(in: terminal.visibleRowsText(0..<dimensions.rows), row: row, col: col, width: dimensions.cols) {
            UIApplication.shared.open(url)
        }
    }

    /// The web address at a row and column of the screen, joining the rows a long address wraps over.
    static func link(in rows: [String], row: Int, col: Int, width: Int) -> URL? {
        guard rows.indices.contains(row) else { return nil }
        // A row filled to the last column runs on into the next one.
        var first = row, last = row
        while first > 0, rows[first - 1].count >= width { first -= 1 }
        while last < rows.count - 1, rows[last].count >= width { last += 1 }
        let text = rows[first...last].map { $0.padding(toLength: width, withPad: " ", startingAt: 0) }.joined()
        let offset = (row - first) * width + col
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        for match in detector.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) {
            guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { continue }
            if NSLocationInRange(offset, match.range) { return url }
        }
        return nil
    }

    // MARK: the row of keys over the keyboard

    private func makeKeyRow() -> UIView {
        let bar = UIInputView(frame: CGRect(x: 0, y: 0, width: 100, height: 48), inputViewStyle: .keyboard)
        bar.allowsSelfSizing = true
        let control = key("ctrl") { [weak self] in
            guard let self else { return }
            self.terminal.controlModifier.toggle()
            self.showControl(self.terminal.controlModifier)
        }
        controlButton = control
        let keys: [UIView] = [
            key("esc") { [weak self] in self?.terminal.send(txt: "\u{1b}") },
            key("tab") { [weak self] in self?.terminal.send(txt: "\t") },
            control,
            key(symbol: "arrow.left") { [weak self] in self?.terminal.sendKeyLeft() },
            key(symbol: "arrow.down") { [weak self] in self?.terminal.sendKeyDown() },
            key(symbol: "arrow.up") { [weak self] in self?.terminal.sendKeyUp() },
            key(symbol: "arrow.right") { [weak self] in self?.terminal.sendKeyRight() },
            key(symbol: "doc.on.clipboard", label: "Paste") { [weak self] in self?.pasteClipboard() },
        ]
        let hide = key(symbol: "keyboard.chevron.compact.down", label: "Hide keyboard") { [weak self] in
            _ = self?.terminal.resignFirstResponder()
        }
        let row = UIStackView(arrangedSubviews: keys)
        row.spacing = 6
        row.distribution = .fillEqually
        let line = UIStackView(arrangedSubviews: [row, hide])
        line.spacing = 10
        line.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: bar.layoutMarginsGuide.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: bar.layoutMarginsGuide.trailingAnchor),
            line.topAnchor.constraint(equalTo: bar.topAnchor, constant: 6),
            line.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -6),
            hide.widthAnchor.constraint(equalToConstant: 44),
        ])
        return bar
    }

    private func key(_ title: String? = nil, symbol: String? = nil, label: String? = nil, action: @escaping () -> Void) -> UIButton {
        var configuration = Glass.button()
        configuration.cornerStyle = .medium
        configuration.baseForegroundColor = .label
        if let title {
            configuration.attributedTitle = AttributedString(
                title, attributes: AttributeContainer([.font: UIFont.systemFont(ofSize: 14, weight: .medium)]))
        }
        if let symbol {
            configuration.image = UIImage(
                systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        }
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 2, bottom: 6, trailing: 2)
        let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in action() })
        button.accessibilityLabel = label ?? title ?? symbol
        return button
    }

    private func showControl(_ on: Bool) {
        guard var configuration = controlButton?.configuration else { return }
        configuration.baseBackgroundColor = on ? .tintColor : nil
        configuration.baseForegroundColor = on ? .white : .label
        controlButton?.configuration = configuration
    }

    // MARK: colours

    private static let background = UIColor(red: 0.07, green: 0.07, blue: 0.08, alpha: 1)

    /// The 16 ANSI colours, softened for a dark background (black, red, green, yellow, blue, magenta,
    /// cyan, white, then their bright versions).
    private static let palette: [SwiftTerm.Color] = [
        0x1d1f21, 0xe06c75, 0x98c379, 0xe5c07b, 0x61afef, 0xc678dd, 0x56b6c2, 0xd0d0d0,
        0x5c6370, 0xff7b86, 0xb5e890, 0xffd68a, 0x82c4ff, 0xdf9bf0, 0x7fd8e2, 0xffffff,
    ].map { hex in
        SwiftTerm.Color(red: UInt16((hex >> 16) & 0xff) * 257, green: UInt16((hex >> 8) & 0xff) * 257, blue: UInt16(hex & 0xff) * 257)
    }

    // MARK: TerminalViewDelegate

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        let shell = self.shell
        queue.async { shell?.write(data) }
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        let shell = self.shell
        queue.async { shell?.resize(cols: newCols, rows: newRows) }
    }

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if let url = URL(string: link), ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
            UIApplication.shared.open(url)
        }
    }

    func clipboardCopy(source: TerminalView, content: Data) {
        if let text = String(data: content, encoding: .utf8) { UIPasteboard.general.string = text }
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
