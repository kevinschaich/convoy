import CryptoKit
import NIOCore
import NIOPosix
import NIOSSH
import Security
import UIKit

/// SSH on an iPhone or iPad, through Apple's SwiftNIO SSH, with a key of this device's own kept in its
/// keychain. As on a Mac, the key is what checks a server without risk: a Mac waiting after a restart
/// refuses keys, so trying one never spends one of its password attempts. A password is sent only to
/// unlock a disk or to put this device's key on a server, once each.
final class DeviceSSHTransport: SSHTransport {
    /// Asks for a server's login password and saves it, then carries on. Set by the list of Macs.
    var askForPassword: ((KnownServer, @escaping () -> Void) -> Void)?

    func probe(_ target: SSHTarget) -> SSHState {
        do {
            let session = try SSHSession.open(target, signIn: .key)
            defer { session.close() }
            // Who is at the screen: root while it shows the login window.
            guard let result = session.run("stat -f %Su /dev/console"), result.status == 0 else { return .ready }
            let atScreen = result.output.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
            return atScreen == "root" ? .atLoginWindow : .ready
        } catch SSHSession.Failure.refused {
            return .needsKey
        } catch SSHSession.Failure.connectionRefused {
            return .remoteLoginOff
        } catch SSHSession.Failure.hostKeyChanged {
            return .note("Its SSH host key has changed")
        } catch {
            return .unreachable
        }
    }

    func installKey(on target: SSHTarget, serverID: String) -> Bool {
        guard let password = SavedPasswords.password(for: serverID),
            let session = try? SSHSession.open(target, signIn: .password(password))
        else { return false }
        defer { session.close() }
        let key = DeviceSSHKey.publicKeyLine
        let command = "umask 077; mkdir -p ~/.ssh && (grep -qxF '\(key)' ~/.ssh/authorized_keys 2>/dev/null"
            + " || echo '\(key)' >> ~/.ssh/authorized_keys)"
        return session.run(command)?.status == 0
    }

    func unlockDisk(_ target: SSHTarget, serverID: String) -> DiskUnlock {
        guard let password = SavedPasswords.password(for: serverID) else { return .failed }
        // The waiting Mac takes the password, unlocks the disk and hangs up to start up: an accepted
        // password, or the connection closing once it has the password, both mean it unlocked.
        do {
            let session = try SSHSession.open(target, signIn: .password(password), hostKeys: .waitingAfterRestart)
            session.close()
            return .unlocked
        } catch SSHSession.Failure.refused {
            return .refused
        } catch SSHSession.Failure.closedAfterPassword {
            return .unlocked
        } catch {
            return .failed
        }
    }

    func tunnel(to target: SSHTarget, port: UInt16) -> SSHTunnel? {
        guard let session = try? SSHSession.open(target, signIn: .key),
            let localPort = try? session.forward(toPort: Int(port))
        else { return nil }
        return SSHTunnel(localPort: localPort) { session.close() }
    }

    /// Sessions open in Convoy's own terminal.
    var opensSessions: Bool { true }

    func openSession(_ target: SSHTarget) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard var top = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.windows.first?.rootViewController
        else { return }
        while let presented = top.presentedViewController { top = presented }
        top.present(TerminalViewController.presented(for: target), animated: true)
    }

    /// There is no terminal to type the password in, so it is asked for here, saved, and the action
    /// goes on with it.
    func withoutSavedPassword(_ action: SSHAction, server: KnownServer, target: SSHTarget) {
        askForPassword?(server) {
            switch action {
            case .setUp: SSHAccess.shared.setUp(server)
            case .unlockDisk: SSHAccess.shared.unlockDisk(server)
            case .logIn: SSHAccess.shared.logIn(server)
            }
        }
    }

    func logInCouldNotConnect(_ server: KnownServer, target: SSHTarget) {}
}

extension SSHAccess {
    static let platformTransport: SSHTransport = DeviceSSHTransport()
}

/// This device's own SSH key, made the first time it is needed and kept in its keychain, never leaving it.
enum DeviceSSHKey {
    private static let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword, kSecAttrService: "Convoy SSH key", kSecAttrAccount: "device",
    ]

    static let privateKey: Curve25519.Signing.PrivateKey = {
        var search = query
        search[kSecReturnData] = true
        var result: CFTypeRef?
        if SecItemCopyMatching(search as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
            let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data)
        {
            return key
        }
        let key = Curve25519.Signing.PrivateKey()
        var item = query
        item[kSecValueData] = key.rawRepresentation
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrLabel] = "Convoy: this device's SSH key"
        SecItemAdd(item as CFDictionary, nil)
        return key
    }()

    /// The public key as a line for a server's authorized_keys, named after this device.
    static var publicKeyLine: String {
        let name = UIDevice.current.name.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: privateKey).publicKey) + " convoy@\(name)"
    }
}

