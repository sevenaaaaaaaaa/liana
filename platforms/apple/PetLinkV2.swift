import Foundation
import Network
import CryptoKit
import Security

/// Windows `liana-link.exe --petlink` 使用的 PetLink v2 传输层。
///
/// 与 Apple 之间的 TLS-PSK 不同，v2 直接在 TCP 上做双向 HMAC 认证，再用两把
/// 独立的 AES-256-GCM 密钥逐帧加密。握手与帧格式与 `platforms/windows/liana_link.cpp`
/// 保持逐字节一致：
///
///   C->S  LIANA2 <hex nonce_c>\n
///   S->C  LIANA2 <hex nonce_s> <hex HMAC(psk, "liana-petlink-v2|server-proof|" || nc || ns)>\n
///   C->S  <hex HMAC(psk, "liana-petlink-v2|client-proof|" || nc || ns)>\n
///   S->C  OK\n
///
/// 之后每帧：4 字节大端长度 + AES-256-GCM(密文 || 16 字节 tag)，nonce 为
/// 4 字节 0 + 8 字节大端递增计数器，两个方向各自计数。PSK 本身永不上网。
enum PetLinkV2 {
    static let helloTag = "LIANA2"
    static let nonceBytes = 32
    static let maxPlainBytes = 2 * 1024 * 1024 + 4096
    static let fileChunkBytes = 64 * 1024
    static let maxClipboardBytes = 4096
    static let defaultPort: UInt16 = 47832
    static let handshakeLineBytes = 512

    static func parameters() -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
    }

    static func transcript(_ label: String, _ nonceC: Data, _ nonceS: Data) -> Data {
        var out = Data("liana-petlink-v2|\(label)|".utf8)
        out.append(nonceC)
        out.append(nonceS)
        return out
    }

    static func frameNonce(_ counter: UInt64) -> Data {
        var out = Data(repeating: 0, count: 4)
        var big = counter.bigEndian
        withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
        return out
    }

    static func hmac(_ data: Data, key: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    static func verify(_ mac: Data, data: Data, key: Data) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: data, using: SymmetricKey(data: key))
    }

    static func randomNonce() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: nonceBytes)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw PetLink.Failure.message("无法生成安全随机数。")
        }
        return Data(bytes)
    }

    static func bytes(fromHex hex: String) -> Data? {
        let chars = Array(hex.utf8)
        guard !chars.isEmpty, chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = hexValue(chars[i]), let lo = hexValue(chars[i + 1]) else { return nil }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    private static func hexValue(_ c: UInt8) -> UInt8? {
        switch c {
        case 0x30...0x39: return c - 0x30
        case 0x61...0x66: return c - 0x61 + 10
        case 0x41...0x46: return c - 0x41 + 10
        default: return nil
        }
    }
}

/// PetLink v2 的失败原因（String 字面量可直接作为失败值）。
struct PetLinkV2Failure: Error, ExpressibleByStringLiteral, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    init(stringLiteral value: String) { self.message = value }
    var description: String { message }
}

/// 顺序字节流读取器：握手按行读取，加密帧按定长读取，已读到的多余字节留在缓冲区。
private final class PetLinkV2Reader {
    private let connection: NWConnection
    private var buffer: [UInt8] = []
    private var broken = false

    init(_ connection: NWConnection) { self.connection = connection }

