import Foundation
import Network

/// A server this Mac has seen. `addresses` are "host:port" strings that reached it before.
struct KnownServer: Codable {
    var id: String
    var name: String
    var addresses: [String]
    /// True once a viewer window has been opened to it; only these stay after they go offline.
    var remembered: Bool
    /// The SHA-256 of the certificate it showed the first time: from then on it must show the same.
    var certificate: String?
    /// The account it runs as, for SSH.
    var sshUser: String?
}

/// Finds servers without any setup (Bonjour on the local network, the tailnet's machines over Tailscale)
/// and keeps the ones that were used. Use from the main queue.
final class ServerDirectory {
    static let shared = ServerDirectory()

    struct Entry {
        var server: KnownServer
        var isOnline: Bool
    }

    var onChange: (() -> Void)?
    /// This device's own server, which is never listed among the servers it can view.
    var ownServerID: String?

    private var servers: [String: KnownServer] = [:]
    private var lastSeen: [String: Date] = [:]
    private var bonjourEndpoints: [String: [NWEndpoint]] = [:]
    private var browser: NWBrowser?
    private var scanTimer: Timer?
    private let probeQueue = DispatchQueue(label: "convoy.discovery")
    private var probes: [ObjectIdentifier: Link] = [:]
    private let storageKey = "knownServers"

