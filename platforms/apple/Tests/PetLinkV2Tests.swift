import Foundation
import Network
import CryptoKit

private func referenceSyncStoreURL() -> URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Liana", isDirectory: true)
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base.appendingPathComponent("sync-store.wire")
}

/// 模拟 Windows `liana-link.exe --petlink` 服务端：握手与帧由 PetLinkV2Channel 承载，
/// 高层只按 Windows 的命令语义（CLIP_PUSH / CLIP_PULL / FILE_SEND / SYNC_CRDT）应答。
private final class MockWindowsServer {
    let key: Data
    let listener: NWListener
    var port: UInt16?
    var onReady: ((UInt16) -> Void)?
    var pushedClipboard: String?
    var sentFileName: String?
    var sentFile = Data()
    var receivedWire: String?
    var channels: [PetLinkV2Channel] = []

    init(key: Data) throws {
        self.key = key
        self.listener = try NWListener(using: PetLinkV2.parameters(), on: .any)
    }

    func start() {
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if let port = self.listener.port?.rawValue {
                    self.port = port
                    self.onReady?(port)
                }
            case .failed(let error):
                fatalError("Mock Windows server failed: \(error.localizedDescription)")
            default: break
            }
        }
        listener.start(queue: PetLink.queue)
    }

    private func accept(_ connection: NWConnection) {
        let channel = PetLinkV2Channel(connection, role: .server, key: key)
        channels.append(channel)
        channel.onAuthenticated = { [weak self, weak channel] in
            guard let self, let channel else { return }
            self.receiveRequest(channel)
        }
        channel.onClose = { [weak self, weak channel] _ in
            guard let self, let channel else { return }
            self.channels.removeAll { $0 === channel }
        }
        channel.start()
    }

    private func receiveRequest(_ channel: PetLinkV2Channel) {
        channel.receiveFrame { [weak self, weak channel] result in
            guard let self, let channel else { return }
            guard case .success(let frame) = result else { channel.close(""); return }
            let head: String
            let body: Data
            if let newline = frame.firstIndex(of: 0x0A) {
                head = String(decoding: frame[..<newline], as: UTF8.self)
                body = Data(frame[frame.index(after: newline)...])
            } else {
                head = String(decoding: frame, as: UTF8.self)
                body = Data()
            }
            if head == "CLIP_PUSH" {
                self.pushedClipboard = String(data: body, encoding: .utf8)
                self.reply(channel, Data("OK".utf8))
            } else if head == "CLIP_PULL" {
                self.reply(channel, Data("OK\nWindows 剪贴板".utf8))
            } else if head.hasPrefix("FILE_SEND ") {
                let sizeText = String(head.dropFirst("FILE_SEND ".count))
                guard let size = Int64(sizeText), size > 0 else { self.reply(channel, Data("DENIED".utf8)); return }
                self.sentFileName = String(data: body, encoding: .utf8)
                self.sentFile = Data()
                channel.sendFrame(Data("READY".utf8)) { [weak self, weak channel] ok in
                    guard let self, let channel, ok else { return }
                    self.receiveFileChunk(channel, remaining: size)
                }
            } else if head == "SYNC_CRDT" {
                self.receivedWire = String(data: body, encoding: .utf8)
                var reply = Data("OK\n".utf8)
                reply.append(body)
                self.reply(channel, reply)
            } else {
                self.reply(channel, Data("ERR".utf8))
            }
        }
    }

    private func receiveFileChunk(_ channel: PetLinkV2Channel, remaining: Int64) {
        channel.receiveFrame { [weak self, weak channel] result in
            guard let self, let channel else { return }
            guard case .success(let chunk) = result else { channel.close(""); return }
            guard !chunk.isEmpty, Int64(chunk.count) <= remaining else {
                channel.close("bad chunk")
                return
            }
            self.sentFile.append(chunk)
            let left = remaining - Int64(chunk.count)
            if left > 0 {
                self.receiveFileChunk(channel, remaining: left)
            } else {
                self.reply(channel, Data("OK".utf8))
            }
        }
    }

    private func reply(_ channel: PetLinkV2Channel, _ data: Data) {
        channel.sendFrame(data) { [weak channel] ok in
            channel?.close(ok ? "" : "send failed")
        }
    }
}