    func readLine(maxLength: Int, completion: @escaping (Result<Data, PetLinkV2Failure>) -> Void) {
        if let newline = buffer.firstIndex(of: 0x0A) {
            var line = Array(buffer[..<newline])
            buffer.removeFirst(newline + 1)
            if line.last == 0x0D { line.removeLast() }
            completion(.success(Data(line)))
            return
        }
        if buffer.count > maxLength {
            broken = true
            completion(.failure("握手消息过长。"))
            return
        }
        fetch(maxLength: max(1, maxLength + 1 - buffer.count)) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let message): completion(.failure(message))
            case .success: self.readLine(maxLength: maxLength, completion: completion)
            }
        }
    }

    func readExact(_ count: Int, completion: @escaping (Result<Data, PetLinkV2Failure>) -> Void) {
        if count == 0 { completion(.success(Data())); return }
        if buffer.count >= count {
            let data = Data(buffer[..<count])
            buffer.removeFirst(count)
            completion(.success(data))
            return
        }
        fetch(maxLength: count - buffer.count) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let message): completion(.failure(message))
            case .success: self.readExact(count, completion: completion)
            }
        }
    }

    private func fetch(maxLength: Int, completion: @escaping (Result<Void, PetLinkV2Failure>) -> Void) {
        guard !broken else { completion(.failure("连接已关闭。")); return }
        let limit = max(1, min(maxLength, 65_536))
        connection.receive(minimumIncompleteLength: 1, maximumLength: limit) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                self.broken = true
                completion(.failure(PetLinkV2Failure("连接失败：\(error.localizedDescription)")))
                return
            }
            if let data, !data.isEmpty { self.buffer.append(contentsOf: data) }
            if isComplete && (data?.isEmpty ?? true) {
                self.broken = true
                completion(.failure("连接已关闭。"))
                return
            }
            completion(.success(()))
        }
    }
}

final class PetLinkV2Channel {
    enum Role { case client, server }

    let connection: NWConnection
    let role: Role
    var onAuthenticated: (() -> Void)?
    var onClose: ((String) -> Void)?

    private let psk: Data
    private var reader: PetLinkV2Reader?
    private var txKey: SymmetricKey?
    private var rxKey: SymmetricKey?
    private var txCounter: UInt64 = 0
    private var rxCounter: UInt64 = 0
    private var started = false
    private var closed = false
    private var receiving = false
    private var timeout: DispatchWorkItem?

    init(_ connection: NWConnection, role: Role, key: Data) {
        precondition(key.count == 32)
        self.connection = connection
        self.role = role
        self.psk = key
    }

