import AppKit

/// SSH on a Mac, through its own `ssh` command and this Mac's key in ~/.ssh. A saved password reaches
/// ssh by ssh starting Convoy as its askpass program; it is never written anywhere or put on a command line.
final class MacSSHTransport: SSHTransport {
    func probe(_ target: SSHTarget) -> SSHState {
        SSHAccess.probe(target)
    }

    func installKey(on target: SSHTarget, serverID: String) -> Bool {
        SSHAccess.ensureKey()
        return SSHAccess.run(
            "/usr/bin/ssh-copy-id", ["-o", "StrictHostKeyChecking=accept-new", "-o", "NumberOfPasswordPrompts=1", target.destination],
            askingPasswordFor: serverID
        ).succeeded
    }

    func unlockDisk(_ target: SSHTarget, serverID: String) -> DiskUnlock {
        // One password prompt, so a wrong password costs one of the Mac's limited attempts, not several.
        let result = SSHAccess.run(
            "/usr/bin/ssh",
            [
                "-o", "StrictHostKeyChecking=accept-new", "-o", "PubkeyAuthentication=no", "-o", "NumberOfPasswordPrompts=1",
                "-o", "PreferredAuthentications=keyboard-interactive,password", "-o", "ConnectTimeout=8", target.destination, "true",
            ],
            askingPasswordFor: serverID)
        if result.output.localizedCaseInsensitiveContains("successfully unlocked") { return .unlocked }
        return result.output.contains("Permission denied") ? .refused : .failed
    }

    func tunnel(to target: SSHTarget, port: UInt16) -> SSHTunnel? {
        guard let localPort = ScreenSharingLogin.freeLocalPort() else { return nil }
        let tunnel = Process()
        tunnel.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        tunnel.arguments = [
            "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes", "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ConnectTimeout=8", "-N", "-L", "\(localPort):localhost:\(port)", target.destination,
        ]
        tunnel.standardOutput = FileHandle.nullDevice
        tunnel.standardError = FileHandle.nullDevice
        guard (try? tunnel.run()) != nil else { return nil }
        return SSHTunnel(localPort: localPort) { tunnel.terminate() }
    }

    var opensSessions: Bool { true }

    /// A new terminal window, in whichever app this Mac opens ssh links with.
    func openSession(_ target: SSHTarget) {
        var link = URLComponents()
        link.scheme = "ssh"
        link.user = target.user
        link.host = target.host
        if let url = link.url { NSWorkspace.shared.open(url) }
    }

    /// Without a saved password a terminal window asks for it once, or Screen Sharing opens to log in.
    func withoutSavedPassword(_ action: SSHAction, server: KnownServer, target: SSHTarget) {
        switch action {
        case .setUp:
            SSHAccess.runInTerminal(named: "Set up SSH to \(server.name)", script: """
                ls ~/.ssh/id_*.pub >/dev/null 2>&1 || ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519 -q
                ssh-copy-id -o StrictHostKeyChecking=accept-new \(SSHAccess.quoted(target.destination)) \\
                    && echo && echo "Done: this Mac can now reach \(server.name) over SSH without a password."
                """)
        case .unlockDisk:
            SSHAccess.runInTerminal(named: "Unlock \(server.name)", script: """
                echo "Enter the login password for \(target.user) on \(server.name) to unlock its disk."
                ssh -o StrictHostKeyChecking=accept-new -o PubkeyAuthentication=no \(SSHAccess.quoted(target.destination)) true
                echo && echo "If the password was right, \(server.name) is now starting up and will be at its login window in a minute or two."
                """)
        case .logIn:
            SSHAccess.openScreenSharing(target)
        }
    }

    /// Screen Sharing opens so the password can be typed by hand.
    func logInCouldNotConnect(_ server: KnownServer, target: SSHTarget) {
        SSHAccess.openScreenSharing(target)
    }
}

/// What only a Mac does over SSH: commands for AI agents, restarting, and answering ssh's password question.
extension SSHAccess {
    static let platformTransport: SSHTransport = MacSSHTransport()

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

    /// Copies a file or folder between this Mac and a server with this Mac's key, `sending` from here
    /// to there or fetching from there to here. A folder replaces what is at the other path, as a copy
    /// does, never landing inside it; a relative remote path is in the account's home folder; missing
    /// folders on the receiving side are made. Blocks; call off the main queue.
    static func copy(local: String, remote: String, sending: Bool, on server: KnownServer) -> (status: Int32, output: String)? {
        guard let target = target(for: server) else { return nil }
        // The remote path goes through the remote shell, so it is quoted (spaces, quotes).
        let folder: Bool
        if sending {
            var isFolder: ObjCBool = false
            folder = FileManager.default.fileExists(atPath: local, isDirectory: &isFolder) && isFolder.boolValue
            let parent = (remote as NSString).deletingLastPathComponent
            if !parent.isEmpty, run("mkdir -p " + quoted(parent), on: server, timeoutSeconds: 30)?.status != 0 {
                return (1, "Could not make \(parent) on \(server.name)")
            }
        } else {
            folder = run("test -d " + quoted(remote), on: server, timeoutSeconds: 30)?.status == 0
            try? FileManager.default.createDirectory(
                atPath: (local as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        }
        // A trailing slash on a folder makes rsync fill the destination with its contents.
        let slash = folder ? "/" : ""
        let there = "\(target.destination):" + quoted(remote + slash)
        let ssh = "ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
        let ends = sending ? [local + slash, there] : [there, local + slash]
        let result = run("/usr/bin/rsync", ["-a", "--delete", "-e", ssh] + ends, timeoutSeconds: 600)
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
    static func openScreenSharing(_ target: Target) {
        var link = URLComponents()
        link.scheme = "vnc"
        link.user = target.user
        link.host = target.host
        if let url = link.url { NSWorkspace.shared.open(url) }
    }

    fileprivate static func probe(_ target: Target) -> State {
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
    fileprivate static func ensureKey() {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        let keys = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        guard !keys.contains(where: { $0.hasPrefix("id_") && $0.hasSuffix(".pub") }) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = run("/usr/bin/ssh-keygen", ["-t", "ed25519", "-N", "", "-f", folder.appendingPathComponent("id_ed25519").path, "-q"])
    }

    /// Runs a command and waits for it. `askingPasswordFor` has ssh ask Convoy for that server's
    /// saved password: Convoy, started by ssh with `CONVOY_ASKPASS_SERVER` set, reads it from the
    /// keychain and prints it, so it is never written anywhere or put on a command line.
    fileprivate static func run(_ tool: String, _ arguments: [String], askingPasswordFor serverID: String? = nil) -> (succeeded: Bool, output: String) {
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
    fileprivate static func runInTerminal(named name: String, script: String) {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/Convoy")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name.replacingOccurrences(of: "/", with: "-") + ".command")
        let text = "#!/bin/zsh\n" + script + "\n"
        guard (try? text.write(to: file, atomically: true, encoding: .utf8)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        NSWorkspace.shared.open(file)
    }

    static func quoted(_ text: String) -> String {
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