@main
struct PetLinkV2Tests {
    static func main() throws {
        try testVectorsAndPairCode()
        let syncURL = referenceSyncStoreURL()
        let syncBackup = try? Data(contentsOf: syncURL)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("liana-petlink-v2-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let input = root.appendingPathComponent("跨端文件.bin")
        var content = Data((0..<180_000).map { UInt8($0 % 251) })
        content.append(Data("Windows ↔ Mac PetLink v2\n".utf8))
        try content.write(to: input)
        let output = root.appendingPathComponent("received")
        let receiverProfile = try PetLink.Profile.create(name: "QA Mac")
        let receiver = PetLinkReceiver(profile: receiverProfile, directory: output, trustNamespace: "PetLink.v2tests")
        var writtenClipboard: String?
        var receivedURL: URL?
        var receiverSyncCalled = false
        var receiverSyncTSV = ""
        var phase = "starting"
        var phaseTimer: DispatchWorkItem?
        var retained: [AnyObject] = []

        func cleanupSyncStore() {
            if let syncBackup { try? syncBackup.write(to: syncURL, options: .atomic) }
            else { try? FileManager.default.removeItem(at: syncURL) }
        }
        func fail(_ message: String) -> Never {
            cleanupSyncStore()
            fatalError("\(phase): \(message)")
        }
        func armTimeout(_ seconds: Double, _ label: String) {
            phaseTimer?.cancel()
            let item = DispatchWorkItem { fail("timeout (phase=\(phase))") }
            phaseTimer = item
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
            _ = label
        }

        receiver.clipboardRead = { "Mac 剪贴板文字🚀" }
        receiver.clipboardWrite = { text in writtenClipboard = text }
        receiver.onReceived = { url, _ in receivedURL = url }
        receiver.onSyncApplied = { tsv, _ in
            receiverSyncCalled = true
            receiverSyncTSV = tsv
        }
        receiver.onV2Port = { port in
            guard phase == "starting" else { return }
            phase = "wrong-key"
            armTimeout(20, "receiver start")
            do {
                let wrongProfile = try PetLink.Profile.create(name: "Wrong key")
                guard let wrongCode = wrongProfile.windowsPairingCode(host: "127.0.0.1", port: port),
                      let wrongParsed = try? PetLink.Profile.parse(wrongCode) else { fail("bad wrong-key code") }
                let badSender = PetLinkSender(deviceID: UUID(), deviceName: "Wrong")
                retained.append(badSender)
                badSender.onReady = { fail("wrong PSK accepted by v2 receiver") }
                badSender.onDisconnected = {
                    guard phase == "wrong-key" else { return }
                    phase = "good-sender"
                    armTimeout(25, "receiver transfer")
                    guard let code = receiverProfile.windowsPairingCode(host: "127.0.0.1", port: port),
                          let profile = try? PetLink.Profile.parse(code) else { fail("bad receiver code") }
                    let good = PetLinkSender(deviceID: UUID(), deviceName: "QA Windows")
                    good.onStatus = { print($0) }
                    good.onReady = { good.clipboard(text: "来自 Windows 测试") }
                    good.onClipboard = { text in
                        if phase == "good-sender" {
                            guard text == nil, writtenClipboard == "来自 Windows 测试" else {
                                fail("clipboard push mismatch: \(String(describing: text)) / \(String(describing: writtenClipboard))")
                            }
                            phase = "clipboard-pull"
                            good.clipboard(text: nil)
                        } else if phase == "clipboard-pull" {
                            guard text == "Mac 剪贴板文字🚀" else { fail("clipboard pull mismatch") }
                            phase = "file"
                            good.send(input)
                        }
                    }
                    good.onSaved = { name in
                        guard phase == "file", name == "跨端文件.bin" else { fail("saved mismatch: \(name)") }
                        guard let receivedURL else { fail("missing receive callback") }
                        guard let bytes = try? Data(contentsOf: receivedURL), bytes == content else { fail("file bytes mismatch") }
                        guard receivedURL.lastPathComponent.hasSuffix("-跨端文件.bin") else {
                            fail("unexpected saved filename")
                        }
                        phase = "sync"
                        good.sendSync(userTsv: "同步词\t5\n", device: "win-test")
                    }
                    good.onSyncReceived = { tsv, _ in
                        guard phase == "sync" else { return }
                        guard receiverSyncCalled, !receiverSyncTSV.isEmpty else { fail("receiver sync callback missing") }
                        print("receiver v2 sync applied, tsv bytes=\(tsv.utf8.count)")
                        phase = "mock-windows"
                        armTimeout(25, "mock windows")
                        startMockWindowsPhase(input: input, content: content, cleanupSyncStore: cleanupSyncStore, fail: fail)
                    }
                    good.onFailure = { if phase != "mock-windows" { fail("sender failure callback") } }
                    good.connect(profile: profile)
                }
                badSender.connect(profile: wrongParsed)
            } catch { fail(error.localizedDescription) }
        }
        SyncStoreHost.localSource = { ("本机词\t3\n", "mac-test") }
        receiver.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) { fail("overall timeout phase=\(phase)") }
        RunLoop.main.run()
    }