    func start() {
        guard !started else { return }
        started = true
        armTimeout(20)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.closed else { return }
            switch state {
            case .ready:
                self.reader = PetLinkV2Reader(self.connection)
                self.handshake()
            case .failed(let error): self.close("连接失败：\(error.localizedDescription)")
            case .cancelled: self.close("连接已关闭。")
            case .waiting(let error): self.close("无法连接：\(error.localizedDescription)")
            default: break
            }
        }
        connection.start(queue: PetLink.queue)
    }

    /// 安静地结束连接：用于请求正常完成后，不把关闭当成错误回调给上层。
    func finish() {
        onClose = nil
        onAuthenticated = nil
        close("")
    }

    func close(_ reason: String) {
        guard !closed else { return }
        closed = true
        timeout?.cancel()
        timeout = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClose?(reason)
    }

    private func handshake() {
        do {
            switch role {
            case .client:
                let nonceC = try PetLinkV2.randomNonce()
                sendLine("\(PetLinkV2.helloTag) \(PetLink.hex(nonceC))") { [weak self] ok in
                    guard let self, ok, !self.closed else { return }
                    self.readHandshakeLine { result in
                        switch result {
                        case .failure(let message): self.close(message.message)
                        case .success(let line):
                            self.acceptServerHello(line: line, nonceC: nonceC)
                        }
                    }
                }
            case .server:
                readHandshakeLine { [weak self] result in
                    guard let self else { return }
                    switch result {
                    case .failure(let message): self.close(message.message)
                    case .success(let line): self.acceptClientHello(line: line)
                    }
                }
            }
        } catch {
            close(error.localizedDescription)
        }
    }

    private func readHandshakeLine(completion: @escaping (Result<Data, PetLinkV2Failure>) -> Void) {
        guard let reader else { completion(.failure("连接未就绪。")); return }
        reader.readLine(maxLength: PetLinkV2.handshakeLineBytes) { result in
            guard !self.closed else { return }
            completion(result)
        }
    }

    private func acceptClientHello(line: Data) {
        guard let text = String(data: line, encoding: .utf8), text.hasPrefix(PetLinkV2.helloTag + " ") else {
            close("握手格式无效。")
            return
        }
        let rest = text.dropFirst(PetLinkV2.helloTag.count + 1)
        guard !rest.contains(" "), let nonceC = PetLinkV2.bytes(fromHex: String(rest)), nonceC.count == PetLinkV2.nonceBytes else {
            close("握手随机数无效。")
            return
        }
        do {
            let nonceS = try PetLinkV2.randomNonce()
            let proof = PetLinkV2.hmac(PetLinkV2.transcript("server-proof", nonceC, nonceS), key: psk)
            sendLine("\(PetLinkV2.helloTag) \(PetLink.hex(nonceS)) \(PetLink.hex(proof))") { [weak self] ok in
                guard let self, ok, !self.closed else { return }
                self.readHandshakeLine { result in
                    switch result {
                    case .failure(let message): self.close(message.message)
                    case .success(let line):
                        guard let proofText = String(data: line, encoding: .utf8),
                              let clientProof = PetLinkV2.bytes(fromHex: proofText),
                              PetLinkV2.verify(clientProof, data: PetLinkV2.transcript("client-proof", nonceC, nonceS), key: self.psk) else {
                            self.sendRaw(Data("AUTH_FAIL\n".utf8)) { _ in
                                self.close("配对认证失败：对端配对码已更换，或对端不是松萝 PetLink v2 设备。")
                            }
                            return
                        }
                        self.deriveKeys(nonceC: nonceC, nonceS: nonceS, server: true) { [weak self] error in
                            guard let self else { return }
                            if let error { self.close(error); return }
                            self.sendLine("OK") { ok in
                                guard ok, !self.closed else { return }
                                self.authenticated()
                            }
                        }
                    }
                }
            }
        } catch {
            close(error.localizedDescription)
        }
    }

    private func acceptServerHello(line: Data, nonceC: Data) {
        guard let text = String(data: line, encoding: .utf8),
              text.hasPrefix(PetLinkV2.helloTag + " ") else {
            close("握手响应格式无效。")
            return
        }
        let parts = text.dropFirst(PetLinkV2.helloTag.count + 1).split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let nonceS = PetLinkV2.bytes(fromHex: String(parts[0])), nonceS.count == PetLinkV2.nonceBytes,
              let serverProof = PetLinkV2.bytes(fromHex: String(parts[1])),
              PetLinkV2.verify(serverProof, data: PetLinkV2.transcript("server-proof", nonceC, nonceS), key: psk) else {
            close("配对认证失败：对端配对码已更换，或对端不是松萝 PetLink v2 设备。")
            return
        }
        let clientProof = PetLinkV2.hmac(PetLinkV2.transcript("client-proof", nonceC, nonceS), key: psk)
        sendLine(PetLink.hex(clientProof)) { [weak self] ok in
            guard let self, ok, !self.closed else { return }
            self.readHandshakeLine { result in
                switch result {
                case .failure(let message): self.close(message.message)
                case .success(let line):
                    guard String(data: line, encoding: .utf8) == "OK" else {
                        self.close("配对认证失败：对端配对码已更换，或对端不是松萝 PetLink v2 设备。")
                        return
                    }
                    self.deriveKeys(nonceC: nonceC, nonceS: nonceS, server: false) { [weak self] error in
                        guard let self else { return }
                        if let error { self.close(error); return }
                        self.authenticated()
                    }
                }
            }
        }
    }

    private func deriveKeys(nonceC: Data, nonceS: Data, server: Bool, completion: (String?) -> Void) {
        let c2s = PetLinkV2.hmac(PetLinkV2.transcript("key-c2s", nonceC, nonceS), key: psk)
        let s2c = PetLinkV2.hmac(PetLinkV2.transcript("key-s2c", nonceC, nonceS), key: psk)
        guard c2s.count == 32, s2c.count == 32 else {
            completion("密钥派生失败。")
            return
        }
        txKey = SymmetricKey(data: server ? s2c : c2s)
        rxKey = SymmetricKey(data: server ? c2s : s2c)
        completion(nil)
    }

    private func authenticated() {
        armTimeout(300)
        onAuthenticated?()
    }

    func sendFrame(_ plaintext: Data, completion: ((Bool) -> Void)? = nil) {
        guard !closed, let key = txKey else { completion?(false); return }
        guard plaintext.count <= PetLinkV2.maxPlainBytes else {
            close("消息超过 2MB 上限。")
            completion?(false)
            return
        }
        do {
            let nonce = try AES.GCM.Nonce(data: PetLinkV2.frameNonce(txCounter))
            let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce)
            let cipherLength = sealed.ciphertext.count + sealed.tag.count
            var wire = Data(capacity: 4 + cipherLength)
            var header = UInt32(cipherLength).bigEndian
            withUnsafeBytes(of: &header) { wire.append(contentsOf: $0) }
            wire.append(sealed.ciphertext)
            wire.append(sealed.tag)
            txCounter &+= 1
            sendRaw(wire) { [weak self] ok in
                guard let self else { completion?(false); return }
                if ok { self.armTimeout(300) }
                completion?(ok)
            }
        } catch {
            close("加密发送失败：\(error.localizedDescription)")
            completion?(false)
        }
    }

    func receiveFrame(completion: @escaping (Result<Data, PetLinkV2Failure>) -> Void) {
        guard !closed, let reader, let key = rxKey else {
            completion(.failure("连接未就绪。"))
            return
        }
        guard !receiving else {
            completion(.failure("读取冲突。"))
            return
        }
        receiving = true
        reader.readExact(4) { [weak self] headerResult in
            guard let self else { return }
            switch headerResult {
            case .failure(let message):
                self.receiving = false
                completion(.failure(message))
            case .success(let header):
                let length = header.reduce(0) { ($0 << 8) | Int($1) }
                guard length >= 16, length <= PetLinkV2.maxPlainBytes + 16 else {
                    self.receiving = false
                    self.close("消息长度无效。")
                    completion(.failure("消息长度无效。"))
                    return
                }
                reader.readExact(length) { [weak self] bodyResult in
                    guard let self else { return }
                    self.receiving = false
                    switch bodyResult {
                    case .failure(let message):
                        completion(.failure(message))
                    case .success(let body):
                        let ciphertext = body.prefix(length - 16)
                        let tag = body.suffix(16)
                        do {
                            let nonce = try AES.GCM.Nonce(data: PetLinkV2.frameNonce(self.rxCounter))
                            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: Data(ciphertext), tag: Data(tag))
                            let plaintext = try AES.GCM.open(box, using: key)
                            self.rxCounter &+= 1
                            self.armTimeout(300)
                            completion(.success(plaintext))
                        } catch {
                            self.close("消息解密失败。")
                            completion(.failure("消息解密失败。"))
                        }
                    }
                }
            }
        }
    }

    private func sendLine(_ line: String, completion: @escaping (Bool) -> Void) {
        sendRaw(Data((line + "\n").utf8), completion: completion)
    }

    private func sendRaw(_ data: Data, completion: @escaping (Bool) -> Void) {
        guard !closed else { completion(false); return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { completion(false); return }
            if let error {
                self.close("发送失败：\(error.localizedDescription)")
                completion(false)
            } else {
                completion(true)
            }
        })
    }

    private func armTimeout(_ seconds: Double) {
        timeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.close("连接超时，请保持两端开启后重试。")
        }
        timeout = work
        PetLink.queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}
