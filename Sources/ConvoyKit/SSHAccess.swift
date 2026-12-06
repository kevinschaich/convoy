import Foundation

/// How a device talks SSH: a Mac through its own `ssh` command, an iPhone or iPad through Apple's
/// SwiftNIO SSH. Everything else about SSH is decided once, in `SSHAccess`. Every method blocks; call
/// off the main queue unless it says otherwise.
protocol SSHTransport: AnyObject {
    /// Whether this device's key logs in, and who is at the screen.
    func probe(_ target: SSHTarget) -> SSHState
    /// Puts this device's key on the server, signing in once with its saved password.
    func installKey(on target: SSHTarget, serverID: String) -> Bool
    /// Gives a server waiting after a restart its saved password, once.
    func unlockDisk(_ target: SSHTarget, serverID: String) -> DiskUnlock
    /// A tunnel from a port on this device to `port` on the server, with this device's key.
    func tunnel(to target: SSHTarget, port: UInt16) -> SSHTunnel?
    /// Opens an interactive session in another app. On the main queue.
    func openSession(_ target: SSHTarget)
    /// Whether `openSession` has an app to open it in.
    var opensSessions: Bool { get }
    /// What to do when an action needs the server's password and none is saved. On the main queue.
    func withoutSavedPassword(_ action: SSHAction, server: KnownServer, target: SSHTarget)
    /// Logging in through Screen Sharing could not even connect. On the main queue.
    func logInCouldNotConnect(_ server: KnownServer, target: SSHTarget)
}

struct SSHTarget {
    var user: String
    var host: String
    var destination: String { "\(user)@\(host)" }
}

enum SSHState: Equatable {
    case checking
    /// Logs in with this device's key, no password asked, and someone is logged in at its screen.
    case ready
    /// Logs in with this device's key, but its screen is at the login window, so Convoy is not running there.
    case atLoginWindow
    /// Answers, but does not take this device's key.
    case needsKey
    case remoteLoginOff
    case unreachable
    /// Something under way or just finished, in words for the tile.
    case note(String)
}

enum SSHAction {
    case setUp, unlockDisk, logIn
}

enum DiskUnlock {
    case unlocked
    /// The server said the password was wrong.
    case refused
    case failed
}

/// A tunnel to a port on a server, open until `close` is called.
struct SSHTunnel {
    var localPort: UInt16
    var close: () -> Void
}

/// SSH from this device to the servers it knows: whether it works without a password, setting that
/// up, opening a session in a terminal app, unlocking a server's disk after a restart and logging it in.
///
/// On macOS 26 an Apple silicon Mac with FileVault and Remote Login waits after a restart with a
/// small SSH server of its own. It takes a FileVault user's password, not a key, unlocks the disk and
/// hangs up, and the Mac goes on to its login window. So a server that took this device's key before
/// but now refuses it, while Convoy cannot reach it, is most likely waiting there.
/// Use from the main queue.
final class SSHAccess {
    static let shared = SSHAccess(transport: SSHAccess.platformTransport)
    /// Posted when any server's state changes.
    static let changed = Notification.Name("ConvoySSHChanged")

    typealias State = SSHState
    typealias Target = SSHTarget

    let transport: SSHTransport
    private(set) var states: [String: State] = [:]
    /// When each server's disk was unlocked: for a few minutes after, while it starts up, it answers
    /// nothing or refuses keys, and that is shown as starting up rather than as a problem.
    private var unlockedAt: [String: Date] = [:]
    /// Servers to log in to by themselves once they reach their login window, after Unlock Disk.
    private var logInWhenReady: Set<String> = []
    private var checkedAt: [String: Date] = [:]
    private var busy: Set<String> = []
    private let work = DispatchQueue(label: "convoy.ssh", attributes: .concurrent)

    init(transport: SSHTransport) {
        self.transport = transport
    }

    func state(of server: KnownServer) -> State? {
        Self.target(for: server) == nil ? nil : states[server.id] ?? .checking
    }

    /// Where to reach a server: the account Convoy runs as there, at the address it last answered
    /// from. `preferLocal` passes over Tailscale addresses, which do not exist before the disk is unlocked.
    static func target(for server: KnownServer, preferLocal: Bool = false) -> Target? {
        guard let user = server.sshUser, !user.isEmpty else { return nil }
        let hosts = server.addresses.compactMap { $0.split(separator: ":").first.map(String.init) }
        let local = hosts.first { !ServerDirectory.isTailscale($0) }
        guard let host = (preferLocal ? local : nil) ?? hosts.first else { return nil }
        return Target(user: user, host: host)
    }

