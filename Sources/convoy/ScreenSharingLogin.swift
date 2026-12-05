import CommonCrypto
import CryptoKit
import Darwin
import Foundation

/// Logs a Mac in at its login window by typing the password through that Mac's own Screen Sharing.
/// Nothing can type into the login window from outside macOS's own services, but Screen Sharing can,
/// and it is reached here invisibly, through an SSH tunnel so the password never crosses the network
/// in the clear.
///
/// Screen Sharing speaks the VNC protocol with Apple's additions. Signing in (security type 30):
/// the two sides agree a shared secret with Diffie-Hellman, and the name and password go encrypted
/// with AES-128 under the MD5 of that secret. Apple's viewer then asks for control (otherwise the
/// session only watches) and sends keys as events encrypted the same way. The control request and the
/// encrypted key events are undocumented; they follow the open-source noVNC-ARD client.
enum ScreenSharingLogin {
    /// Types `password` and Return at the login window of `user@host`. Returns what went wrong, or nil
    /// once the keys have been sent; whether they logged in is for the caller to check. Blocks; call
    /// off the main queue.
    static func logIn(user: String, host: String, password: String) -> String? {
        guard let port = freeLocalPort() else { return "No local port for the tunnel" }
        let tunnel = Process()
        tunnel.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        tunnel.arguments = [
            "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes", "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ConnectTimeout=8", "-N", "-L", "\(port):localhost:5900", "\(user)@\(host)",
        ]
        tunnel.standardOutput = FileHandle.nullDevice
        tunnel.standardError = FileHandle.nullDevice
        guard (try? tunnel.run()) != nil else { return "Could not open an SSH tunnel" }
        defer { tunnel.terminate() }
        var connection: Socket?
        for _ in 0..<80 where connection == nil {
            connection = Socket(port: port)
            if connection == nil { usleep(100_000) }
        }
        guard let socket = connection else { return "Its Screen Sharing did not answer" }
        return signInAndType(socket, user: user, password: password)
    }

    private static func signInAndType(_ socket: Socket, user: String, password: String) -> String? {
        guard let version = socket.read(12), socket.send(version), let count = socket.read(1)?.first,
            let types = socket.read(Int(count))
        else { return "Its Screen Sharing did not answer" }
        guard types.contains(30) else { return "Its Screen Sharing does not offer sign-in with a password" }
        guard socket.send([30]), let header = socket.read(4) else { return "Its Screen Sharing stopped answering" }
        let generator = UInt32(header[0]) << 8 | UInt32(header[1])
        let length = Int(header[2]) << 8 | Int(header[3])
        guard (64...1024).contains(length), let prime = socket.read(length), let serverPublic = socket.read(length),
            prime.last.map({ $0 & 1 == 1 }) == true
        else { return "Its Screen Sharing sent a sign-in it cannot use" }

        var secretBytes = [UInt8](repeating: 0, count: 64)
        guard SecRandomCopyBytes(kSecRandomDefault, secretBytes.count, &secretBytes) == errSecSuccess else {
            return "No random numbers for the sign-in"
        }
        let modulus = LargeNumber(bigEndian: prime)
        let secret = LargeNumber(bigEndian: secretBytes)
        let ownPublic = LargeNumber.power(LargeNumber(generator), secret, modulo: modulus)
        let shared = LargeNumber.power(LargeNumber(bigEndian: serverPublic), secret, modulo: modulus)
        let key = Array(Insecure.MD5.hash(data: shared.bigEndianBytes(count: length)))

        guard let name = field(user), let secretField = field(password),
            let credentials = encrypt(name + secretField, key: key)
        else { return "The account name or password is too long to send" }
        guard socket.send(credentials + ownPublic.bigEndianBytes(count: length)), let result = socket.read(4) else {
            return "Its Screen Sharing stopped answering"
        }
        guard result == [0, 0, 0, 0] else { return "Its Screen Sharing did not accept the saved password" }

        // Share the screen with any other viewer, then read the screen's size and name, which are not needed.
        guard socket.send([1]), socket.read(20) != nil, let nameLength = socket.read(4),
            socket.read(Int(nameLength.reduce(0) { $0 << 8 | Int($1) })) != nil
        else { return "Its Screen Sharing stopped answering" }

        // Say what we are, as Apple's own viewer does, and ask for control rather than only watching.
        var viewerInfo: [UInt8] = [0x21, 0, 0, 62, 0, 1, 0, 0, 0, 2]
        for number: UInt32 in [6, 1, 0, 15, 0, 0] { viewerInfo += bigEndian(number) }
        var capabilities = [UInt8](repeating: 0, count: 32)
        for (index, value) in [(0, 0xB0), (2, 0x0C), (3, 0x03), (4, 0x90), (10, 0x40)] { capabilities[index] = UInt8(value) }
        guard socket.send(viewerInfo + capabilities), socket.send([0x0A, 0, 0, 1]) else { return "Its Screen Sharing stopped answering" }

        // Shift first, to wake a sleeping display without typing anything.
        usleep(300_000)
        guard press(0xFFE1, unicode: 0, key: key, on: socket) else { return "Its Screen Sharing stopped answering" }
        usleep(2_000_000)
        for scalar in password.unicodeScalars {
            let keysym = scalar.value < 0x100 ? scalar.value : 0x0100_0000 | scalar.value
            guard press(keysym, unicode: UInt16(clamping: scalar.value), key: key, on: socket) else {
                return "Its Screen Sharing stopped answering"
            }
        }
        guard press(0xFF0D, unicode: 0, key: key, on: socket) else { return "Its Screen Sharing stopped answering" }
        usleep(1_000_000)
        return nil
    }

