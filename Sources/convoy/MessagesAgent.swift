import AppKit
import SQLite3

/// Lets the people a server names text an AI agent on it over iMessage, as Anthropic's iMessage plugin
/// for Claude Code does: it reads Messages' database and sends with AppleScript, so it works with the
/// screen locked and needs no private API. Each turn runs the configured command (Claude Code's CLI, or
/// a wrapper around it) with `-p`, carrying one conversation forward with `--resume`, and texts its
/// answer back. Texts that arrive during a turn go to the next one together.
///
/// The server has no settings: the agent is set up from a viewer (the messages_agent MCP tool), which
/// writes `configURL` on the server. Needs Full Disk Access (the database) and, at its first send,
/// permission to control Messages; both stay with Convoy's signature across updates.
final class MessagesAgent {
    static let shared = MessagesAgent()

    struct Config: Codable, Equatable {
        var enabled = true
        /// Phone numbers or Apple ID emails that may text the agent; everyone else is ignored.
        var handles: [String]
        /// The agent's command: Claude Code's `claude`, or a script that sets its environment and runs it.
        var command: String
        /// The folder each turn runs in (its CLAUDE.md is the agent's instructions).
        var directory: String
    }

    static let configURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Convoy/messages-agent.json")
    /// Texts to send: each `{"to": "<handle>", "text": "<Markdown>"}` file here is sent and removed, so the
    /// agent (or anything on the server) can text first, not only answer.
    static let outboxURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Convoy/messages-outbox")
    static let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Convoy/messages-agent.log")

    private let queue = DispatchQueue(label: "convoy.messages-agent")
    private var timer: DispatchSourceTimer?
    private var config: Config?
    private var configStamp: Date?
    private var db: OpaquePointer?
    private var events: [(chat: String, line: String, images: [String])] = []
    private var turn: Process?
    private var lastSent = Date.distantPast
    private let onItAfter = Double(ProcessInfo.processInfo.environment["CONVOY_MESSAGES_ON_IT_SECONDS"] ?? "") ?? 25
    private let defaults = UserDefaults.standard
    private var lastLine = ""

    func start() {
        queue.async {
            guard self.timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.async {
            self.timer?.cancel()
            self.timer = nil
            self.turn?.interrupt()
            self.close()
        }
    }

    // MARK: polling

    private func tick() {
        reloadConfig()
        guard let config, config.enabled else { return close() }
        if db == nil, !open() { return }
        var watermark = defaults.integer(forKey: "messagesAgentWatermark")
        if watermark == 0 { watermark = newestRow() } // nothing sent before the agent was set up is answered
        for row in rows(after: watermark) {
            watermark = row.rowid
            take(row, config)
        }
        defaults.set(watermark, forKey: "messagesAgentWatermark")
        sendOutbox()
        startTurn(config)
    }

    private func reloadConfig() {
        let stamp = (try? Self.configURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard stamp != configStamp else { return }
        configStamp = stamp
        let loaded = (try? Data(contentsOf: Self.configURL)).flatMap { try? JSONDecoder().decode(Config.self, from: $0) }
        if loaded != config { log(loaded.map { "set up for \($0.handles.joined(separator: ", ")) with \($0.command)" } ?? "off") }
        config = loaded
    }

    private func open() -> Bool {
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Messages/chat.db").path
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            log("cannot read Messages' database: give Convoy Full Disk Access (System Settings › Privacy & Security)")
            close()
            return false
        }
        return true
    }

    private func close() {
        if let db { sqlite3_close(db) }
        db = nil
    }

    private struct Row {
        var rowid: Int, guid: String, text: String?, date: Int64, mine: Bool, kind: Int, target: String?
        var hasFiles: Bool, handle: String?, chat: String?
    }

    private func newestRow() -> Int {
        var rowid = 0
        query("SELECT MAX(ROWID) FROM message", []) { rowid = Int(sqlite3_column_int64($0, 0)) }
        return rowid
    }

    private func rows(after rowid: Int) -> [Row] {
        var out: [Row] = []
        query(
            """
            SELECT m.ROWID, m.guid, m.text, m.attributedBody, m.date, m.is_from_me, m.associated_message_type,
                   m.associated_message_guid, m.cache_has_attachments, h.id, c.guid
            FROM message m LEFT JOIN handle h ON h.ROWID = m.handle_id
            LEFT JOIN chat_message_join j ON j.message_id = m.ROWID LEFT JOIN chat c ON c.ROWID = j.chat_id
            WHERE m.ROWID > ? ORDER BY m.ROWID
            """, [String(rowid)]
        ) { s in
            out.append(
                Row(
                    rowid: Int(sqlite3_column_int64(s, 0)), guid: Self.string(s, 1) ?? "",
                    text: Self.string(s, 2) ?? Self.attributedText(Self.blob(s, 3)), date: sqlite3_column_int64(s, 4),
                    mine: sqlite3_column_int(s, 5) == 1, kind: Int(sqlite3_column_int(s, 6)), target: Self.string(s, 7),
                    hasFiles: sqlite3_column_int(s, 8) == 1, handle: Self.string(s, 9), chat: Self.string(s, 10)))
        }
        return out
    }

    private func query(_ sql: String, _ parameters: [String], each: (OpaquePointer) -> Void) {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            log("query failed: \(String(cString: sqlite3_errmsg(db)))")
            return close()
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in parameters.enumerated() { sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient) }
        while sqlite3_step(statement) == SQLITE_ROW { each(statement) }
    }