    static func startMockWindowsPhase(input: URL, content: Data,
                                      cleanupSyncStore: @escaping () -> Void,
                                      fail: @escaping (String) -> Never) {
        var phase = "mock-connect"
        do {
            let mockProfile = try PetLink.Profile.create(name: "Mock Windows")
            let server = try MockWindowsServer(key: mockProfile.key)
            server.onReady = { port in
                guard let code = mockProfile.windowsPairingCode(host: "127.0.0.1", port: port),
                      let profile = try? PetLink.Profile.parse(code) else { fail("bad mock code") }
                let good = PetLinkSender(deviceID: UUID(), deviceName: "QA iPhone")
                good.onStatus = { print($0) }
                good.onReady = { good.clipboard(text: "发给 Windows") }
                good.onClipboard = { text in
                    if phase == "mock-connect" {
                        guard text == nil, server.pushedClipboard == "发给 Windows" else { fail("mock push mismatch") }
                        phase = "mock-pull"
                        good.clipboard(text: nil)
                    } else if phase == "mock-pull" {
                        guard text == "Windows 剪贴板" else { fail("mock pull mismatch") }
                        phase = "mock-file"
                        good.send(input)
                    }
                }
                good.onSaved = { name in
                    guard phase == "mock-file", name == "跨端文件.bin" else { fail("mock saved mismatch") }
                    guard server.sentFileName == "跨端文件.bin", server.sentFile == content else { fail("mock file mismatch") }
                    phase = "mock-sync"
                    good.sendSync(userTsv: "跨端词\t4\n", device: "ios-test")
                }
                good.onSyncReceived = { _, _ in
                    guard phase == "mock-sync" else { return }
                    guard let wire = server.receivedWire, !wire.isEmpty else { fail("mock sync missing wire") }
                    _ = server
                    cleanupSyncStore()
                    print("PetLink v2 passed: pair-code round-trip, Windows vectors, wrong-PSK rejection, receiver file+clipboard+sync, mock-Windows sender file+clipboard+sync")
                    exit(0)
                }
                good.onFailure = { fail("mock sender failure") }
                good.connect(profile: profile)
            }
            server.start()
        } catch { fail(error.localizedDescription) }
    }