/// One SSH connection, signed in. Its methods block; call off the main queue.
final class SSHSession {
    enum SignIn {
        case key
        case password(String)
    }

    /// Which host keys a server is held to. A Mac waiting after a restart has an SSH server of its own,
    /// whose key is remembered apart from the one it shows once started.
    enum HostKeys: String {
        case running = "sshHostKeys"
        case waitingAfterRestart = "sshHostKeysBeforeStartUp"
    }

    enum Failure: Error {
        /// The server did not take the key or the password.
        case refused
        case connectionRefused
        case unreachable
        case hostKeyChanged
        /// The connection closed once the password had been sent, without saying whether it was right.
        case closedAfterPassword
    }

    private static let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let channel: Channel
    private var listener: Channel?

    private init(channel: Channel) {
        self.channel = channel
    }

    static func open(_ target: SSHTarget, signIn: SignIn, hostKeys: HostKeys = .running) throws -> SSHSession {
        let eventLoop = group.next()
        let signedIn = SignInOutcome(eventLoop.makePromise(of: Void.self))
        let userAuth = SignInDelegate(user: target.user, signIn: signIn, outcome: signedIn)
        let serverAuth = HostKeyCheck(host: target.host, store: hostKeys)
        let bootstrap = ClientBootstrap(group: eventLoop)
            .connectTimeout(.seconds(8))
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let ssh = NIOSSHHandler(
                        role: .client(.init(userAuthDelegate: userAuth, serverAuthDelegate: serverAuth)),
                        allocator: channel.allocator, inboundChildChannelInitializer: nil)
                    try channel.pipeline.syncOperations.addHandler(ssh)
                    try channel.pipeline.syncOperations.addHandler(SignInWatcher(outcome: signedIn, delegate: userAuth))
                }
            }
        let channel: Channel
        do {
            channel = try bootstrap.connect(host: target.host, port: 22).wait()
        } catch let error as NIOConnectionError {
            let refused = error.connectionErrors.contains { ($0.error as? IOError)?.errnoCode == ECONNREFUSED }
            throw refused ? Failure.connectionRefused : Failure.unreachable
        } catch {
            throw Failure.unreachable
        }
        // Signing in must finish in time too.
        let timeout = eventLoop.scheduleTask(in: .seconds(15)) { signedIn.fail(Failure.unreachable) }
        defer { timeout.cancel() }
        do {
            try signedIn.promise.futureResult.wait()
        } catch {
            channel.close(promise: nil)
            if serverAuth.changed { throw Failure.hostKeyChanged }
            throw error
        }
        return SSHSession(channel: channel)
    }

    /// Runs a shell command and returns its exit status and what it printed, or nil if it could not run.
    func run(_ command: String, timeoutSeconds: Int64 = 20) -> (status: Int, output: String)? {
        let finished = channel.eventLoop.makePromise(of: (Int, String).self)
        let opened = channel.eventLoop.makePromise(of: Channel.self)
        channel.pipeline.handler(type: NIOSSHHandler.self).whenComplete { result in
            guard case .success(let ssh) = result else {
                opened.fail(Failure.unreachable)
                return
            }
            ssh.createChannel(opened, channelType: .session) { child, _ in
                child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.addHandler(CommandHandler(command: command, finished: finished))
                }
            }
        }
        // Out of time, the connection is closed, which ends the command and settles both promises.
        let channel = self.channel
        let timeout = channel.eventLoop.scheduleTask(in: .seconds(timeoutSeconds)) { channel.close(promise: nil) }
        defer { timeout.cancel() }
        guard (try? opened.futureResult.wait()) != nil, let result = try? finished.futureResult.wait() else { return nil }
        return (result.0, result.1)
    }

    /// Listens on a port of this device and carries each connection to it to `port` on the server.
    /// Returns the local port.
    func forward(toPort port: Int) throws -> UInt16 {
        let channel = self.channel
        let listener = try ServerBootstrap(group: channel.eventLoop)
            .serverChannelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
            .childChannelInitializer { inbound in
                channel.pipeline.handler(type: NIOSSHHandler.self).flatMap { ssh in
                    let opened = inbound.eventLoop.makePromise(of: Channel.self)
                    guard let origin = inbound.remoteAddress else { return inbound.eventLoop.makeFailedFuture(Failure.unreachable) }
                    let route = SSHChannelType.DirectTCPIP(targetHost: "localhost", targetPort: port, originatorAddress: origin)
                    ssh.createChannel(opened, channelType: .directTCPIP(route)) { child, _ in
                        child.eventLoop.makeCompletedFuture {
                            let (ours, theirs) = Relay.pair()
                            try child.pipeline.syncOperations.addHandler(ChannelDataWrapper())
                            try child.pipeline.syncOperations.addHandler(ours)
                            try inbound.pipeline.syncOperations.addHandler(theirs)
                        }
                    }
                    return opened.futureResult.map { _ in }
                }
            }
            .bind(host: "127.0.0.1", port: 0).wait()
        self.listener = listener
        guard let localPort = listener.localAddress?.port else { throw Failure.unreachable }
        return UInt16(localPort)
    }

    /// Opens a login shell in a terminal of `cols` by `rows`, as `ssh` does when it is given no command.
    /// What the shell prints goes to `output` and its end to `closed`, both on the connection's thread.
    func shell(cols: Int, rows: Int, output: @escaping ([UInt8]) -> Void, closed: @escaping () -> Void) throws -> SSHShell {
        let opened = channel.eventLoop.makePromise(of: Channel.self)
        channel.pipeline.handler(type: NIOSSHHandler.self).whenComplete { result in
            guard case .success(let ssh) = result else {
                opened.fail(Failure.unreachable)
                return
            }
            ssh.createChannel(opened, channelType: .session) { child, _ in
                child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.addHandler(
                        ShellHandler(cols: cols, rows: rows, output: output, closed: closed))
                }
            }
        }
        return SSHShell(channel: try opened.futureResult.wait())
    }

    func close() {
        listener?.close(promise: nil)
        channel.close(promise: nil)
    }
}

