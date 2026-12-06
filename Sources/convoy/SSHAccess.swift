import AppKit

/// SSH from this Mac to the servers it knows: whether it works without a password, setting that up,
/// opening a session in the Mac's own terminal app, and unlocking a server's disk after a restart.
///
/// On macOS 26 an Apple silicon Mac with FileVault and Remote Login waits after a restart with a
/// small SSH server of its own. It takes a FileVault user's password, not a key, unlocks the disk and
/// hangs up, and the Mac goes on to its login window. So a server that took this Mac's key before
/// but now refuses it, while Convoy cannot reach it, is most likely waiting there.
/// Use from the main queue.
final class SSHAccess {
    static let shared = SSHAccess()
    /// Posted when any server's state changes.
    static let changed = Notification.Name("ConvoySSHChanged")

    enum State: Equatable {
        case checking
        /// Logs in with this Mac's key, no password asked, and someone is logged in at its screen.
        case ready
        /// Logs in with this Mac's key, but its screen is at the login window, so Convoy is not running there.
        case atLoginWindow
        /// Answers, but does not take this Mac's key.
        case needsKey
        case remoteLoginOff
        case unreachable
        /// Something under way or just finished, in words for the tile.
        case note(String)
    }

    struct Target {
        var user: String
        var host: String
        var destination: String { "\(user)@\(host)" }
    }