    static func testVectorsAndPairCode() throws {
        var psk = Data()
        for i in 0..<32 { psk.append(UInt8(i)) }
        let nc = Data((32..<64).map { UInt8($0) })
        let ns = Data((64..<96).map { UInt8($0) })
        precondition(PetLinkV2.transcript("server-proof", nc, ns) == Data("liana-petlink-v2|server-proof|".utf8) + nc + ns)
        precondition(PetLinkV2.frameNonce(0x0102030405060708) == Data([0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8]))
        let expectedProofs: [(String, String)] = [
            ("server-proof", "708dc62c343d93ff8271c951f51f5b5001124eb1ae02fcf0a04ebb4cf5f6f31b"),
            ("client-proof", "57aff17aaa2338a709ae431017004a3c76627cc0ba49c2fb934d457f857fe59d"),
            ("key-c2s", "d8288d76d2ead3abedb52329282cbfc8" + "bf15e4ca84d3b454262a97b039aa3927"),
            ("key-s2c", "747811c17b54b4732e72e5c51ed21902" + "3afe30156311e633730a1ca5dac3295f"),
        ]
        for (label, expected) in expectedProofs {
            let mac = PetLinkV2.hmac(PetLinkV2.transcript(label, nc, ns), key: psk)
            precondition(PetLink.hex(mac) == expected, "HMAC vector mismatch for \(label)")
        }
        let c2s = Data(hexString: expectedProofs[2].1)!
        let nonce = try AES.GCM.Nonce(data: PetLinkV2.frameNonce(1))
        let sealed = try AES.GCM.seal(Data("CLIP_PULL".utf8), using: SymmetricKey(data: c2s), nonce: nonce)
        var wire = sealed.ciphertext
        wire.append(sealed.tag)
        precondition(PetLink.hex(wire) == "0318cca6e8f4a4aaac1bcdedc56c3f6c110f55d403e84d137a")
        let empty = try AES.GCM.seal(Data(), using: SymmetricKey(data: c2s), nonce: nonce)
        var emptyWire = empty.ciphertext
        emptyWire.append(empty.tag)
        precondition(PetLink.hex(emptyWire) == "9c88ff951e56abfaf48b3825c2192274")

        let pskHex = String(repeating: "0123456789abcdef", count: 4)
        let raw = "liana-pair://v1?host=192.168.1.42&port=47832&psk=\(pskHex)&name=My%20Win11%20PC"
        let parsed = try PetLink.Profile.parse(raw)
        precondition(parsed.isV2Direct)
        precondition(parsed.host == "192.168.1.42" && parsed.port == 47832)
        precondition(parsed.name == "My Win11 PC")
        precondition(PetLink.hex(parsed.key) == pskHex)
        let parsedAgain = try PetLink.Profile.parse(raw)
        precondition(parsedAgain.id == parsed.id)
        guard let rebuilt = parsed.windowsPairingCode(host: "192.168.1.42", port: 47832) else { preconditionFailure("windows code missing") }
        let roundTrip = try PetLink.Profile.parse(rebuilt)
        precondition(roundTrip.key == parsed.key && roundTrip.name == parsed.name && roundTrip.host == parsed.host && roundTrip.port == parsed.port)
        let chinese = try PetLink.Profile.create(name: "我的 Mac")
        let chineseCode = chinese.windowsPairingCode(host: "10.0.0.8", port: 47832)!
        let chineseParsed = try PetLink.Profile.parse(chineseCode)
        precondition(chineseParsed.name == "我的 Mac" && chineseParsed.key == chinese.key)
        let legacy = chinese.pairingCode
        let legacyParsed = try PetLink.Profile.parse(legacy)
        precondition(legacyParsed.id == chinese.id && !legacyParsed.isV2Direct)
        for bad in [
            "liana-pair://v1?host=1.2.3.4&port=47832&psk=deadbeef",
            "liana-pair://v1?port=47832&psk=\(pskHex)",
            "liana-pair://v1?host=1.2.3.4&port=0&psk=\(pskHex)",
            "liana-pet://pair/invalid",
        ] {
            do { _ = try PetLink.Profile.parse(bad); preconditionFailure("Invalid pair code accepted: \(bad)") } catch {}
        }
    }
}

private extension Data {
    init?(hexString: String) {
        guard hexString.count % 2 == 0 else { return nil }
        var out = Data()
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        self = out
    }
}