    /// A key pressed and let go, as Apple's encrypted key events: a 16-byte block under the sign-in key.
    private static func press(_ keysym: UInt32, unicode: UInt16, key: [UInt8], on socket: Socket) -> Bool {
        for down: UInt8 in [1, 0] {
            let stamp = UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970 * 1000))
            let block: [UInt8] = [0xFF, down] + bigEndian(keysym) + bigEndian(stamp) + [0, 0, 0, 0]
                + [UInt8(unicode >> 8), UInt8(unicode & 0xFF)]
            guard let sealed = encrypt(block, key: key), socket.send([0x10, 0] + sealed) else { return false }
            usleep(40_000)
        }
        return true
    }

    /// A name or password as the sign-in wants it: UTF-8, ended with a zero, filled to 64 bytes with random ones.
    private static func field(_ text: String) -> [UInt8]? {
        let bytes = Array(text.utf8) + [0]
        guard bytes.count <= 64 else { return nil }
        var filler = [UInt8](repeating: 0, count: 64 - bytes.count)
        _ = SecRandomCopyBytes(kSecRandomDefault, filler.count, &filler)
        return bytes + filler
    }

    /// AES-128 in ECB mode, which is what the sign-in uses. `data` is a whole number of 16-byte blocks.
    private static func encrypt(_ data: [UInt8], key: [UInt8]) -> [UInt8]? {
        var output = [UInt8](repeating: 0, count: data.count)
        var moved = 0
        let status = CCCrypt(
            CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionECBMode), key, key.count, nil, data,
            data.count, &output, output.count, &moved)
        return status == kCCSuccess ? output : nil
    }

    private static func bigEndian(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
    }

    /// A port on this Mac nothing is using: the system picks one, which is then given back for the tunnel.
    private static func freeLocalPort() -> UInt16? {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, size) == 0 && getsockname(descriptor, $0, &size) == 0
            }
        }
        return bound ? UInt16(bigEndian: address.sin_port) : nil
    }
}

/// A plain TCP connection to a port on this Mac, read and written in whole pieces, giving up after 10 s.
private final class Socket {
    private let descriptor: Int32

    init?(port: UInt16) {
        descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard connected else {
            close(descriptor)
            return nil
        }
    }

    deinit {
        close(descriptor)
    }

    func send(_ bytes: [UInt8]) -> Bool {
        var sent = 0
        while sent < bytes.count {
            let result = bytes.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress! + sent, bytes.count - sent, 0) }
            guard result > 0 else { return false }
            sent += result
        }
        return true
    }

    func read(_ count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        var received = 0
        while received < count {
            let result = bytes.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress! + received, count - received, 0) }
            guard result > 0 else { return nil }
            received += result
        }
        return bytes
    }
}

/// Whole numbers as large as the sign-in needs (1,024 to 8,192 bits), with just the one operation it
/// uses: raising a number to a power, keeping the remainder after dividing by a prime. Kept as 32-bit
/// words, least significant first; the power uses Montgomery multiplication, so no division is needed.
struct LargeNumber: Equatable {
    var words: [UInt32]

    init(_ value: UInt32) {
        words = [value]
    }