    private(set) var states: [String: State] = [:]
    /// When each server's disk was unlocked: for a few minutes after, while it starts up, it answers
    /// nothing or refuses keys, and that is shown as starting up rather than as a problem.
    private var unlockedAt: [String: Date] = [:]
    /// Servers to log in to by themselves once they reach their login window, after Unlock Disk.
    private var logInWhenReady: Set<String> = []
    private var checkedAt: [String: Date] = [:]
    private var busy: Set<String> = []
    private let work = DispatchQueue(label: "convoy.ssh", attributes: .concurrent)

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
                let state = Self.probe(target)
                DispatchQueue.main.async {
                    guard !self.busy.contains(server.id) else { return }
                    self.set(self.startingUp(server.id, state), for: server.id)
                    if state == .atLoginWindow, self.logInWhenReady.remove(server.id) != nil { self.logIn(server) }
                }
            }
        }
    }

    /// A new terminal window logged in to the server, in whichever app this Mac opens ssh links with.
    func openSession(_ server: KnownServer) {
        guard let target = Self.target(for: server) else { return }
        var link = URLComponents()
        link.scheme = "ssh"
        link.user = target.user
        link.host = target.host
        if let url = link.url { NSWorkspace.shared.open(url) }
    }

    /// Puts this Mac's key on the server. With the server's password saved in Convoy this happens by
    /// itself; otherwise a terminal window asks for the password once.
    func setUp(_ server: KnownServer) {
        guard let target = Self.target(for: server) else { return }
        guard SavedPasswords.has(server.id) else {
            runInTerminal(named: "Set up SSH to \(server.name)", script: """
                ls ~/.ssh/id_*.pub >/dev/null 2>&1 || ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519 -q
                ssh-copy-id -o StrictHostKeyChecking=accept-new \(Self.quoted(target.destination)) \\
                    && echo && echo "Done: this Mac can now reach \(server.name) over SSH without a password."
                """)
            return
        }
        begin(server.id, "Setting up SSH…")
        work.async {
            Self.ensureKey()
            let result = Self.run(
                "/usr/bin/ssh-copy-id", ["-o", "StrictHostKeyChecking=accept-new", "-o", "NumberOfPasswordPrompts=1", target.destination],
                askingPasswordFor: server.id)
            let state = Self.probe(target)
            DispatchQueue.main.async {
                self.end(server.id, state == .ready || state == .atLoginWindow ? state : .note(result.succeeded ? "SSH set up, but it still asks for a password" : "Could not set up SSH"))
            }
        }
    }

    /// Unlocks the disk of a server waiting after a restart. With its password saved in Convoy this
    /// happens by itself, trying once; otherwise a terminal window asks for the password.
    func unlockDisk(_ server: KnownServer) {
        guard let target = Self.target(for: server, preferLocal: true) else { return }
        guard SavedPasswords.has(server.id) else {
            runInTerminal(named: "Unlock \(server.name)", script: """
                echo "Enter the login password for \(target.user) on \(server.name) to unlock its disk."
                ssh -o StrictHostKeyChecking=accept-new -o PubkeyAuthentication=no \(Self.quoted(target.destination)) true
                echo && echo "If the password was right, \(server.name) is now starting up and will be at its login window in a minute or two."
                """)
            return
        }
        begin(server.id, "Unlocking the disk…")
        work.async {
            // One password prompt, so a wrong password costs one of the Mac's limited attempts, not several.
            let result = Self.run(
                "/usr/bin/ssh",
                [
                    "-o", "StrictHostKeyChecking=accept-new", "-o", "PubkeyAuthentication=no", "-o", "NumberOfPasswordPrompts=1",
                    "-o", "PreferredAuthentications=keyboard-interactive,password", "-o", "ConnectTimeout=8", target.destination, "true",
                ],
                askingPasswordFor: server.id)
            let unlocked = result.output.localizedCaseInsensitiveContains("successfully unlocked")
            let note = unlocked
                ? "Disk unlocked; it will be at its login window in a minute or two"
                : result.output.contains("Permission denied") ? "The saved password did not unlock the disk" : "Could not unlock the disk"
            DispatchQueue.main.async {
                guard unlocked else {
                    self.end(server.id, .note(note))
                    return
                }
                self.unlockedAt[server.id] = Date()
                self.logInWhenReady.insert(server.id)
                self.end(server.id, .note(Self.startingUpNote))
                self.followStartUp(server, checksLeft: 24)
            }
        }
    }

    /// Logs a server in at its login window with its saved password, typed through its own Screen
    /// Sharing, invisibly. One attempt. Without a saved password, or if that fails to connect, macOS
    /// Screen Sharing opens instead so it can be typed by hand.
    func logIn(_ server: KnownServer) {
        guard let target = Self.target(for: server, preferLocal: true) else { return }
        guard let password = SavedPasswords.password(for: server.id) else {
            openScreenSharing(server)
            return
        }
        begin(server.id, "Logging in…")
        work.async {
            let problem = ScreenSharingLogin.logIn(user: target.user, host: target.host, password: password)
            // The session takes a few seconds to start after the password is accepted.
            var state = Self.probe(target)
            for _ in 0..<10 where problem == nil && state == .atLoginWindow {
                sleep(1)
                state = Self.probe(target)
            }
            DispatchQueue.main.async {
                if state == .ready {
                    self.end(server.id, .ready)
                    return
                }
                self.end(server.id, .note(problem ?? "The saved password did not log it in"))
                if problem != nil { self.openScreenSharing(server) }
            }
        }
    }

    /// Runs a shell command on a server as its account, with this Mac's key, and returns its exit
    /// status and what it printed. Given the account's password, it runs as root through sudo, which
    /// reads the password from standard input, as restart does: never a file or a command line.
    /// Blocks; call off the main queue.
    static func run(
        _ command: String, on server: KnownServer, timeoutSeconds: Double, sudoPassword: String? = nil
    ) -> (status: Int32, output: String)? {
        guard let target = target(for: server) else { return nil }
        let remote = sudoPassword == nil ? command : "sudo -S -p '' /bin/sh -c " + quoted(command)
        let result = run(
            "/usr/bin/ssh",
            [
                "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "StrictHostKeyChecking=accept-new", "-o", "LogLevel=ERROR",
                target.destination, remote,
            ],
            input: sudoPassword.map { $0 + "\n" }, timeoutSeconds: timeoutSeconds)
        return (result.status, result.output)
    }

    /// Restarts a server with its saved password. Where macOS can, it restarts the way updates do,
    /// coming back unlocked and logged in (`fdesetup authrestart`); otherwise it restarts plainly and
    /// its disk then needs unlocking. Returns what happened. Blocks; call off the main queue.
    static func restart(_ server: KnownServer) -> String {
        guard let target = target(for: server) else { return "\(server.name) has no SSH account known" }
        guard let password = SavedPasswords.password(for: server.id) else {
            return "\(server.name)'s password is not saved in Convoy (Remember Password in its viewer window)"
        }
        func escaped(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }
        // sudo reads the password's line; the rest reaches fdesetup, which reads the account from it.
        let input = password + "\n" + """
            <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>\
            <key>Username</key><string>\(escaped(target.user))</string>\
            <key>Password</key><string>\(escaped(password))</string></dict></plist>
            """
        let command = """
            sudo -S -p '' sh -c 'if [ "$(fdesetup supportsauthrestart)" = true ] && fdesetup isactive >/dev/null; \
            then echo coming-back-logged-in; fdesetup authrestart -delayminutes 0 -inputplist; \
            else echo plain-restart; shutdown -r now; fi'
            """
        let result = run(
            "/usr/bin/ssh", ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", target.destination, command], input: input,
            timeoutSeconds: 30)
        if result.output.contains("coming-back-logged-in") {
            return "\(server.name) is restarting and will come back unlocked and logged in, usually within two minutes"
        }
        if result.output.contains("plain-restart") {
            return "\(server.name) is restarting; after it comes back, its disk needs unlocking (unlock_disk)"
        }
        if result.output.contains("incorrect password") || result.output.contains("Sorry, try again") {
            return "\(server.name) refused the saved password for sudo"
        }
        return "Could not restart \(server.name): \(result.output.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))"
    }

    /// Opens macOS Screen Sharing to a server, to log in at its login window.
    func openScreenSharing(_ server: KnownServer) {
        guard let target = Self.target(for: server, preferLocal: true) else { return }
        var link = URLComponents()
        link.scheme = "vnc"
        link.user = target.user
        link.host = target.host
        if let url = link.url { NSWorkspace.shared.open(url) }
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

    private static func probe(_ target: Target) -> State {
        let result = run(
            "/usr/bin/ssh",
            [
                "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ConnectionAttempts=1",
                "-o", "StrictHostKeyChecking=accept-new", "-o", "LogLevel=ERROR", target.destination,
                // Who is at the screen: root while it shows the login window.
                "stat -f %Su /dev/console",
            ])
        if result.succeeded {
            let atScreen = result.output.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
            return atScreen == "root" ? .atLoginWindow : .ready
        }
        if result.output.contains("Permission denied") { return .needsKey }
        if result.output.contains("Connection refused") { return .remoteLoginOff }
        if result.output.contains("Host key verification failed") || result.output.contains("HOST IDENTIFICATION HAS CHANGED") {
            return .note("Its SSH host key has changed")
        }
        return .unreachable
    }

    /// Makes this Mac an SSH key if it has none.
    private static func ensureKey() {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        let keys = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        guard !keys.contains(where: { $0.hasPrefix("id_") && $0.hasSuffix(".pub") }) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = run("/usr/bin/ssh-keygen", ["-t", "ed25519", "-N", "", "-f", folder.appendingPathComponent("id_ed25519").path, "-q"])
    }

    /// Runs a command and waits for it. `askingPasswordFor` has ssh ask Convoy for that server's
    /// saved password: Convoy, started by ssh with `CONVOY_ASKPASS_SERVER` set, reads it from the
    /// keychain and prints it, so it is never written anywhere or put on a command line.
    private static func run(_ tool: String, _ arguments: [String], askingPasswordFor serverID: String? = nil) -> (succeeded: Bool, output: String) {
        let result = run(tool, arguments, askingPasswordFor: serverID, timeoutSeconds: 120)
        return (result.status == 0, result.output)
    }

    /// Runs a command, giving it `input` on standard input, and stops it after `timeoutSeconds`.
    private static func run(
        _ tool: String, _ arguments: [String], askingPasswordFor serverID: String? = nil, input: String? = nil,
        timeoutSeconds: Double
    ) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        if let serverID, let convoy = Bundle.main.executablePath {
            environment["SSH_ASKPASS"] = convoy
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment["CONVOY_ASKPASS_SERVER"] = serverID
            environment["DISPLAY"] = ":0"
        }
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        let feed = input.map { _ in Pipe() }
        process.standardInput = feed ?? FileHandle.nullDevice
        guard (try? process.run()) != nil else { return (-1, "") }
        if let feed, let input {
            feed.fileHandleForWriting.write(Data(input.utf8))
            try? feed.fileHandleForWriting.close()
        }
        let stopper = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds, execute: stopper)
        // Read as it comes, so a chatty command cannot fill the pipe and stall; keep at most 200 kB.
        var data = Data()
        while case let chunk = output.fileHandleForReading.availableData, !chunk.isEmpty {
            if data.count < 200_000 { data.append(chunk.prefix(200_000 - data.count)) }
        }
        process.waitUntilExit()
        stopper.cancel()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// Opens a script in this Mac's terminal app, as double-clicking a .command file does.
    private func runInTerminal(named name: String, script: String) {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/Convoy")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name.replacingOccurrences(of: "/", with: "-") + ".command")
        let text = "#!/bin/zsh\n" + script + "\n"
        guard (try? text.write(to: file, atomically: true, encoding: .utf8)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        NSWorkspace.shared.open(file)
    }

    private static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// When ssh starts Convoy to ask for a password: prints the saved one if the question is for a
    /// password, and nothing otherwise. Returns false when this process was not started for that.
    static func answerPasswordQuestion() -> Bool {
        guard let serverID = ProcessInfo.processInfo.environment["CONVOY_ASKPASS_SERVER"] else { return false }
        let question = CommandLine.arguments.dropFirst().joined(separator: " ")
        guard question.localizedCaseInsensitiveContains("password"), let password = SavedPasswords.password(for: serverID) else {
            exit(1)
        }
        print(password)
        return true
    }
}