    private static func string(_ s: OpaquePointer, _ column: Int32) -> String? {
        sqlite3_column_text(s, column).map { String(cString: $0) }
    }

    private static func blob(_ s: OpaquePointer, _ column: Int32) -> Data? {
        guard let bytes = sqlite3_column_blob(s, column) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(s, column)))
    }

    /// The text inside a message's archived attributed string, for rows whose `text` is empty (as the
    /// plugin's parseAttributedBody does).
    private static func attributedText(_ data: Data?) -> String? {
        guard let data, let marker = data.range(of: Data("NSString".utf8)) else { return nil }
        let bytes = [UInt8](data)
        var i = marker.upperBound
        while i < bytes.count, bytes[i] != 0x2B { i += 1 }
        i += 1
        guard i < bytes.count else { return nil }
        var length = Int(bytes[i])
        i += 1
        func little(_ count: Int) -> Int { (0..<count).reduce(0) { $0 | Int(bytes[i + $1]) << (8 * $1) } }
        if length == 0x81, i + 1 <= bytes.count { length = little(1); i += 1 }
        else if length == 0x82, i + 2 <= bytes.count { length = little(2); i += 2 }
        else if length == 0x83, i + 3 <= bytes.count { length = little(3); i += 3 }
        guard i + length <= bytes.count else { return nil }
        return String(decoding: bytes[i..<(i + length)], as: UTF8.self)
    }

    // MARK: what a text means

    private static let tapbacks = [2000: "❤️", 2001: "👍", 2002: "👎", 2003: "😂", 2004: "‼️", 2005: "❓"]

    private func take(_ row: Row, _ config: Config) {
        let allowed = Set(config.handles.map { $0.lowercased() })
        guard !row.mine, let chat = row.chat, let handle = row.handle, allowed.contains(handle.lowercased()) else { return }
        // A backlog after downtime is skipped rather than answered hours late.
        let sent = Date(timeIntervalSinceReferenceDate: Double(row.date) / 1e9)
        guard Date().timeIntervalSince(sent) < 15 * 60 else { return log("skipped an old text (row \(row.rowid))") }
        if (2000..<3000).contains(row.kind) {
            let target = (row.target ?? "").replacingOccurrences(of: #"^(p:\d+/|bp:)"#, with: "", options: .regularExpression)
            var quoted = ""
            query("SELECT text, attributedBody FROM message WHERE guid = ?", [target]) {
                quoted = Self.string($0, 0) ?? Self.attributedText(Self.blob($0, 1)) ?? ""
            }
            let reaction = Self.tapbacks[row.kind] ?? String(row.kind)
            events.append((chat, "(\(handle) reacted \(reaction) to “\(quoted.prefix(300))”)", []))
            return
        }
        guard row.kind == 0 else { return } // a removed tapback, a sticker
        let text = (row.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let images = row.hasFiles ? imagePaths(row.rowid) : []
        guard !text.isEmpty || !images.isEmpty else { return }
        if text.lowercased() == "stop", let turn {
            turn.interrupt()
            stopTyping(chat)
            return send("Stopped.", to: chat)
        }
        if text.lowercased() == "/new" {
            defaults.removeObject(forKey: "messagesAgentSession")
            return send("Starting a fresh conversation.", to: chat)
        }
        events.append((chat, text.isEmpty ? "(a picture)" : text, images))
    }

    private func imagePaths(_ rowid: Int) -> [String] {
        var paths: [String] = []
        query(
            """
            SELECT a.filename, a.mime_type FROM attachment a
            JOIN message_attachment_join j ON j.attachment_id = a.ROWID WHERE j.message_id = ?
            """, [String(rowid)]
        ) { s in
            guard var path = Self.string(s, 0), Self.string(s, 1)?.hasPrefix("image/") == true else { return }
            path = (path as NSString).expandingTildeInPath
            if ["heic", "heif"].contains((path as NSString).pathExtension.lowercased()) {
                let jpeg = FileManager.default.temporaryDirectory.appendingPathComponent("convoy-\(rowid)-\(paths.count).jpg").path
                if Self.run("/usr/bin/sips", ["-s", "format", "jpeg", path, "--out", jpeg]).status == 0 { path = jpeg }
            }
            paths.append(path)
        }
        return paths
    }

    private func sendOutbox() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.outboxURL, includingPropertiesForKeys: nil)) ?? []
        for file in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let item = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            try? FileManager.default.removeItem(at: file)
            guard let to = item?["to"] as? String, let text = item?["text"] as? String, !text.isEmpty else {
                log("outbox: \(file.lastPathComponent) is not {to, text}; dropped")
                continue
            }
            let chat = to.contains(";") ? to : "any;-;" + to
            if item?["typing"] as? Bool == true {
                log("outbox: typing to \(to): \(startTyping(chat))")
                continue
            }
            log("outbox: texting \(to)")
            if !sendFormatted(text, to: chat) { send(Self.plain(text), to: chat) }
        }
    }

    // MARK: the agent's turns

    private func startTurn(_ config: Config) {
        guard turn == nil, let chat = events.last?.chat else { return }
        let taken = events
        events.removeAll()
        let images = taken.flatMap(\.images)
        var prompt = taken.map(\.line).joined(separator: "\n")
        if !images.isEmpty { prompt += "\nPictures attached (read them): " + images.joined(separator: ", ") }
        var arguments = [
            "-p", prompt, "--output-format", "json", "--permission-mode", "bypassPermissions",
            "--append-system-prompt", Self.texting,
        ]
        if let session = defaults.string(forKey: "messagesAgentSession") { arguments += ["--resume", session] }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: (config.command as NSString).expandingTildeInPath)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: (config.directory as NSString).expandingTildeInPath)
        var environment = ProcessInfo.processInfo.environment
        environment["CONVOY_MESSAGES_CHAT"] = chat // for a helper the agent texts progress with
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let started = Date()
        var collected = Data()
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            self.queue.async { collected.append(chunk) }
        }
        process.terminationHandler = { finished in
            self.queue.async {
                output.fileHandleForReading.readabilityHandler = nil
                collected.append(output.fileHandleForReading.readDataToEndOfFile())
                self.finish(finished, output: collected, chat: chat)
            }
        }
        do {
            try process.run()
        } catch {
            log("cannot run \(config.command): \(error.localizedDescription)")
            return send("I can't start the agent right now.", to: chat)
        }
        turn = process
        log("turn with \(taken.count) text(s)")
        let typing = startTyping(chat)
        keepTyping(chat, during: process)
        queue.asyncAfter(deadline: .now() + onItAfter) {
            if !typing, self.turn === process, self.lastSent < started { self.send("On it…", to: chat) }
        }
    }

    /// How the agent is told a text reads: Messages formats bold, italic, underline and strikethrough,
    /// nothing else.
    private static let texting = """
        You are being texted over iMessage, and your reply is sent as a text message. Keep it short, as a \
        text is. Messages shows **bold**, *italic* and ~~strikethrough~~ (write them in Markdown and they \
        arrive formatted) but no headings, tables, code blocks or links in brackets: use plain line breaks \
        and "- " for lists. Reply NO_REPLY to send nothing.
        """

    /// What Markdown remains in a reply, taken out: emphasis and code marks, heading hashes.
    static func plain(_ text: String) -> String {
        var out = text
        for (pattern, template) in [
            (#"```[a-zA-Z0-9]*\n?"#, ""), (#"\*\*(.+?)\*\*"#, "$1"), (#"__(.+?)__"#, "$1"), (#"`([^`\n]+)`"#, "$1"),
            (#"(?m)^#{1,6} +"#, ""), (#"\[([^\]]+)\]\((https?://[^)]+)\)"#, "$1 ($2)"),
        ] {
            out = out.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        return out
    }

    private func finish(_ process: Process, output: Data, chat: String) {
        turn = nil
        let result = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any]
        if let session = result?["session_id"] as? String { defaults.set(session, forKey: "messagesAgentSession") }
        let reply = (result?["result"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if process.terminationReason == .uncaughtSignal || process.terminationStatus == 130 { return stopTyping(chat) }
        if reply.isEmpty || reply == "NO_REPLY" { stopTyping(chat) }
        if result == nil || result?["is_error"] as? Bool == true {
            log("turn failed (exit \(process.terminationStatus)): \(String(decoding: output.prefix(400), as: UTF8.self))")
            send("Something went wrong\(reply.isEmpty ? "" : ": \(reply.prefix(300))").", to: chat)
        } else if !reply.isEmpty, reply != "NO_REPLY" {
            if !sendFormatted(reply, to: chat) {
                stopTyping(chat)
                send(Self.plain(reply), to: chat)
            }
        }
    }

    // MARK: sending

    private static let sendScript = "on run argv\n tell application \"Messages\" to send (item 1 of argv) to chat id (item 2 of argv)\nend run"

    /// Texts a reply, in parts of at most 3000 characters, split at paragraphs where it can.
    private func send(_ text: String, to chat: String) {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        while !rest.isEmpty {
            var part = rest.prefix(3000)
            if rest.count > 3000, let cut = part.range(of: "\n", options: .backwards), part.distance(from: part.startIndex, to: cut.lowerBound) > 1500 {
                part = rest[rest.startIndex..<cut.lowerBound]
            }
            rest = rest[part.endIndex...].drop(while: \.isWhitespace)
            let result = Self.run("/usr/bin/osascript", ["-", String(part), chat], input: Self.sendScript)
            if result.status != 0 { log("send failed: \(result.output.prefix(300))") }
        }
        lastSent = Date()
    }

    /// Sends a reply with its bold, italic and strikethrough, as a person would: the formatted text on
    /// the pasteboard, the chat opened with an imessage:// link, then ⌘V and Return posted to Messages
    /// itself, without bringing it forward. Only while the screen is unlocked (see screenIsLocked);
    /// Messages' AppleScript sends plain text only. True once the sent text is in Messages' database; false
    /// (nothing sent) for a group chat or a long reply, so it goes plainly.
    private func sendFormatted(_ markdown: String, to chat: String) -> Bool {
        guard markdown.count <= 3000, !Self.screenIsLocked, let messages = openChat(chat) else { return false }
        let text = Self.formatted(markdown)
        guard let rtf = try? text.data(from: NSRange(location: 0, length: text.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        else { return false }
        let before = newestRow()
        withPasteboard(text, rtf: rtf) {
            Self.post(key: 0, command: true, to: messages) // a: whatever is in the compose box is replaced
            Self.post(key: 9, command: true, to: messages) // v
            usleep(300_000)
            Self.post(key: 36, command: false, to: messages) // return
            usleep(200_000)
        }
        let wanted = text.string.trimmingCharacters(in: .whitespacesAndNewlines)
        for _ in 0..<30 {
            usleep(200_000)
            var sent = false
            query("SELECT text FROM message WHERE ROWID > ? AND is_from_me = 1", [String(before)]) {
                if Self.string($0, 0)?.trimmingCharacters(in: .whitespacesAndNewlines) == wanted { sent = true }
            }
            if sent { lastSent = Date(); return true }
        }
        log("a formatted send was not confirmed; sending it plainly")
        return false
    }

    /// Pastes "…" into the chat's compose box, which shows the person typing dots until the reply
    /// replaces it (a typed key alone does not start them). False when Messages could not be reached.
    private func startTyping(_ chat: String) -> Bool {
        guard !Self.screenIsLocked, let messages = openChat(chat) else { return false }
        withPasteboard(NSAttributedString(string: "…")) {
            Self.post(key: 0, command: true, to: messages) // a
            Self.post(key: 9, command: true, to: messages) // v
            usleep(200_000)
        }
        for _ in 0..<3 { // and a few keystrokes, as a person typing makes
            Self.post(key: 47, command: false, to: messages) // .
            usleep(150_000)
        }
        return true
    }

    /// Pastes "…" again every 20 seconds while a turn runs, so the dots do not time out.
    private func keepTyping(_ chat: String, during process: Process) {
        queue.asyncAfter(deadline: .now() + 20) {
            guard self.turn === process else { return }
            _ = self.startTyping(chat)
            self.keepTyping(chat, during: process)
        }
    }

    /// Puts text on the pasteboard for `paste`, then gives back what was there.
    private func withPasteboard(_ text: NSAttributedString, rtf: Data? = nil, _ paste: () -> Void) {
        let board = NSPasteboard.general
        let kept = board.string(forType: .string)
        board.clearContents()
        board.declareTypes([.rtf, .string], owner: nil)
        if let rtf { board.setData(rtf, forType: .rtf) }
        board.setString(text.string, forType: .string)
        paste()
        board.clearContents()
        if let kept { board.setString(kept, forType: .string) }
    }

    /// Empties the chat's compose box, which ends the typing dots.
    private func stopTyping(_ chat: String) {
        guard !Self.screenIsLocked, let messages = openChat(chat) else { return }
        Self.post(key: 0, command: true, to: messages) // a
        Self.post(key: 51, command: false, to: messages) // delete
    }

    /// Shows a one-to-one chat in Messages without bringing it forward (an imessage:// link), so keys
    /// posted to Messages' process land in its compose box. Messages' process, or nil.
    private func openChat(_ chat: String) -> pid_t? {
        guard chat.contains(";-;"), let handle = chat.components(separatedBy: ";-;").last,
            let link = URL(string: "imessage://" + handle),
            let messages = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MobileSMS").first
                ?? launchMessages()
        else { return nil }
        let opened = NSWorkspace.OpenConfiguration()
        opened.activates = false
        NSWorkspace.shared.open(link, configuration: opened)
        usleep(900_000)
        return messages.processIdentifier
    }

    private func launchMessages() -> NSRunningApplication? {
        _ = Self.run("/usr/bin/open", ["-g", "-b", "com.apple.MobileSMS"])
        for _ in 0..<25 {
            usleep(200_000)
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MobileSMS").first { return app }
        }
        return nil
    }

    /// Whether the Mac's screen is locked: then Messages drops keys posted to it, its window offers
    /// Accessibility nothing to type into, and Shortcuts' Messages actions refuse to run, so the only
    /// way to send is AppleScript's plain text.
    static var screenIsLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    private static func post(key: CGKeyCode, command: Bool, to pid: pid_t) {
        let source = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
            event?.flags = command ? .maskCommand : []
            event?.postToPid(pid)
            usleep(20_000)
        }
    }

    /// Markdown's bold, italic and strikethrough as the attributes Messages reads from a paste.
    static func formatted(_ markdown: String) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let parsed = (try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(markdown)
        let out = NSMutableAttributedString()
        let base = NSFont.systemFont(ofSize: 13)
        for run in parsed.runs {
            let piece = String(parsed[run.range].characters)
            var font = base
            var attributes: [NSAttributedString.Key: Any] = [:]
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.stronglyEmphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
                if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
                if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            }
            attributes[.font] = font
            out.append(NSAttributedString(string: piece, attributes: attributes))
        }
        return out
    }

    private static func run(_ tool: String, _ arguments: [String], input: String? = nil) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let output = Pipe(), feed = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = input == nil ? FileHandle.nullDevice : feed
        guard (try? process.run()) != nil else { return (-1, "") }
        if let input {
            feed.fileHandleForWriting.write(Data(input.utf8))
            try? feed.fileHandleForWriting.close()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private func log(_ line: String) {
        guard line != lastLine else { return } // a problem that lasts is logged once, not every second
        lastLine = line
        let folder = Self.logURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let entry = Data("\(ISO8601DateFormatter().string(from: Date())) \(line)\n".utf8)
        if let handle = try? FileHandle(forWritingTo: Self.logURL) {
            handle.seekToEndOfFile()
            handle.write(entry)
            try? handle.close()
        } else {
            try? entry.write(to: Self.logURL)
        }
    }
}
