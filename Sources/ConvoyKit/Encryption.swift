import CryptoKit
import Foundation
import Network
import Security

/// Everything Convoy sends goes over TLS 1.3, the encryption HTTPS uses. Nobody issues a server its
/// certificate: a server makes its own the first time it runs, so a viewer has no authority to check
/// it against. Instead a viewer remembers each server's certificate the first time it sees it, and
/// from then on connects to that server only while it shows the same one, as SSH does with host keys.
enum Encryption {
    #if os(macOS)
    /// The server's certificate and its private key, made once and kept in Application Support.
    /// Nil if it could not be made; a server then does not start, rather than send anything in the clear.
    static let serverIdentity: sec_identity_t? = {
        guard let identity = loadIdentity() ?? makeIdentity() else { return nil }
        return sec_identity_create(identity)
    }()
    #endif

    /// A certificate's SHA-256, written as hex: what a viewer remembers it by.
    static func fingerprint(of certificate: SecCertificate) -> String {
        let bytes = SecCertificateCopyData(certificate) as Data
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func serverOptions(_ identity: sec_identity_t) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        return tls
    }

    /// For a viewer: accepts the server's certificate if it is `expected`, or any when nothing is
    /// expected yet, and notes in `peer` which one it was.
    static func clientOptions(expecting expected: String?, peer: PeerCertificate) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            guard let leaf = chain?.first else {
                complete(false)
                return
            }
            let seen = fingerprint(of: leaf)
            let accepted = expected == nil || expected == seen
            peer.record(seen, accepted: accepted)
            complete(accepted)
        }, verifyQueue)
        return tls
    }

    private static let verifyQueue = DispatchQueue(label: "convoy.tls-verify")

    // Only a Mac is a server, so only a Mac makes a certificate of its own.
    #if os(macOS)
    private static let passphrase = "convoy"

    private static var identityFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Convoy/server.p12")
    }

    private static func loadIdentity() -> SecIdentity? {
        guard let data = try? Data(contentsOf: identityFile) else { return nil }
        // Kept in memory only: nothing is added to the keychain, so nothing ever asks for it.
        let options: [CFString: Any] = [kSecImportExportPassphrase: passphrase, kSecImportToMemoryOnly: true]
        var items: CFArray?
        guard SecPKCS12Import(data as CFData, options as CFDictionary, &items) == errSecSuccess,
            let value = (items as? [[CFString: Any]])?.first?[kSecImportItemIdentity] as CFTypeRef?,
            CFGetTypeID(value) == SecIdentityGetTypeID()
        else { return nil }
        // The type was checked on the line above.
        return (value as! SecIdentity)
    }

    /// Makes a P-256 key and a certificate for it with the openssl that comes with macOS. The file
    /// is readable by this user only; the passphrase is only there because the format needs one.
    private static func makeIdentity() -> SecIdentity? {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("convoy-identity-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: work) }
        let key = work.appendingPathComponent("key.pem").path
        let certificate = work.appendingPathComponent("certificate.pem").path
        let bundle = work.appendingPathComponent("server.p12").path
        guard (try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)) != nil,
            openssl(["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", key]),
            openssl(["req", "-new", "-x509", "-key", key, "-days", "7300", "-subj", "/CN=Convoy server", "-out", certificate]),
            openssl(["pkcs12", "-export", "-inkey", key, "-in", certificate, "-out", bundle, "-passout", "pass:" + passphrase])
        else { return nil }
        let folder = identityFile.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: identityFile)
        guard (try? FileManager.default.moveItem(at: URL(fileURLWithPath: bundle), to: identityFile)) != nil else { return nil }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: identityFile.path)
        // The server keeps its identity: viewers keep what they hold for it (a saved password, pinned
        // apps). One that already remembered an older certificate for it is told the certificate changed.
        return loadIdentity()
    }

    private static func openssl(_ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = arguments
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
    #endif
}

/// Which certificate the far side of a connection showed, and whether it was refused for not being
/// the one expected. Written on TLS's queue, read on the connection's.
final class PeerCertificate {
    private let lock = NSLock()
    private var seen: String?
    private var refused = false

    func record(_ fingerprint: String, accepted: Bool) {
        lock.lock()
        seen = fingerprint
        refused = !accepted
        lock.unlock()
    }

    var fingerprint: String? {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }

    var wasRefused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return refused
    }
}