    /// Checks each server not checked in the last `seconds`, in the background.
    func check(_ servers: [KnownServer], unlessCheckedWithin seconds: TimeInterval = 0) {
        for server in servers {
            guard let target = Self.target(for: server), !busy.contains(server.id),
                Date().timeIntervalSince(checkedAt[server.id] ?? .distantPast) >= seconds
            else { continue }
            checkedAt[server.id] = Date()
            if states[server.id] == nil { set(.checking, for: server.id) }
            work.async {
                let state = self.transport.probe(target)
                DispatchQueue.main.async {
                    guard !self.busy.contains(server.id) else { return }
                    self.set(self.startingUp(server.id, state), for: server.id)
                    if state == .atLoginWindow, self.logInWhenReady.remove(server.id) != nil { self.logIn(server) }
                }
            }
        }
    }

    /// A new terminal session logged in to the server, in an app that opens ssh links.
    func openSession(_ server: KnownServer) {
        guard let target = Self.target(for: server) else { return }
        transport.openSession(target)
    }

    /// Puts this device's key on the server, with its saved password.
    func setUp(_ server: KnownServer) {
        guard let target = Self.target(for: server) else { return }
        guard SavedPasswords.has(server.id) else {
            transport.withoutSavedPassword(.setUp, server: server, target: target)
            return
        }
        begin(server.id, "Setting up SSH…")
        work.async {
            let installed = self.transport.installKey(on: target, serverID: server.id)
            let state = self.transport.probe(target)
            DispatchQueue.main.async {
                let worked = state == .ready || state == .atLoginWindow
                self.end(server.id, worked ? state : .note(installed ? "SSH set up, but it still asks for a password" : "Could not set up SSH"))
            }
        }
    }

    /// Unlocks the disk of a server waiting after a restart with its saved password, trying once, so
    /// a wrong password costs one of the Mac's limited attempts, not several.
    func unlockDisk(_ server: KnownServer) {
        guard let target = Self.target(for: server, preferLocal: true) else { return }
        guard SavedPasswords.has(server.id) else {
            transport.withoutSavedPassword(.unlockDisk, server: server, target: target)
            return
        }
        begin(server.id, "Unlocking the disk…")
        work.async {
            let result = self.transport.unlockDisk(target, serverID: server.id)
            DispatchQueue.main.async {
                switch result {
                case .refused:
                    self.end(server.id, .note("The saved password did not unlock the disk"))
                case .failed:
                    self.end(server.id, .note("Could not unlock the disk"))
                case .unlocked:
                    self.unlockedAt[server.id] = Date()
                    self.logInWhenReady.insert(server.id)
                    self.end(server.id, .note(Self.startingUpNote))
                    self.followStartUp(server, checksLeft: 24)
                }
            }
        }
    }

    /// Logs a server in at its login window with its saved password, typed through its own Screen
    /// Sharing over an SSH tunnel, invisibly. One attempt.
    func logIn(_ server: KnownServer) {
        guard let target = Self.target(for: server, preferLocal: true) else { return }
        guard let password = SavedPasswords.password(for: server.id) else {
            transport.withoutSavedPassword(.logIn, server: server, target: target)
            return
        }
        begin(server.id, "Logging in…")
        work.async {
            var problem: String? = "Could not open an SSH tunnel"
            if let tunnel = self.transport.tunnel(to: target, port: 5900) {
                problem = ScreenSharingLogin.logIn(user: target.user, password: password, throughLocalPort: tunnel.localPort)
                tunnel.close()
            }
            // The session takes a few seconds to start after the password is accepted.
            var state = self.transport.probe(target)
            for _ in 0..<10 where problem == nil && state == .atLoginWindow {
                sleep(1)
                state = self.transport.probe(target)
            }
            DispatchQueue.main.async {
                if state == .ready {
                    self.end(server.id, .ready)
                    return
                }
                self.end(server.id, .note(problem ?? "The saved password did not log it in"))
                if problem != nil { self.transport.logInCouldNotConnect(server, target: target) }
            }
        }
    }

    // MARK: helpers

    private static let startingUpNote = "Disk unlocked, starting up…"

    /// Looks at a server every 10 seconds while it starts up, until it can be logged in to.
    private func followStartUp(_ server: KnownServer, checksLeft: Int) {
        guard checksLeft > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            self.check([server])
            let state = self.states[server.id]
            if state != .ready, state != .atLoginWindow { self.followStartUp(server, checksLeft: checksLeft - 1) }
        }
    }

    private func startingUp(_ id: String, _ state: State) -> State {
        guard let unlocked = unlockedAt[id], Date().timeIntervalSince(unlocked) < 300 else { return state }
        switch state {
        case .unreachable, .needsKey: return .note(Self.startingUpNote)
        default: return state
        }
    }

    private func set(_ state: State, for id: String) {
        guard states[id] != state else { return }
        states[id] = state
        NotificationCenter.default.post(name: SSHAccess.changed, object: nil)
    }

    private func begin(_ id: String, _ note: String) {
        busy.insert(id)
        set(.note(note), for: id)
    }

    private func end(_ id: String, _ state: State) {
        busy.remove(id)
        checkedAt[id] = Date()
        set(state, for: id)
    }
}
