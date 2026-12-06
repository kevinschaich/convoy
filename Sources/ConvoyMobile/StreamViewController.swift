import SwiftUI
import UIKit

/// A server's screen filling this iPhone's or iPad's. A bar at the top, which tucks itself away, has
/// the server's name with what is going on under it, and the keyboard, stream info and settings.
final class StreamViewController: UIViewController {
    private let session: ViewerSession
    private let streamView = StreamView()
    private let keyboardField = KeyboardField()
    private lazy var dropHandler = FileDropHandler(session: session, view: streamView)
    private lazy var offeredFiles = OfferedFilesCard(session: session)
    private let infoPanel = UIHostingController(rootView: StreamInfoPanel(readings: StreamReadings()))

    private let bar = UIVisualEffectView(effect: Glass.surface)
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let lockIcon = UIImageView(image: UIImage(systemName: "lock.fill"))
    private let handle = UIButton(type: .system)
    private let statusView = UIVisualEffectView(effect: Glass.surface)
    private let statusLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var hideBarWork: DispatchWorkItem?
    private var resizeWork: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []
    private var started = false
    /// The request last sent, so a rotation that changes nothing sends nothing.
    private var lastRequest: StreamRequest?

    private var showsStreamInfo: Bool {
        get { ViewerSettings.showsStreamInfo }
        set { ViewerSettings.showsStreamInfo = newValue }
    }

    /// Set to show one app on the server, sized to this screen, instead of its whole screen.
    private let app: PinnedApp?

    init(server: KnownServer, app: PinnedApp? = nil) {
        session = ViewerSession(server: server)
        session.unlocksScreen = app == nil
        self.app = app
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
        modalTransitionStyle = .crossDissolve
    }

    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        overrideUserInterfaceStyle = .dark
        view.addSubview(streamView)
        view.addSubview(keyboardField)
        streamView.onInput = { [weak self] event in self?.session.send(event) }
        streamView.mayTakeKeyboard = { [weak self] in self?.keyboardField.isFirstResponder != true }
        keyboardField.onInput = { [weak self] event in self?.session.send(event) }
        keyboardField.onPresses = { [weak self] presses, down in self?.streamView.handle(presses, down: down) ?? false }
        keyboardField.onHide = { [weak self] in self?.hideKeyboard() }

