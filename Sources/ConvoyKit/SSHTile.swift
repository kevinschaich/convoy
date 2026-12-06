import SwiftUI

/// What SSH can do for a server, for its tile: one button, or a note when there is nothing to press.
/// A server Convoy cannot reach that refuses this Mac's key is most likely waiting for its disk to be
/// unlocked after a restart; one Convoy can reach just needs the key put on it.
final class SSHTileState: ObservableObject {
    @Published private(set) var title: String?
    /// An SF Symbol for the button.
    @Published private(set) var symbol = "terminal"
    @Published private(set) var note = ""
    @Published private(set) var help = ""
    private(set) var action: (() -> Void)?
    private let server: KnownServer
    /// Whether Convoy can reach the server now: a Mac Convoy cannot reach that refuses the key is
    /// waiting to be unlocked; one it can reach only needs the key.
    var isOnline: Bool {
        didSet { if isOnline != oldValue { update() } }
    }
    private var observer: NSObjectProtocol?

    init(server: KnownServer, isOnline: Bool) {
        self.server = server
        self.isOnline = isOnline
        update()
        observer = NotificationCenter.default.addObserver(forName: SSHAccess.changed, object: nil, queue: .main) {
            [weak self] _ in self?.update()
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func update() {
        let access = SSHAccess.shared
        let server = self.server
        var title: String?
        var symbol = "terminal"
        var note = ""
        action = nil
        switch access.state(of: server) {
        case nil: break
        case .checking?: note = "Checking SSH…"
        case .ready?:
            // Nothing to press where no app can open an SSH session, so the tile says SSH works and why
            // there is no button, rather than the Set Up button just going away.
            if access.transport.opensSessions {
                title = "New SSH Session"
                action = { access.openSession(server) }
            } else {
                note = "SSH works · get Blink or Termius for sessions"
            }
        case .atLoginWindow?:
            title = "Log In"
            symbol = "person.crop.circle"
            note = "At its login window"
            action = { access.logIn(server) }
        case .needsKey?:
            title = isOnline ? "Set Up SSH" : "Unlock Disk"
            symbol = isOnline ? "key" : "lock.open"
            action = isOnline ? { access.setUp(server) } : { access.unlockDisk(server) }
        case .remoteLoginOff?: note = "Remote Login is off"
        case .unreachable?: note = isOnline ? "Not reachable over SSH" : ""
        case .note(let text)?: note = text
        }
        self.title = title
        self.symbol = symbol
        self.note = note
        help = title != "Log In" ? ""
            : SavedPasswords.has(server.id) ? "Logs \(server.name) in with its saved password"
            : "Asks for \(server.name)'s password to log in at its login window"
    }
}

/// What SSH can do for a server, as a Liquid Glass button over the corner of its live picture, where
/// the glass has the picture to show through. `act` runs the button's action, after the host has done
/// what it must first (a Mac closes its menu).
struct SSHTileButton: View {
    @ObservedObject var ssh: SSHTileState
    var act: ((() -> Void)?) -> Void

    var body: some View {
        if let title = ssh.title, let action = ssh.action {
            // Drawn here rather than with the system's button style: a Mac menu is never the key window,
            // and the system draws its buttons faded there.
            Button { act(action) } label: {
                Label(title, systemImage: ssh.symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .darkGlass()
            }
            .buttonStyle(.plain)
            .help(ssh.help)
        }
    }
}

private extension View {
    /// Dark Liquid Glass in a capsule, on macOS 26 and iOS 26; a dark translucent capsule before.
    @ViewBuilder func darkGlass() -> some View {
        if #available(macOS 26.0, iOS 26.0, *) {
            glassEffect(.regular.tint(.black.opacity(0.35)).interactive(), in: .capsule)
                .environment(\.colorScheme, .dark)
        } else {
            background(.black.opacity(0.55), in: Capsule())
        }
    }
}
