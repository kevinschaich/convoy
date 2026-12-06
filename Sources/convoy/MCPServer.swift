import AppKit
import Network

/// Lets AI agents use the servers this Mac knows, through the Model Context Protocol: see each
/// screen, click, type and press keys there, run commands over SSH, restart, unlock and log in.
///
/// It answers MCP's HTTP transport on this Mac only (127.0.0.1), at a path holding a random token, so
/// nothing else on the network and no web page can reach it. Requests are JSON-RPC; each gets a plain
/// JSON reply, which the transport allows instead of a stream.
final class MCPServer {
    static let shared = MCPServer()
    static let port: UInt16 = 48230

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "convoy.mcp")

    /// The address to give an agent. The token is made once and kept.
    var address: String {
        "http://127.0.0.1:\(MCPServer.port)/mcp/\(token)"
    }

    private var token: String {
        if let saved = UserDefaults.standard.string(forKey: "mcpToken") { return saved }
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let created = bytes.map { String(format: "%02x", $0) }.joined()
        UserDefaults.standard.set(created, forKey: "mcpToken")
        return created
    }

    func start() {
        guard listener == nil, let port = NWEndpoint.Port(rawValue: MCPServer.port) else { return }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        parameters.acceptLocalOnly = true
        guard let listener = try? NWListener(using: parameters) else { return }
        let path = "/mcp/" + token
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            HTTPExchange(connection: connection, path: path).read()
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }
}

/// One HTTP request and its reply, then the connection closes.
private final class HTTPExchange {
    private let connection: NWConnection
    private let path: String
    private var received = Data()

    init(connection: NWConnection, path: String) {
        self.connection = connection
        self.path = path
    }