/// A shell on a server: what is typed goes to it, and the terminal's size follows the view's.
final class SSHShell {
    private let channel: Channel

    fileprivate init(channel: Channel) {
        self.channel = channel
    }

    func write(_ bytes: ArraySlice<UInt8>) {
        let buffer = channel.allocator.buffer(bytes: bytes)
        channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer)), promise: nil)
    }

    func resize(cols: Int, rows: Int) {
        let change = SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: cols, terminalRowHeight: rows, terminalPixelWidth: 0, terminalPixelHeight: 0)
        channel.triggerUserOutboundEvent(change, promise: nil)
    }

    func close() {
        channel.close(promise: nil)
    }
}

/// Asks for a terminal and a shell once the channel opens, then passes the shell's output on.
private final class ShellHandler: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias OutboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    private let cols: Int, rows: Int
    private let output: ([UInt8]) -> Void
    private let closed: () -> Void

    init(cols: Int, rows: Int, output: @escaping ([UInt8]) -> Void, closed: @escaping () -> Void) {
        self.cols = cols
        self.rows = rows
        self.output = output
        self.closed = closed
    }

    func handlerAdded(context: ChannelHandlerContext) {
        _ = context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
    }

    func channelActive(context: ChannelHandlerContext) {
        let terminal = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true, term: "xterm-256color", terminalCharacterWidth: cols, terminalRowHeight: rows,
            terminalPixelWidth: 0, terminalPixelHeight: 0, terminalModes: SSHTerminalModes([:]))
        context.triggerUserOutboundEvent(terminal, promise: nil)
        context.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(wantReply: true), promise: nil)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .byteBuffer(var bytes) = unwrapInboundIn(data).data, let read = bytes.readBytes(length: bytes.readableBytes)
        else { return }
        output(read)
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        context.write(data, promise: promise)
    }

    func channelInactive(context: ChannelHandlerContext) {
        closed()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

/// How signing in ended, settled by whichever comes first: success, refusal, the connection closing
/// or the time running out. Used on the connection's event loop only.
private final class SignInOutcome {
    let promise: EventLoopPromise<Void>
    private var settled = false

    init(_ promise: EventLoopPromise<Void>) {
        self.promise = promise
    }

    func succeed() {
        guard !settled else { return }
        settled = true
        promise.succeed(())
    }

    func fail(_ error: Error) {
        guard !settled else { return }
        settled = true
        promise.fail(error)
    }
}

/// Offers the key or the password once. Asked again, the server refused it.
private final class SignInDelegate: NIOSSHClientUserAuthenticationDelegate {
    private let user: String
    private let signIn: SSHSession.SignIn
    private let outcome: SignInOutcome
    /// Read on the connection's event loop only.
    private(set) var offeredPassword = false
    private var offered = false

    init(user: String, signIn: SSHSession.SignIn, outcome: SignInOutcome) {
        self.user = user
        self.signIn = signIn
        self.outcome = outcome
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        guard !offered else {
            outcome.fail(SSHSession.Failure.refused)
            nextChallengePromise.succeed(nil)
            return
        }
        offered = true
        switch signIn {
        case .key where availableMethods.contains(.publicKey):
            let key = NIOSSHPrivateKey(ed25519Key: DeviceSSHKey.privateKey)
            nextChallengePromise.succeed(.init(username: user, serviceName: "", offer: .privateKey(.init(privateKey: key))))
        case .password(let password) where availableMethods.contains(.password):
            offeredPassword = true
            nextChallengePromise.succeed(.init(username: user, serviceName: "", offer: .password(.init(password: password))))
        default:
            outcome.fail(SSHSession.Failure.refused)
            nextChallengePromise.succeed(nil)
        }
    }
}

/// Says when signing in has finished, or that the connection closed first.
private final class SignInWatcher: ChannelInboundHandler {
    typealias InboundIn = Any
    private let outcome: SignInOutcome
    private let delegate: SignInDelegate

    init(outcome: SignInOutcome, delegate: SignInDelegate) {
        self.outcome = outcome
        self.delegate = delegate
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent { outcome.succeed() }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        outcome.fail(delegate.offeredPassword ? SSHSession.Failure.closedAfterPassword : SSHSession.Failure.unreachable)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

/// Holds a server to the host key it showed the first time, as `StrictHostKeyChecking=accept-new` does.
private final class HostKeyCheck: NIOSSHClientServerAuthenticationDelegate {
    private let host: String
    private let store: SSHSession.HostKeys
    /// True when the server showed a different key from the one remembered.
    private(set) var changed = false

    init(host: String, store: SSHSession.HostKeys) {
        self.host = host
        self.store = store
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let shown = String(openSSHPublicKey: hostKey)
        var known = UserDefaults.standard.dictionary(forKey: store.rawValue) as? [String: String] ?? [:]
        if let remembered = known[host], remembered != shown {
            changed = true
            validationCompletePromise.fail(SSHSession.Failure.hostKeyChanged)
            return
        }
        known[host] = shown
        UserDefaults.standard.set(known, forKey: store.rawValue)
        validationCompletePromise.succeed(())
    }
}

/// Runs one command on a session channel and gathers what it prints.
private final class CommandHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    private let command: String
    private let finished: EventLoopPromise<(Int, String)>
    private var output = ""
    private var status = -1

    init(command: String, finished: EventLoopPromise<(Int, String)>) {
        self.command = command
        self.finished = finished
    }

    func handlerAdded(context: ChannelHandlerContext) {
        _ = context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
    }

    func channelActive(context: ChannelHandlerContext) {
        context.triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true), promise: nil)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard case .byteBuffer(var bytes) = message.data, output.utf8.count < 200_000 else { return }
        output += bytes.readString(length: bytes.readableBytes) ?? ""
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let exit = event as? SSHChannelRequestEvent.ExitStatus { status = exit.exitStatus }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        finished.succeed((status, output))
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

/// Turns a tunnel channel's SSH messages into plain bytes and back.
private final class ChannelDataWrapper: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .channel = unwrapInboundIn(data).type, case .byteBuffer(let bytes) = unwrapInboundIn(data).data else { return }
        context.fireChannelRead(wrapInboundOut(bytes))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(unwrapOutboundIn(data)))), promise: promise)
    }
}

/// Passes everything read on one channel to another and back, as SwiftNIO SSH's own example does.
private final class Relay: ChannelDuplexHandler {
    typealias InboundIn = NIOAny
    typealias OutboundIn = NIOAny
    typealias OutboundOut = NIOAny

    private var partner: Relay?
    private var context: ChannelHandlerContext?
    private var pendingRead = false

    static func pair() -> (Relay, Relay) {
        let first = Relay()
        let second = Relay()
        first.partner = second
        second.partner = first
        return (first, second)
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        if context.channel.isWritable { partner?.partnerBecameWritable() }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        partner = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        partner?.context?.write(data, promise: nil)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        partner?.context?.flush()
    }

    func channelInactive(context: ChannelHandlerContext) {
        partner?.context?.close(promise: nil)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, case .inputClosed = event { partner?.context?.close(mode: .output, promise: nil) }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        partner?.context?.close(promise: nil)
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable { partner?.partnerBecameWritable() }
    }

    func read(context: ChannelHandlerContext) {
        if partner?.context?.channel.isWritable == true {
            context.read()
        } else {
            pendingRead = true
        }
    }

    private func partnerBecameWritable() {
        guard pendingRead else { return }
        pendingRead = false
        context?.read()
    }
}