    init(bigEndian bytes: [UInt8]) {
        var words: [UInt32] = []
        var index = bytes.count
        while index > 0 {
            let start = max(0, index - 4)
            words.append(bytes[start..<index].reduce(0) { $0 << 8 | UInt32($1) })
            index = start
        }
        self.words = words.isEmpty ? [0] : words
    }

    func bigEndianBytes(count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        for (index, word) in words.enumerated() {
            for shift in 0..<4 {
                let position = count - 1 - (index * 4 + shift)
                if position >= 0 { bytes[position] = UInt8(truncatingIfNeeded: word >> (8 * UInt32(shift))) }
            }
        }
        return bytes
    }

    /// (base ^ exponent) mod modulus, for an odd modulus and a base smaller than it.
    static func power(_ base: LargeNumber, _ exponent: LargeNumber, modulo modulus: LargeNumber) -> LargeNumber {
        let modulusWords = modulus.words
        let size = modulusWords.count
        // The inverse of the lowest word, by Newton's method, negated: what each Montgomery step needs.
        var inverse: UInt32 = 1
        for _ in 0..<5 { inverse = inverse &* (2 &- modulusWords[0] &* inverse) }
        let step = 0 &- inverse

        func padded(_ number: [UInt32]) -> [UInt32] {
            Array((number + [UInt32](repeating: 0, count: size)).prefix(size))
        }

        func isAtLeastModulus(_ value: [UInt32], top: UInt32) -> Bool {
            if top != 0 { return true }
            for index in stride(from: size - 1, through: 0, by: -1) where value[index] != modulusWords[index] {
                return value[index] > modulusWords[index]
            }
            return true
        }

        func subtractModulus(_ value: inout [UInt32]) {
            var borrow: UInt64 = 0
            for index in 0..<size {
                let difference = UInt64(value[index]) &- UInt64(modulusWords[index]) &- borrow
                value[index] = UInt32(truncatingIfNeeded: difference)
                borrow = difference >> 63
            }
        }

        // a × b ÷ R mod modulus, where R is 2 to the power of 32 × size.
        func multiply(_ first: [UInt32], _ second: [UInt32]) -> [UInt32] {
            var total = [UInt32](repeating: 0, count: size + 2)
            for outer in 0..<size {
                var carry: UInt64 = 0
                for inner in 0..<size {
                    let sum = UInt64(total[inner]) + UInt64(first[inner]) * UInt64(second[outer]) + carry
                    total[inner] = UInt32(truncatingIfNeeded: sum)
                    carry = sum >> 32
                }
                var sum = UInt64(total[size]) + carry
                total[size] = UInt32(truncatingIfNeeded: sum)
                total[size + 1] = UInt32(sum >> 32)
                let factor = total[0] &* step
                sum = UInt64(total[0]) + UInt64(factor) * UInt64(modulusWords[0])
                carry = sum >> 32
                for inner in 1..<size {
                    sum = UInt64(total[inner]) + UInt64(factor) * UInt64(modulusWords[inner]) + carry
                    total[inner - 1] = UInt32(truncatingIfNeeded: sum)
                    carry = sum >> 32
                }
                sum = UInt64(total[size]) + carry
                total[size - 1] = UInt32(truncatingIfNeeded: sum)
                total[size] = total[size + 1] + UInt32(sum >> 32)
                total[size + 1] = 0
            }
            var result = Array(total[0..<size])
            if isAtLeastModulus(result, top: total[size]) { subtractModulus(&result) }
            return result
        }

        // R² mod modulus, by doubling 1 that many times and keeping it below the modulus.
        var squareOfR = padded([1])
        for _ in 0..<(64 * size) {
            var carry: UInt32 = 0
            for index in 0..<size {
                let word = squareOfR[index]
                squareOfR[index] = word << 1 | carry
                carry = word >> 31
            }
            if isAtLeastModulus(squareOfR, top: carry) { subtractModulus(&squareOfR) }
        }

        let montgomeryBase = multiply(padded(base.words), squareOfR)
        var result = multiply(padded([1]), squareOfR)
        for word in exponent.words.reversed() {
            for bit in stride(from: 31, through: 0, by: -1) {
                result = multiply(result, result)
                if word >> UInt32(bit) & 1 == 1 { result = multiply(result, montgomeryBase) }
            }
        }
        var plain = multiply(result, padded([1]))
        while plain.count > 1, plain.last == 0 { plain.removeLast() }
        return LargeNumber(words: plain)
    }

    private init(words: [UInt32]) {
        self.words = words
    }
}
