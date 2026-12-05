import Foundation
import Network

/// Whether this Mac has a wired network connection right now.
enum WiredNetwork {
    private static let monitor: NWPathMonitor = {
        let monitor = NWPathMonitor(requiredInterfaceType: .wiredEthernet)
        monitor.start(queue: DispatchQueue(label: "convoy.wired-network"))
        return monitor
    }()

    static func startWatching() {
        _ = monitor
    }

    static var isAvailable: Bool {
        monitor.currentPath.status == .satisfied
    }
}

enum LinkParameters {
    /// For a server: TLS with this Mac's own certificate.
    static func server(_ identity: sec_identity_t) -> NWParameters {
        parameters(tls: Encryption.serverOptions(identity))
    }

    /// For a viewer: TLS that accepts only the certificate expected, or any when none is yet.
    /// `wiredOnly` keeps the connection off Wi-Fi: a Mac on both can otherwise end up on Wi-Fi, whose
    /// radio leaves the channel for 80–100 ms about twice a second, measured as a stall on every stream
    /// and every mouse movement while the wire beside it had none.
    static func client(expecting expected: String?, peer: PeerCertificate, wiredOnly: Bool) -> NWParameters {
        let parameters = parameters(tls: Encryption.clientOptions(expecting: expected, peer: peer))
        if wiredOnly { parameters.requiredInterfaceType = .wiredEthernet }
        return parameters
    }

    /// For looking for servers with Bonjour, which opens no connection.
    static var browsing: NWParameters {
        parameters(tls: nil)
    }

    private static func parameters(tls: NWProtocolTLS.Options?) -> NWParameters {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        options.enableKeepalive = true
        options.keepaliveIdle = 5
        options.connectionTimeout = 4
        let parameters = NWParameters(tls: tls, tcp: options)
        // IPv4 only. A ".local" name can also resolve to an IPv6 unique-local address that routes through
        // something slow: measured at about 2 Mbit/s between two Macs, against 30+ on the same Wi-Fi over IPv4.
        if let internet = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            internet.version = .v4
        }
        parameters.includePeerToPeer = false
        return parameters
    }
}

/// One framed connection. Messages arrive on `queue`.
final class Link {
    let connection: NWConnection
    let queue: DispatchQueue
    var onReady: (() -> Void)?
    var onMessage: ((MessageKind, Data) -> Void)?
    var onClosed: ((String) -> Void)?

    private let lock = NSLock()
    private var unsentByteCount = 0
    private var closed = false

    /// For a viewer's connection: the certificate the server showed.
    let peer: PeerCertificate

    init(connection: NWConnection, queue: DispatchQueue, peer: PeerCertificate = PeerCertificate()) {
        self.connection = connection
        self.queue = queue
        self.peer = peer
    }

    /// A viewer's connection to a server, which must show `expected` as its certificate if set.
    convenience init(to endpoint: NWEndpoint, queue: DispatchQueue, wiredOnly: Bool = false, expecting expected: String? = nil) {
        let peer = PeerCertificate()
        let parameters = LinkParameters.client(expecting: expected, peer: peer, wiredOnly: wiredOnly)
        self.init(connection: NWConnection(to: endpoint, using: parameters), queue: queue, peer: peer)
    }

    /// "wired", "Wi-Fi" or "other", once connected.
    var pathName: String {
        guard let path = connection.currentPath else { return "" }
        if path.usesInterfaceType(.wiredEthernet) { return "wired" }
        if path.usesInterfaceType(.wifi) { return "Wi-Fi" }
        return "other"
    }

    /// Bytes handed to the connection that the network has not yet taken.
    var pendingByteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return unsentByteCount
    }

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    /// Why the connection was given up, when it was for showing an unexpected certificate.
    private var refusalReason: String? {
        peer.wasRefused ? "its encryption certificate is not the one it had before, so Convoy did not connect" : nil
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.onReady?()
                self?.receiveHeader()
            case .failed(let error):
                self?.close(self?.refusalReason ?? "connection failed: \(error)")
            case .waiting(let error):
                self?.close(self?.refusalReason ?? "cannot connect: \(error)")
            case .cancelled:
                self?.close("connection closed")
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func send(_ kind: MessageKind, _ payload: Data = Data(), whenSent: (() -> Void)? = nil) {
        guard !isClosed else { return }
        var message = Data(capacity: payload.count + 5)
        message.append(kind.rawValue)
        message.appendBigEndian(UInt32(payload.count))
        message.append(payload)

        let byteCount = message.count
        lock.lock()
        unsentByteCount += byteCount
        lock.unlock()
        connection.send(content: message, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.lock.lock()
            self.unsentByteCount -= byteCount
            self.lock.unlock()
            whenSent?()
            if let error { self.close("send failed: \(error)") }
        })
    }

    func close(_ reason: String) {
        lock.lock()
        let alreadyClosed = closed
        closed = true
        lock.unlock()
        guard !alreadyClosed else { return }
        connection.cancel()
        onClosed?(reason)
    }

    private func receiveHeader() {
        connection.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            guard let data, data.count == 5, let kind = MessageKind(rawValue: data[data.startIndex]) else {
                self.close(error.map { "receive failed: \($0)" } ?? (isComplete ? "peer disconnected" : "bad message"))
                return
            }
            let payloadByteCount = Int(data.readBigEndian(at: 1) as UInt32)
            guard payloadByteCount > 0 else {
                self.onMessage?(kind, Data())
                self.receiveHeader()
                return
            }
            self.receivePayload(kind, payloadByteCount)
        }
    }

    private func receivePayload(_ kind: MessageKind, _ byteCount: Int) {
        connection.receive(minimumIncompleteLength: byteCount, maximumLength: byteCount) { [weak self] data, _, _, error in
            guard let self else { return }
            guard let data, data.count == byteCount else {
                self.close(error.map { "receive failed: \($0)" } ?? "peer disconnected")
                return
            }
            self.onMessage?(kind, data)
            self.receiveHeader()
        }
    }
}