    private init() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
            let saved = try? JSONDecoder().decode([KnownServer].self, from: data)
        {
            saved.forEach { servers[$0.id] = $0 }
        }
    }

    var entries: [Entry] {
        servers.values
            .map { Entry(server: $0, isOnline: isOnline($0.id)) }
            .filter { $0.server.remembered || $0.isOnline }
            .sorted { $0.server.name.localizedCaseInsensitiveCompare($1.server.name) == .orderedAscending }
    }

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: ServicePort.bonjourType, domain: nil), using: LinkParameters.browsing)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let endpoints = results.map(\.endpoint)
            DispatchQueue.main.async { self?.bonjourChanged(endpoints) }
        }
        browser.start(queue: probeQueue)
        self.browser = browser
        scan()
        scanTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.scan() }
    }

    func stop() {
        browser?.cancel()
        browser = nil
        scanTimer?.invalidate()
        scanTimer = nil
    }

    /// Every way to reach a server, nearest first: the local network, then the addresses that worked before.
    /// Plain addresses come before the advertised name: a name found over Wi-Fi stays tied to Wi-Fi,
    /// while an address can be reached over a wired interface when there is one. Local addresses come
    /// before Tailscale's (100.64.0.0/10).
    func endpoints(for id: String) -> [NWEndpoint] {
        let addresses = (servers[id]?.addresses ?? []).sorted { !ServerDirectory.isTailscale($0) && ServerDirectory.isTailscale($1) }
        return addresses.compactMap(ServerDirectory.endpoint) + (bonjourEndpoints[id] ?? [])
    }

    static func isTailscale(_ address: String) -> Bool {
        let parts = address.split(separator: ".").compactMap { Int($0.split(separator: ":").first ?? "") }
        return parts.count >= 2 && parts[0] == 100 && (64...127).contains(parts[1])
    }

    func remember(_ id: String) {
        guard var server = servers[id], !server.remembered else { return }
        server.remembered = true
        servers[id] = server
        save()
    }

    /// For a server named by hand or on the command line: ask the address who it is.
    func resolve(address: String, completion: @escaping (KnownServer?) -> Void) {
        guard let endpoint = ServerDirectory.endpoint(address) else {
            completion(nil)
            return
        }
        probe(endpoint) { [weak self] hello, _, certificate in
            guard let self, let hello else {
                completion(nil)
                return
            }
            self.found(hello, address: address, certificate: certificate)
            completion(self.servers[hello.id])
        }
    }

    /// Adds a server by an address typed by hand, for one not on this network, such as one reached
    /// over Tailscale, and keeps it. Calls back on the main queue with what went wrong, or nil.
    func add(address typed: String, completion: @escaping (String?) -> Void) {
        let address = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return }
        resolve(address: address) { [weak self] server in
            guard let server else {
                completion("Nothing answered at \(address). Check that Convoy is in Server Mode there and that this device can reach it.")
                return
            }
            self?.remember(server.id)
            completion(nil)
        }
    }

    /// What to say when asking for an address.
    static let addressPrompt = (
        title: "Add a Mac by its address", placeholder: "everest.local or 100.101.102.103",
        message: "For a Mac that is not on this network, such as one reached over Tailscale. It needs Convoy in Server Mode."
    )

    static func endpoint(_ address: String) -> NWEndpoint? {
        let parts = address.split(separator: ":")
        guard let host = parts.first else { return nil }
        let portNumber = parts.count > 1 ? UInt16(parts[1]) ?? ServicePort.first : ServicePort.first
        guard let port = NWEndpoint.Port(rawValue: portNumber) else { return nil }
        return .hostPort(host: NWEndpoint.Host(String(host)), port: port)
    }

    // MARK: discovery

    private func isOnline(_ id: String) -> Bool {
        if !(bonjourEndpoints[id] ?? []).isEmpty { return true }
        return lastSeen[id].map { Date().timeIntervalSince($0) < 40 } ?? false
    }

    private func bonjourChanged(_ endpoints: [NWEndpoint]) {
        bonjourEndpoints = [:]
        if endpoints.isEmpty { onChange?() }
        for endpoint in endpoints {
            probe(endpoint) { [weak self] hello, remoteAddress, certificate in
                guard let self, let hello, self.found(hello, address: remoteAddress, certificate: certificate) else { return }
                self.bonjourEndpoints[hello.id, default: []].append(endpoint)
            }
        }
    }

    private func scan() {
        for server in servers.values where server.remembered {
            for address in server.addresses {
                guard let endpoint = ServerDirectory.endpoint(address) else { continue }
                probe(endpoint) { [weak self] hello, _, certificate in
                    if let hello { self?.found(hello, address: address, certificate: certificate) }
                }
            }
        }
        probeQueue.async {
            let hosts = Tailscale.onlinePeerAddresses()
            DispatchQueue.main.async {
                for host in hosts {
                    for offset in 0..<2 {
                        let address = "\(host):\(ServicePort.first + UInt16(offset))"
                        guard let endpoint = ServerDirectory.endpoint(address) else { continue }
                        self.probe(endpoint) { hello, _, certificate in
                            if let hello { self.found(hello, address: address, certificate: certificate) }
                        }
                    }
                }
            }
        }
    }

    /// The certificate a server must show, once it has been seen.
    func trustedCertificate(for id: String) -> String? {
        servers[id]?.certificate
    }

    /// Records a server's certificate if none was known for it.
    func trust(_ certificate: String, for id: String) {
        guard var server = servers[id], server.certificate == nil else { return }
        server.certificate = certificate
        servers[id] = server
        save()
    }

    /// A server answered. One that shows a different certificate from the one it showed before is
    /// not believed, and false is returned.
    @discardableResult
    private func found(_ hello: Hello, address: String?, certificate: String?) -> Bool {
        guard hello.id != ownServerID else { return false }
        if let known = servers[hello.id]?.certificate, known != certificate { return false }
        var server = servers[hello.id] ?? KnownServer(id: hello.id, name: hello.name, addresses: [], remembered: false)
        if server.certificate == nil { server.certificate = certificate }
        if let account = hello.account { server.sshUser = account }
        server.name = hello.name
        // An address belongs to whoever answers on it now. A server that was reinstalled comes back with
        // a new identity at the same address: it takes over the old entry instead of appearing twice.
        if let address {
            for (otherID, var other) in servers where otherID != hello.id && other.addresses.contains(address) {
                server.remembered = server.remembered || other.remembered
                for inherited in other.addresses where !server.addresses.contains(inherited) {
                    server.addresses.append(inherited)
                }
                other.addresses = []
                servers.removeValue(forKey: otherID)
                lastSeen.removeValue(forKey: otherID)
                bonjourEndpoints.removeValue(forKey: otherID)
            }
        }
        if let address, !server.addresses.contains(address) { server.addresses.insert(address, at: 0) }
        server.addresses = Array(server.addresses.prefix(6))
        servers[hello.id] = server
        lastSeen[hello.id] = Date()
        save()
        onChange?()
        return true
    }

    private func save() {
        let remembered = servers.values.filter(\.remembered)
        UserDefaults.standard.set(try? JSONEncoder().encode(Array(remembered)), forKey: storageKey)
    }

    /// Connects, reads the server's hello and hangs up. Calls back on the main queue with the hello and
    /// the address that answered, or nil after 3 seconds.
    private func probe(_ endpoint: NWEndpoint, completion: @escaping (Hello?, String?, String?) -> Void) {
        let link = Link(to: endpoint, queue: probeQueue)
        let key = ObjectIdentifier(link)
        probes[key] = link
        var answered = false
        let finish: (Hello?, String?) -> Void = { [weak self, weak link] hello, remoteAddress in
            let certificate = link?.peer.fingerprint
            DispatchQueue.main.async {
                guard !answered else { return }
                answered = true
                self?.probes.removeValue(forKey: key)
                completion(hello, remoteAddress, certificate)
            }
        }
        link.onMessage = { [weak link] kind, data in
            guard kind == .hello else { return }
            var remoteAddress: String?
            if case .hostPort(let host, let port)? = link?.connection.currentPath?.remoteEndpoint {
                let name = "\(host)".split(separator: "%").first.map(String.init) ?? ""
                if !name.isEmpty, !name.contains(":") { remoteAddress = "\(name):\(port)" }
            }
            finish(decodeJSON(Hello.self, data), remoteAddress)
            link?.close("probe done")
        }
        link.onClosed = { _ in finish(nil, nil) }
        link.start()
        probeQueue.asyncAfter(deadline: .now() + 3) { [weak link] in link?.close("probe timed out") }
    }
}

/// Reads the tailnet's machines from the Tailscale command, when Tailscale is installed on this Mac.
enum Tailscale {
    private static let commandPaths = [
        "/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    ]

    static func onlinePeerAddresses() -> [String] {
        #if os(macOS)
        guard let path = commandPaths.first(where: FileManager.default.isExecutableFile(atPath:)) else { return [] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["status", "--json"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return [] }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard
            let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let peers = status["Peer"] as? [String: [String: Any]]
        else { return [] }
        return peers.values.compactMap { peer in
            guard peer["Online"] as? Bool == true, (peer["OS"] as? String) == "macOS" else { return nil }
            return (peer["TailscaleIPs"] as? [String])?.first { !$0.contains(":") }
        }
        #else
        // An iPhone or iPad cannot ask Tailscale for its machines; servers seen before are still tried
        // at their Tailscale addresses, and one can be added by its address.
        return []
        #endif
    }
}