        // As wide as the screen allows, so a narrow one shows fewer readings; touches pass through it.
        addChild(infoPanel)
        let panel = infoPanel.view!
        panel.backgroundColor = .clear
        panel.isUserInteractionEnabled = false
        panel.translatesAutoresizingMaskIntoConstraints = false
        infoPanel.sizingOptions = .intrinsicContentSize
        view.addSubview(panel)
        infoPanel.didMove(toParent: self)
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            panel.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            panel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
        ])
        panel.isHidden = !showsStreamInfo
        makeStatus()
        makeBar()
        makeFileTransfer()

        session.request = { [weak self] in self?.currentRequest ?? StreamRequest(mode: .display, pixelWidth: 0, pixelHeight: 0, framesPerSecond: 60) }
        session.displayName = { [weak self] in self?.display?.name }
        session.onChange = { [weak self] in self?.sessionChanged() }
        session.onStream = { [weak self] description in
            guard let self else { return }
            self.streamView.videoSize = CGSize(width: description.pixelWidth, height: description.pixelHeight)
            // Showing one app brings it to the front on the Mac, so the keyboard and taps reach it.
            if self.app != nil { self.session.connection?.activateApp() }
            self.streamView.desktopPointWidth = CGFloat(self.display.map { $0.chosenSize(in: self.session.settings).pointWidth } ?? 0)
        }
        sessionChanged()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        startSession()
        showBar()
        // iOS freezes an app in the background, so the session lets the Mac go meanwhile rather than
        // keep a display made for a viewer that cannot look at it, and connects again on return.
        let scene = view.window?.windowScene
        observers.append(NotificationCenter.default.addObserver(forName: UIScene.didEnterBackgroundNotification, object: scene, queue: .main) {
            [weak self] _ in
            self?.streamView.releaseModifiers()
            self?.session.stop()
        })
        observers.append(NotificationCenter.default.addObserver(forName: UIScene.willEnterForegroundNotification, object: scene, queue: .main) {
            [weak self] _ in self?.startSession()
        })
    }

    private func startSession() {
        lastRequest = currentRequest
        session.start(in: streamView, renderer: streamView.renderer, fallback: streamView.fallbackLayer.sampleBufferRenderer)
        streamView.becomeFirstResponder()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Clear of the sensor housing and rounded corners at the sides, edge to edge above and below.
        let insets = view.safeAreaInsets
        streamView.frame = view.bounds.inset(by: UIEdgeInsets(top: 0, left: insets.left, bottom: 0, right: insets.right))
        guard started, let request = currentRequest, request != lastRequest else { return }
        // A window being resized or a device turning lays out many times; the Mac remakes its display
        // once, for the size it settles at.
        resizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let request = self.currentRequest, request != self.lastRequest else { return }
            self.lastRequest = request
            self.session.refreshRequest()
        }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    // MARK: what to ask for

    private var display: ViewerDisplay? {
        guard let screen = view.window?.screen, streamView.bounds.width > 0 else { return nil }
        return ViewerDisplay(screen: screen, bounds: streamView.bounds)
    }

    private var currentRequest: StreamRequest? {
        guard let display else { return nil }
        guard let app else { return display.request(with: session.settings) }
        // The app's window is asked to be the size of this screen, whichever way the device is held.
        let scale = view.window?.screen.nativeScale ?? 2
        let pixels = (Int(streamView.bounds.width * scale) & ~1, Int(streamView.bounds.height * scale) & ~1)
        return display.request(with: session.settings, app: (app.bundleID, pixels))
    }

    // MARK: session

    private func sessionChanged() {
        titleLabel.text = app?.name ?? session.hostName
        subtitleLabel.text = app == nil || !session.status.isEmpty
            ? session.subtitle : [session.hostName, session.subtitle].filter { !$0.isEmpty }.joined(separator: " • ")
        lockIcon.isHidden = !session.isEncrypted
        if session.readings.pixelWidth > 0 { infoPanel.rootView = StreamInfoPanel(readings: session.readings) }
        // The middle of the screen says what is going on until there is a picture to look at.
        statusLabel.text = session.status
        statusView.isHidden = !session.isWaiting
        if session.status.hasPrefix("Connecting") || session.status.hasPrefix("Measuring") {
            spinner.startAnimating()
        } else {
            spinner.stopAnimating()
        }
    }

    // MARK: files

    private func makeFileTransfer() {
        streamView.addInteraction(UIDropInteraction(delegate: dropHandler))
        offeredFiles.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(offeredFiles)
        NSLayoutConstraint.activate([
            offeredFiles.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            offeredFiles.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
            offeredFiles.widthAnchor.constraint(lessThanOrEqualToConstant: 340),
        ])
        offeredFiles.onPresent = { [weak self] picker in self?.present(picker, animated: true) }
        session.onDragOffer = { [weak self] files in self?.streamView.remoteDrag = files }
        streamView.onDragOut = { [weak self] files in
            self?.session.callOffServerDrag()
            self?.offeredFiles.offer(files)
        }
    }

    // MARK: the bar

    private func makeBar() {
        Glass.shape(bar)
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)

        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .white
        subtitleLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        subtitleLabel.textColor = UIColor(white: 1, alpha: 0.6)
        subtitleLabel.lineBreakMode = .byTruncatingTail
        let titles = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        titles.axis = .vertical
        titles.spacing = 1
        lockIcon.tintColor = UIColor(white: 1, alpha: 0.6)
        lockIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        lockIcon.accessibilityLabel = "Encrypted"
        lockIcon.setContentHuggingPriority(.required, for: .horizontal)

        let close = barButton("xmark", label: "Close") { [weak self] in self?.close() }
        let keyboard = barButton("keyboard", label: "Keyboard") { [weak self] in self?.toggleKeyboard() }
        let info = barButton("info.circle", label: "Stream Info") { [weak self] in self?.toggleStreamInfo() }
        let settings = barButton("slider.horizontal.3", label: "Settings", action: nil)
        settings.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.settingsItems() ?? [])
        }])
        settings.showsMenuAsPrimaryAction = true

        let row = UIStackView(arrangedSubviews: [close, titles, lockIcon, keyboard, info, settings])
        row.alignment = .center
        row.spacing = 8
        row.setCustomSpacing(14, after: titles)
        row.isLayoutMarginsRelativeArrangement = true
        row.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 6)
        row.translatesAutoresizingMaskIntoConstraints = false
        bar.contentView.addSubview(row)

        var handleConfiguration = Glass.button()
        handleConfiguration.image = UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
        handleConfiguration.baseForegroundColor = .white
        handleConfiguration.cornerStyle = .capsule
        handle.configuration = handleConfiguration
        handle.accessibilityLabel = "Show Controls"
        handle.addAction(UIAction { [weak self] _ in self?.showBar() }, for: .primaryActionTriggered)
        handle.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(handle)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: bar.contentView.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: bar.contentView.trailingAnchor),
            row.topAnchor.constraint(equalTo: bar.contentView.topAnchor),
            row.bottomAnchor.constraint(equalTo: bar.contentView.bottomAnchor),
            bar.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            bar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            bar.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, constant: -24),
            bar.widthAnchor.constraint(greaterThanOrEqualToConstant: 340),
            titles.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
            handle.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            handle.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
            handle.widthAnchor.constraint(equalToConstant: 56),
            handle.heightAnchor.constraint(equalToConstant: 30),
        ])
    }

    private func barButton(_ symbol: String, label: String, action: (() -> Void)?) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))
        configuration.baseForegroundColor = .white
        let button = UIButton(configuration: configuration)
        if let action {
            button.addAction(UIAction { [weak self] _ in
                action()
                self?.scheduleBarHide()
            }, for: .primaryActionTriggered)
        }
        button.accessibilityLabel = label
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 40), button.heightAnchor.constraint(equalToConstant: 40),
        ])
        return button
    }

    private func showBar() {
        UIView.animate(withDuration: 0.2) {
            self.bar.alpha = 1
            self.handle.alpha = 0
        }
        scheduleBarHide()
    }

    /// The bar tucks itself away after a few seconds, leaving a small handle to bring it back.
    private func scheduleBarHide() {
        hideBarWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            UIView.animate(withDuration: 0.3) {
                self?.bar.alpha = 0
                self?.handle.alpha = 1
            }
        }
        hideBarWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }

    private func makeStatus() {
        Glass.shape(statusView, radius: 20)
        statusView.isUserInteractionEnabled = false
        statusView.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = .systemFont(ofSize: 15, weight: .medium)
        statusLabel.textColor = .white
        statusLabel.numberOfLines = 0
        statusLabel.textAlignment = .center
        spinner.color = .white
        spinner.hidesWhenStopped = true
        let stack = UIStackView(arrangedSubviews: [spinner, statusLabel])
        stack.spacing = 10
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        statusView.contentView.addSubview(stack)
        view.addSubview(statusView)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: statusView.contentView.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: statusView.contentView.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: statusView.contentView.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: statusView.contentView.bottomAnchor, constant: -14),
            statusView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            statusView.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.8),
        ])
    }

    // MARK: actions

    private func close() {
        observers.forEach(NotificationCenter.default.removeObserver)
        hideKeyboard()
        streamView.releaseModifiers()
        session.stop()
        dismiss(animated: true)
    }

    private func toggleKeyboard() {
        if keyboardField.isFirstResponder {
            hideKeyboard()
        } else {
            keyboardField.becomeFirstResponder()
        }
    }

    private func hideKeyboard() {
        guard keyboardField.isFirstResponder else { return }
        keyboardField.resignFirstResponder()
        streamView.becomeFirstResponder()
    }

    private func toggleStreamInfo() {
        showsStreamInfo.toggle()
        infoPanel.view.isHidden = !showsStreamInfo
    }

    private func settingsItems() -> [UIMenuElement] {
        var extraItems: [SettingsMenuItem] = []
        if app == nil, let frontApp = session.frontApp {
            let pinned = PinnedApp(bundleID: frontApp.bundleID, name: frontApp.name)
            let serverID = session.server.id
            extraItems.append(SettingsMenuItem(
                title: "Pin \(frontApp.name)", detail: "Shows it on its own from the list of Macs", symbol: "pin",
                isOn: AppPins.isPinned(pinned, on: serverID)
            ) { AppPins.toggle(frontApp, on: serverID) })
        }
        if streamView.zoom > 1 {
            extraItems.append(SettingsMenuItem(title: "Show Whole Screen", symbol: "arrow.down.right.and.arrow.up.left") {
                [weak self] in UIView.animate(withDuration: 0.2) { self?.streamView.resetZoom() }
            })
        }
        let sections = session.settingsMenu(
            for: display, extraItems: extraItems,
            askForPassword: { [weak self] in self?.askForPassword() },
            toggleStreamInfo: { [weak self] in self?.toggleStreamInfo() },
            applied: { [weak self] in self?.settingsApplied() })
        return sections.map { section in
            UIMenu(title: section.title ?? "", options: .displayInline, children: section.items.map { item in
                let action = UIAction(
                    title: item.title, subtitle: item.detail, image: item.symbol.flatMap { UIImage(systemName: $0) },
                    state: item.isOn ? .on : .off
                ) { _ in item.action?() }
                if !item.isEnabled || item.action == nil { action.attributes = .disabled }
                return action
            })
        }
    }

    /// A choice in the settings menu was applied: the request it made is the one now in use.
    private func settingsApplied() {
        lastRequest = currentRequest
        streamView.desktopPointWidth = CGFloat(display.map { $0.chosenSize(in: session.settings).pointWidth } ?? 0)
    }

    /// Asks once for the server's login password and keeps it in the keychain; from then on it is typed
    /// at the server's lock screen whenever that is showing.
    private func askForPassword() {
        let prompt = session.passwordPrompt
        let alert = UIAlertController(title: prompt.title, message: prompt.message, preferredStyle: .alert)
        alert.addTextField { field in
            field.isSecureTextEntry = true
            field.placeholder = prompt.placeholder
            field.textContentType = .password
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: prompt.confirm, style: .default) { [weak self, weak alert] _ in
            guard let password = alert?.textFields?.first?.text, !password.isEmpty else { return }
            _ = self?.session.rememberPassword(password)
            self?.streamView.becomeFirstResponder()
        })
        present(alert, animated: true)
    }
}