    func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] data, _, finished, error in
            if let data { received.append(data) }
            if let request = parse() {
                DispatchQueue.global(qos: .userInitiated).async { self.answer(request) }
            } else if finished || error != nil || received.count > 8 << 20 {
                connection.cancel()
            } else {
                read()
            }
        }
    }

    private struct Request {
        var method: String
        var target: String
        var headers: [String: String]
        var body: Data
    }

    private func parse() -> Request? {
        guard let end = received.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: received[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = head.first?.split(separator: " ") ?? []
        guard start.count >= 2 else { return Request(method: "", target: "", headers: [:], body: Data()) }
        var headers: [String: String] = [:]
        for line in head.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = received[end.upperBound...]
        guard body.count >= length else { return nil }
        return Request(method: String(start[0]), target: String(start[1]), headers: headers, body: Data(body.prefix(length)))
    }

    private func answer(_ request: Request) {
        // A web page in a browser on this Mac could otherwise reach it (DNS rebinding).
        if let origin = request.headers["origin"], !origin.hasPrefix("http://127.0.0.1"), !origin.hasPrefix("http://localhost") {
            return reply(403, "")
        }
        guard request.target.split(separator: "?").first.map(String.init) == path else { return reply(404, "") }
        guard request.method == "POST" else { return reply(405, "", extra: "Allow: POST\r\n") }
        guard let message = try? JSONSerialization.jsonObject(with: request.body) else {
            return reply(400, MCPProtocol.encode(MCPProtocol.error(id: NSNull(), code: -32700, message: "Not JSON")))
        }
        if let batch = message as? [[String: Any]] {
            let replies = batch.compactMap(MCPProtocol.handle)
            return replies.isEmpty ? reply(202, "") : reply(200, MCPProtocol.encode(replies))
        }
        guard let single = message as? [String: Any] else { return reply(400, "") }
        guard let response = MCPProtocol.handle(single) else { return reply(202, "") }
        reply(200, MCPProtocol.encode(response))
    }

    private func reply(_ status: Int, _ body: String, extra: String = "") {
        let reason = [200: "OK", 202: "Accepted", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed"][status] ?? ""
        let bytes = Data(body.utf8)
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(bytes.count)\r\n"
            + extra + "Connection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + bytes, completion: .contentProcessed { [connection] _ in connection.cancel() })
    }
}

/// JSON-RPC messages of MCP, and the tools.
private enum MCPProtocol {
    static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    static func encode(_ value: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    static func error(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    /// The reply to a message, or nil for a notification, which gets none.
    static func handle(_ message: [String: Any]) -> [String: Any]? {
        guard let id = message["id"] else { return nil }
        let method = message["method"] as? String ?? ""
        let parameters = message["params"] as? [String: Any] ?? [:]
        let result: [String: Any]
        switch method {
        case "initialize":
            let asked = parameters["protocolVersion"] as? String ?? ""
            result = [
                "protocolVersion": versions.contains(asked) ? asked : versions[1],
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "convoy", "title": "Convoy", "version": "1"],
                "instructions": instructions,
            ]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": tools]
        case "tools/call":
            let name = parameters["name"] as? String ?? ""
            let arguments = parameters["arguments"] as? [String: Any] ?? [:]
            result = MCPTools.call(name, arguments)
        default:
            return error(id: id, code: -32601, message: "Unknown method \(method)")
        }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static let instructions = """
        Convoy reaches the Macs listed by list_machines. Name a Mac by its name in every other tool.
        screenshot shows its main display; positions for click, move_mouse, drag and scroll are pixels in \
        the latest screenshot of that Mac, from its top-left. Tools that act on the screen return a new \
        screenshot unless you pass screenshot: false. Give type_text and press_keys an app to bring it to \
        the front first, so the input cannot land in another app. run_command runs a shell command there: \
        over SSH in the account's login shell by default; with as: "root" through sudo; with in: "desktop" \
        inside the session at the Mac's screen, where the keychain is open and apps can be scripted. If a \
        Mac does not answer after a restart, it is probably waiting for its disk to be unlocked: \
        unlock_disk, then log_in if it stops at its login window.
        """

    private static let machine: [String: Any] = ["type": "string", "description": "The Mac's name, as list_machines gives it"]
    private static let position: [String: Any] = ["type": "number", "description": "Pixels in the latest screenshot"]
    private static let wantsScreenshot: [String: Any] = [
        "type": "boolean", "description": "Return a screenshot afterwards (default true)",
    ]
    private static let frontApp: [String: Any] = [
        "type": "string",
        "description": "An app's name, such as Terminal: brought to the front first, and nothing is sent unless it is in front",
    ]

    private static func tool(_ name: String, _ description: String, _ properties: [String: Any] = [:], required: [String] = []) -> [String: Any] {
        var all: [String: Any] = ["machine": machine]
        for (key, value) in properties { all[key] = value }
        let needed = name == "list_machines" ? required : ["machine"] + required
        if name == "list_machines" { all = properties }
        return ["name": name, "description": description, "inputSchema": ["type": "object", "properties": all, "required": needed]]
    }

    static let tools: [[String: Any]] = [
        tool("list_machines", "The Macs Convoy knows: whether each is online, whether this Mac can reach it over SSH, and its state."),
        tool("screenshot", "A picture of the Mac's main display as it is now."),
        tool(
            "click", "Clicks at a point.",
            [
                "x": position, "y": position,
                "button": ["type": "string", "enum": ["left", "right", "middle"], "description": "Default left"],
                "count": ["type": "integer", "description": "1 for a click, 2 for a double-click, 3 for a triple-click"],
                "screenshot": wantsScreenshot,
            ], required: ["x", "y"]),
        tool("move_mouse", "Moves the pointer to a point, as for hovering.", ["x": position, "y": position, "screenshot": wantsScreenshot], required: ["x", "y"]),
        tool(
            "drag", "Presses the left button at one point, moves to another and lets go.",
            ["from_x": position, "from_y": position, "to_x": position, "to_y": position, "screenshot": wantsScreenshot],
            required: ["from_x", "from_y", "to_x", "to_y"]),
        tool(
            "scroll", "Scrolls at a point.",
            [
                "x": position, "y": position,
                "down": ["type": "number", "description": "Pixels to scroll down; negative scrolls up"],
                "right": ["type": "number", "description": "Pixels to scroll right; negative scrolls left"],
                "screenshot": wantsScreenshot,
            ], required: ["x", "y"]),
        tool(
            "type_text", "Types text into whatever has the keyboard focus, or into an app brought to the front first.",
            ["text": ["type": "string"], "app": frontApp, "screenshot": wantsScreenshot], required: ["text"]),
        tool(
            "press_keys", "Presses a key or a combination, such as \"return\", \"escape\", \"cmd+space\", \"cmd+shift+4\" or \"ctrl+c\".",
            ["keys": ["type": "string"], "app": frontApp, "screenshot": wantsScreenshot], required: ["keys"]),
        tool(
            "run_command", "Runs a shell command on the Mac and returns its exit status and output.",
            [
                "command": ["type": "string"],
                "as": [
                    "type": "string", "enum": ["user", "root"],
                    "description": "user (default): the Mac's account. root: through sudo, with the password saved in Convoy",
                ],
                "in": [
                    "type": "string", "enum": ["ssh", "desktop"],
                    "description": """
                        ssh (default): over SSH, in the account's login shell. desktop: inside the session at the \
                        Mac's screen, as a login item runs, where the login keychain is open and apps such as \
                        Messages can be scripted; needs the account logged in at the screen
                        """,
                ],
                "timeout_seconds": ["type": "number", "description": "Stop it after this long (default 60, at most 600)"],
            ], required: ["command"]),
        tool(
            "copy_file", "Copies a file or folder between this Mac and that Mac over SSH.",
            [
                "local_path": ["type": "string", "description": "An absolute path on this Mac"],
                "remote_path": ["type": "string", "description": "A path on that Mac; a relative one is in its account's home folder"],
                "direction": [
                    "type": "string", "enum": ["send", "fetch"],
                    "description": "send (default): from this Mac to that one. fetch: from that Mac to this one",
                ],
            ], required: ["local_path", "remote_path"]),
        tool(
            "messages_agent",
            """
                Sets up, changes or reads the Mac's Messages agent: people text that Mac over iMessage and an AI agent \
                there (Claude Code's CLI, or a script that runs it) answers, one conversation carried on across texts. \
                It reads Messages' database and sends with AppleScript, so it works with the screen locked. With only \
                machine given it reports how it is set up and its latest log lines. Convoy there needs Full Disk Access.
                """,
            [
                "handles": [
                    "type": "array", "items": ["type": "string"],
                    "description": "Phone numbers (+14155550123) or Apple ID emails allowed to text it; anyone else is ignored",
                ],
                "command": ["type": "string", "description": "The agent's command on that Mac, e.g. ~/.local/bin/claude or a wrapper script"],
                "directory": ["type": "string", "description": "The folder its turns run in (default the home folder)"],
                "enabled": ["type": "boolean", "description": "false turns it off and keeps its setup"],
            ]),
        tool("restart", "Restarts the Mac. Where it can, it comes back unlocked and logged in by itself. Needs its password saved in Convoy."),
        tool("unlock_disk", "After a restart, unlocks a FileVault disk over SSH with the saved password, then logs in."),
        tool("log_in", "Logs the Mac in at its login window with the saved password."),
        tool("unlock_screen", "Types the saved password at the Mac's lock screen."),
        tool("lock_screen", "Locks the Mac's screen now, as Lock Screen in its Apple menu does (turning the display off may not lock it)."),
    ]
}

/// What each tool does.
private enum MCPTools {
    static func call(_ name: String, _ arguments: [String: Any]) -> [String: Any] {
        if name == "list_machines" { return text(listMachines()) }
        guard let wanted = arguments["machine"] as? String else { return failure("Name a machine") }
        guard let server = find(wanted) else { return failure("No Mac called \(wanted); list_machines lists them") }
        let x = number(arguments["x"]), y = number(arguments["y"])
        switch name {
        case "screenshot":
            return screenshot(of: server)
        case "click":
            let button = ["left": 0, "right": 1, "middle": 2][arguments["button"] as? String ?? "left"] ?? 0
            return onScreen(server, arguments) { $0.click(x: x, y: y, button: button, count: arguments["count"] as? Int ?? 1) }
        case "move_mouse":
            return onScreen(server, arguments) { $0.move(x: x, y: y) }
        case "drag":
            return onScreen(server, arguments) {
                $0.drag(fromX: number(arguments["from_x"]), fromY: number(arguments["from_y"]), toX: number(arguments["to_x"]), toY: number(arguments["to_y"]))
            }
        case "scroll":
            return onScreen(server, arguments) { $0.scroll(x: x, y: y, down: number(arguments["down"]), right: number(arguments["right"])) }
        case "type_text":
            guard let typed = arguments["text"] as? String else { return failure("No text given") }
            if let problem = bringToFront(arguments["app"], on: server) { return failure(problem) }
            return onScreen(server, arguments) { $0.type(typed) }
        case "press_keys":
            guard let keys = arguments["keys"] as? String else { return failure("No keys given") }
            if let problem = bringToFront(arguments["app"], on: server) { return failure(problem) }
            var problem: String?
            let result = onScreen(server, arguments) { problem = $0.press(keys) }
            return problem.map(failure) ?? result
        case "run_command":
            guard let command = arguments["command"] as? String else { return failure("No command given") }
            return runCommand(command, on: server, arguments)
        case "copy_file":
            guard let local = arguments["local_path"] as? String, local.hasPrefix("/"),
                let remote = arguments["remote_path"] as? String, !remote.isEmpty
            else { return failure("Give an absolute local_path and a remote_path") }
            let direction = arguments["direction"] as? String ?? "send"
            guard ["send", "fetch"].contains(direction) else { return failure("direction is send or fetch") }
            let sending = direction == "send"
            if sending, !FileManager.default.fileExists(atPath: local) { return failure("Nothing at \(local) on this Mac") }
            guard let result = SSHAccess.copy(local: local, remote: remote, sending: sending, on: server) else {
                return failure("Convoy does not know \(server.name)'s SSH account yet")
            }
            let done = sending ? "Copied \(local) to \(server.name):\(remote)" : "Copied \(server.name):\(remote) to \(local)"
            return result.status == 0 ? text(done) : failure("Copy failed: \(result.output.prefix(300))")
        case "messages_agent":
            return messagesAgent(on: server, arguments)
        case "restart":
            return text(SSHAccess.restart(server))
        case "unlock_disk":
            return text(waitFor(server) { SSHAccess.shared.unlockDisk(server) })
        case "log_in":
            return text(waitFor(server) { SSHAccess.shared.logIn(server) })
        case "lock_screen":
            let lock = "/usr/bin/python3 -c \"import ctypes; ctypes.CDLL('/System/Library/PrivateFrameworks/login.framework/Versions/Current/login').SACLockScreenImmediate()\""
            guard let result = SSHAccess.run(RemoteCommand.inDesktop(lock, seconds: 20), on: server, timeoutSeconds: 20) else {
                return failure("Convoy does not know \(server.name)'s SSH account yet")
            }
            if result.status != 0 { return failure("Could not lock \(server.name): \(result.output.prefix(300))") }
            sleep(2)
            return screenshot(of: server)
        case "unlock_screen":
            guard let password = DispatchQueue.main.sync(execute: { SavedPasswords.password(for: server.id) }) else {
                return failure("\(server.name)'s password is not saved in Convoy (Remember Password in its viewer window)")
            }
            AgentAccess.shared.session(for: server).unlockScreen(password: password)
            sleep(3)
            return screenshot(of: server)
        default:
            return failure("Unknown tool \(name)")
        }
    }

    // MARK: tools

    private static func runCommand(_ command: String, on server: KnownServer, _ arguments: [String: Any]) -> [String: Any] {
        let timeout = min(max(number(arguments["timeout_seconds"], or: 60), 1), 600)
        let user = arguments["as"] as? String ?? "user", place = arguments["in"] as? String ?? "ssh"
        guard ["user", "root"].contains(user) else { return failure("as is user or root") }
        guard ["ssh", "desktop"].contains(place) else { return failure("in is ssh or desktop") }
        if user == "root", place == "desktop" { return failure("The session at the screen is the account's own: as root runs over SSH") }
        var password: String?
        if user == "root" {
            password = DispatchQueue.main.sync(execute: { SavedPasswords.password(for: server.id) })
            if password == nil {
                return failure("\(server.name)'s password is not saved in Convoy (Remember Password in its viewer window)")
            }
        }
        let remote =
            user == "root" ? command
            : place == "desktop" ? RemoteCommand.inDesktop(command, seconds: timeout) : RemoteCommand.loginShell(command)
        guard let result = SSHAccess.run(remote, on: server, timeoutSeconds: timeout, sudoPassword: password) else {
            return failure("Convoy does not know \(server.name)'s SSH account yet")
        }
        if password != nil, result.status != 0,
            result.output.contains("incorrect password") || result.output.contains("Sorry, try again")
        {
            return failure("\(server.name) refused the saved password for sudo")
        }
        let body = "exit status \(result.status)\n" + result.output
        return result.status == 0 ? text(body) : failure(body)
    }

    /// Writes the Messages agent's setup on a server (the server reads it within a second) and reports it.
    private static func messagesAgent(on server: KnownServer, _ arguments: [String: Any]) -> [String: Any] {
        let file = "Library/Application Support/Convoy/messages-agent.json"
        let log = "Library/Logs/Convoy/messages-agent.log"
        let changes = ["handles", "command", "directory", "enabled"].filter { arguments[$0] != nil }
        if !changes.isEmpty {
            guard let current = SSHAccess.run("cat \(SSHAccess.quoted(file)) 2>/dev/null", on: server, timeoutSeconds: 20) else {
                return failure("Convoy does not know \(server.name)'s SSH account yet")
            }
            var config = (try? JSONSerialization.jsonObject(with: Data(current.output.utf8))) as? [String: Any] ?? [:]
            for key in changes { config[key] = arguments[key] }
            if config["directory"] == nil { config["directory"] = "~" }
            if config["enabled"] == nil { config["enabled"] = true }
            guard (config["handles"] as? [String])?.isEmpty == false, (config["command"] as? String)?.isEmpty == false else {
                return failure("The agent needs handles (who may text it) and command (what answers)")
            }
            let data = try! JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            let write = "mkdir -p \"$(dirname \(SSHAccess.quoted(file)))\" && echo \(data.base64EncodedString()) | base64 -D > \(SSHAccess.quoted(file))"
            guard let result = SSHAccess.run(write, on: server, timeoutSeconds: 20), result.status == 0 else {
                return failure("Could not write its setup on \(server.name)")
            }
            sleep(2) // the server notices within a second and logs it
        }
        let read = "cat \(SSHAccess.quoted(file)) 2>/dev/null || echo 'Not set up.'; echo; echo 'Latest log:'; tail -n 15 \(SSHAccess.quoted(log)) 2>/dev/null"
        guard let result = SSHAccess.run(read, on: server, timeoutSeconds: 20) else {
            return failure("Convoy does not know \(server.name)'s SSH account yet")
        }
        return text(result.output)
    }

    /// Brings `app` to the front when one is named. Nil when input may go ahead, else why not.
    private static func bringToFront(_ app: Any?, on server: KnownServer) -> String? {
        guard let app = app as? String, !app.isEmpty else { return nil }
        guard let result = SSHAccess.run(RemoteCommand.bringToFront(app), on: server, timeoutSeconds: 15) else {
            return "Convoy does not know \(server.name)'s SSH account yet, so it cannot bring \(app) to the front"
        }
        let front = result.output.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        if result.status != 0 { return "\(server.name) could not open \(app): \(result.output.prefix(200))" }
        return front == app ? nil : "\(app) did not come to the front of \(server.name) (\(front.isEmpty ? "nothing" : front) is); nothing was sent"
    }

    private static func listMachines() -> String {
        let servers = DispatchQueue.main.sync { () -> [ServerDirectory.Entry] in
            let entries = ServerDirectory.shared.entries
            SSHAccess.shared.check(entries.map(\.server), unlessCheckedWithin: 30)
            return entries
        }
        // Wait a little for SSH checks just started.
        for _ in 0..<60 {
            let checking = DispatchQueue.main.sync { servers.contains { SSHAccess.shared.state(of: $0.server) == .checking } }
            if !checking { break }
            usleep(100_000)
        }
        let lines = DispatchQueue.main.sync {
            servers.map { entry -> String in
                let ssh = SSHAccess.shared.state(of: entry.server).map(describe) ?? "no SSH account known"
                return "\(entry.server.name): Convoy \(entry.isOnline ? "online" : "offline"); SSH \(ssh); "
                    + "account \(entry.server.sshUser ?? "unknown"); password \(SavedPasswords.has(entry.server.id) ? "saved" : "not saved")"
            }
        }
        return lines.isEmpty ? "No Macs found yet." : lines.joined(separator: "\n")
    }

    private static func describe(_ state: SSHAccess.State) -> String {
        switch state {
        case .checking: return "being checked"
        case .ready: return "works; someone is logged in"
        case .atLoginWindow: return "works; it is at its login window (log_in)"
        case .needsKey: return "refuses this Mac's key (offline and refusing usually means its disk needs unlocking: unlock_disk)"
        case .remoteLoginOff: return "is turned off (Remote Login)"
        case .unreachable: return "not reachable"
        case .note(let text): return text
        }
    }

    private static func screenshot(of server: KnownServer) -> [String: Any] {
        guard let picture = AgentAccess.shared.session(for: server).screenshot() else {
            return failure("No picture from \(server.name): Convoy may not be running there, or it is not reachable")
        }
        return [
            "content": [
                ["type": "image", "data": picture.jpeg.base64EncodedString(), "mimeType": "image/jpeg"],
                [
                    "type": "text",
                    "text": "\(server.name), \(picture.width)×\(picture.height) pixels"
                        + (AgentAccess.shared.session(for: server).isLocked ? "; its screen is locked (unlock_screen)" : ""),
                ],
            ],
            "isError": false,
        ]
    }

    /// Does something on a Mac's screen, then shows the result unless asked not to.
    private static func onScreen(_ server: KnownServer, _ arguments: [String: Any], _ action: (AgentSession) -> Void) -> [String: Any] {
        let session = AgentAccess.shared.session(for: server)
        // Positions mean nothing until the first picture has given the screen's size.
        if !session.isConnected, session.screenshot() == nil {
            return failure("No picture from \(server.name): Convoy may not be running there, or it is not reachable")
        }
        // Anything typed now would go into the password field, and a wrong one counts as a failed attempt.
        if session.isLocked {
            return failure("\(server.name)'s screen is locked. unlock_screen types its saved password; nothing else is sent while it is locked.")
        }
        action(session)
        guard arguments["screenshot"] as? Bool ?? true else { return text("Done") }
        usleep(700_000)
        return screenshot(of: server)
    }

    /// Starts something SSHAccess does on its own and waits for it to finish, for at most three minutes.
    private static func waitFor(_ server: KnownServer, _ start: @escaping () -> Void) -> String {
        DispatchQueue.main.sync(execute: start)
        let started = Date()
        var state: SSHAccess.State?
        repeat {
            sleep(2)
            state = DispatchQueue.main.sync { SSHAccess.shared.state(of: server) }
            if case .note(let note)? = state, note.hasSuffix("…") { continue }
            break
        } while Date().timeIntervalSince(started) < 180
        return "\(server.name): SSH " + (state.map(describe) ?? "unknown")
    }

    // MARK: helpers

    private static func find(_ name: String) -> KnownServer? {
        DispatchQueue.main.sync {
            ServerDirectory.shared.entries.map(\.server).first {
                $0.name.caseInsensitiveCompare(name) == .orderedSame || $0.id == name
            }
        }
    }

    private static func number(_ value: Any?, or fallback: Double = 0) -> Double {
        (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init) ?? fallback
    }

    private static func text(_ body: String) -> [String: Any] {
        ["content": [["type": "text", "text": body]], "isError": false]
    }

    private static func failure(_ body: String) -> [String: Any] {
        ["content": [["type": "text", "text": body]], "isError": true]
    }
}
