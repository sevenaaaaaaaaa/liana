import Foundation
import Network
import CryptoKit

final class PetLinkReceiver {
    let profile: PetLink.Profile
    let directory: URL
    var authorize: ((UUID, String, @escaping (Bool) -> Void) -> Void)?
    var onStatus: ((String) -> Void)?
    var clipboardRead: (() throws -> String)?
    var clipboardWrite: ((String) throws -> Void)?
    var onReceived: ((URL, String) -> Void)?
    /// 同步载荷（kind 3）应用完成：回传合并后的用户词频 TSV 与配置快照。
    var onSyncApplied: ((String, [String: String]) -> Void)?
    private(set) var port: NWEndpoint.Port?
    var onV2Port: ((UInt16) -> Void)?
    private(set) var v2Port: UInt16?
    private var listener: NWListener?
    private var v2Listener: NWListener?
    private var peers: [UUID: Peer] = [:]
    private var v2Peers: [UUID: V2Peer] = [:]
    private let trustedKey: String
    private var trusted: Set<String>

    private final class Peer {
        let channel: PetLinkChannel
        var name = "iPhone"
        var approved = false
        var awaitingApproval = false
        var file: FileHandle?
        var temporary: URL?
        var destination: URL?
        var fileID = ""
        var remaining: Int64 = 0
        var expectedHash = ""
        var hash = SHA256()
        init(_ channel: PetLinkChannel) { self.channel = channel }
        func clean() { try? file?.close(); file = nil; if let temporary { try? FileManager.default.removeItem(at: temporary) }; temporary = nil }
        deinit { clean() }
    }

    private final class V2Peer {
        let channel: PetLinkV2Channel
        var file: FileHandle?
        var temporary: URL?
        var destination: URL?
        var remaining: Int64 = 0
        init(_ channel: PetLinkV2Channel) { self.channel = channel }
        func clean() {
            try? file?.close(); file = nil
            if let temporary { try? FileManager.default.removeItem(at: temporary) }
            temporary = nil; destination = nil
        }
        deinit { clean() }
    }

    init(profile: PetLink.Profile, directory: URL, trustNamespace: String = "PetLink.trusted") {
        self.profile = profile; self.directory = directory
        trustedKey = trustNamespace + "." + profile.id.uuidString
        trusted = Set(UserDefaults.standard.stringArray(forKey: trustedKey) ?? [])
    }
    func start() {
        PetLink.queue.async { [weak self] in
            guard let self, self.listener == nil else { return }
            do {
                try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
                let listener = try NWListener(using: PetLink.parameters(key: self.profile.key), on: .any)
                self.listener = listener
                listener.service = NWListener.Service(name: self.profile.service, type: PetLink.serviceType)
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    guard let self else { return }
                    switch state {
                    case .ready: self.port = listener?.port; self.status("等待 iPhone / Windows，保持两端在同一局域网。")
                    case .failed(let error): self.status("接收服务失败：\(error.localizedDescription)"); self.stop()
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                listener.start(queue: PetLink.queue)
                startV2Listener(on: NWEndpoint.Port(rawValue: PetLinkV2.defaultPort)!, allowFallback: true)
            } catch { self.status(error.localizedDescription) }
        }
    }
    private func startV2Listener(on requestedPort: NWEndpoint.Port, allowFallback: Bool) {
        do {
            let listener = try NWListener(using: PetLinkV2.parameters(), on: requestedPort)
            self.v2Listener = listener
            listener.newConnectionHandler = { [weak self] connection in self?.acceptV2(connection) }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.v2Listener === listener else { return }
                switch state {
                case .ready:
                    let port = listener.port?.rawValue
                    self.v2Port = port
                    if let port {
                        DispatchQueue.main.async { [weak self] in self?.onV2Port?(port) }
                    }
                case .failed(let error):
                    if requestedPort.rawValue == PetLinkV2.defaultPort && allowFallback {
                        listener.cancel()
                        if self.v2Listener === listener { self.v2Listener = nil }
                        self.startV2Listener(on: .any, allowFallback: false)
                    } else {
                        self.status("Windows 兼容接收服务失败：\(error.localizedDescription)")
                    }
                default: break
                }
            }
            listener.start(queue: PetLink.queue)
        } catch {
            if requestedPort.rawValue == PetLinkV2.defaultPort && allowFallback {
                startV2Listener(on: .any, allowFallback: false)
            } else {
                status("Windows 兼容接收服务失败：\(error.localizedDescription)")
            }
        }
    }
    func stop() {
        PetLink.queue.async { [self] in
            self.listener?.cancel(); self.listener = nil; self.port = nil
            self.v2Listener?.cancel(); self.v2Listener = nil; self.v2Port = nil
            for peer in Array(self.peers.values) { peer.channel.close("已停止接收。"); peer.clean() }
            self.peers.removeAll()
            for peer in Array(self.v2Peers.values) { peer.channel.close("已停止接收。"); peer.clean() }
            self.v2Peers.removeAll()
            self.status("已停止接收。")
        }
    }
    private func status(_ text: String) { DispatchQueue.main.async { [weak self] in self?.onStatus?(text) } }
    private func accept(_ connection: NWConnection) {
        // 一个局域网里可能同时有手机、平板、另一台 Mac、Linux/Windows 客户端：
        // 上限从 4 提到 8，够一家人用，也不至于把监听端撑爆。
        guard peers.count + v2Peers.count < 8 else { connection.cancel(); return }
        let token = UUID()
        let peer = Peer(PetLinkChannel(connection))
        peers[token] = peer
        peer.channel.onClose = { [weak self, weak peer] _ in peer?.clean(); self?.peers.removeValue(forKey: token) }
        peer.channel.onFrame = { [weak self, weak peer] kind, data in
            guard let self, let peer else { return }
            do { try self.receive(kind, data, peer: peer) }
            catch { peer.channel.json(["kind": "error", "message": error.localizedDescription]) { peer.channel.close(error.localizedDescription) }; peer.clean() }
        }
        peer.channel.start()
    }
    private func receive(_ kind: UInt8, _ data: Data, peer: Peer) throws {
        if kind == 3 {
            // 同步载荷：应用对端增量 → 叠加本端最新状态 → 持久化 → 回传合并结果（一次交换双向收敛）
            guard peer.approved, data.count <= 65_536,
                  let wire = String(data: data, encoding: .utf8) else {
                throw PetLink.Failure.message("同步载荷无效或超过 64KB。")
            }
            let local = SyncStoreHost.localSource?()
            let merged = SyncStoreHost.mergeIncoming(wire: wire, local: local)
            guard merged.applied >= 0 else {
                throw PetLink.Failure.message("同步载荷解析失败：两端松萝版本可能不一致。")
            }
            let replyBytes = Data(merged.replyWire.utf8)
            guard replyBytes.count <= 65_536 else {
                throw PetLink.Failure.message("回传同步载荷超过 64KB。")
            }
            peer.channel.send(3, replyBytes)
            status("已应用 \(merged.applied) 条同步增量，并回传本端状态。")
            DispatchQueue.main.async { [weak self] in
                self?.onSyncApplied?(merged.wordfreqTsv, merged.settings)
            }
            return
        }
        if kind == 2 {
            guard peer.approved, let file = peer.file, Int64(data.count) <= peer.remaining else { throw PetLink.Failure.message("文件数据超出约定长度。") }
            try file.write(contentsOf: data)
            peer.remaining -= Int64(data.count); peer.hash.update(data: data)
            return
        }
        guard kind == 1, data.count <= 8192, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], let message = object["kind"] as? String else { throw PetLink.Failure.message("无法识别传输消息。") }
        if message == "hello" {
            guard !peer.approved, !peer.awaitingApproval, object["version"] as? Int == 1,
                  let id = (object["device"] as? String).flatMap(UUID.init(uuidString:)),
                  let name = object["name"] as? String, !name.isEmpty, name.count <= 80 else { throw PetLink.Failure.message("设备握手无效。") }
            peer.name = name; peer.awaitingApproval = true
            let finish: (Bool) -> Void = { [weak self, weak peer] allowed in
                PetLink.queue.async {
                    guard let self, let peer else { return }
                    if allowed {
                        self.trusted.insert(id.uuidString)
                        UserDefaults.standard.set(Array(self.trusted), forKey: self.trustedKey)
                        peer.approved = true; peer.awaitingApproval = false
                        peer.channel.json(["kind": "ready", "clipboard": 1, "sync": 1])
                        let names = self.peers.values.compactMap(\.name).filter { !$0.isEmpty }
                        let summary = names.isEmpty ? "" : "（当前 \(names.count) 台：" + names.joined(separator: "、") + "）"
                        self.status("已连接 \(name)，文件会进入松萝收件箱。\(summary)")
                    } else {
                        peer.channel.json(["kind": "error", "message": "Mac 未允许此设备配对。请在 Mac 确认后重试。"] ) { peer.channel.close("Mac 未允许此设备。") }
                        self.status("已拒绝设备连接。")
                    }
                }
            }
            if trusted.contains(id.uuidString) { finish(true) }
            else { DispatchQueue.main.async { [weak self] in if let authorize = self?.authorize { authorize(id, name, finish) } else { finish(false) } } }
            return
        }
        guard peer.approved else { throw PetLink.Failure.message("请先在 Mac 确认设备配对。") }
        if message == "clipboardPush" || message == "clipboardPull" {
            guard peer.file == nil, let id = object["id"] as? String, UUID(uuidString: id) != nil else { throw PetLink.Failure.message("剪贴板请求无效。") }
            let incoming = object["text"] as? String
            if message == "clipboardPush", incoming == nil || incoming!.utf8.count > 4000 { throw PetLink.Failure.message("剪贴板内容超过 4KB。") }
            DispatchQueue.main.async { [weak self, weak peer] in
                guard let self, let peer else { return }
                do {
                    var reply: [String: Any] = ["kind": "clipboardSaved", "id": id]
                    if message == "clipboardPush" {
                        guard let write = self.clipboardWrite else { throw PetLink.Failure.message("Mac 未启用剪贴板同步。") }
                        try write(incoming!)
                    } else {
                        guard let read = self.clipboardRead else { throw PetLink.Failure.message("Mac 未启用剪贴板同步。") }
                        let text = try read()
                        guard text.utf8.count <= 4000 else { throw PetLink.Failure.message("Mac 剪贴板超过 4KB，请改用文件传输。") }
                        reply["kind"] = "clipboardValue"; reply["text"] = text
                    }
                    guard let encoded = try? JSONSerialization.data(withJSONObject: reply), encoded.count <= 8192 else { throw PetLink.Failure.message("剪贴板文字过长。") }
                    let result = reply
                    PetLink.queue.async { peer.channel.json(result) }
                } catch {
                    let message = error.localizedDescription
                    PetLink.queue.async { peer.channel.json(["kind": "clipboardError", "id": id, "message": message]) }
                }
            }
            return
        }
        if message == "offer" {
            guard peer.file == nil, let id = (object["id"] as? String).flatMap(UUID.init(uuidString:)),
                  let name = object["name"] as? String, let size = object["size"] as? Int64,
                  size >= 0, size <= PetLink.maxFileSize,
                  let hash = object["sha256"] as? String, hash.count == 64, hash.allSatisfy({ $0.isHexDigit }) else { throw PetLink.Failure.message("文件信息无效或超过 200MB。") }
            let safe = try PetLink.safeName(name)
            let temp = directory.appendingPathComponent(".partial-" + UUID().uuidString)
            guard FileManager.default.createFile(atPath: temp.path, contents: nil) else { throw PetLink.Failure.message("无法创建接收文件，请检查磁盘空间与文件夹权限。") }
            peer.temporary = temp
            peer.file = try FileHandle(forWritingTo: temp)
            peer.destination = directory.appendingPathComponent(String(id.uuidString.prefix(8)) + "-" + safe)
            peer.fileID = id.uuidString; peer.remaining = size; peer.expectedHash = hash.lowercased(); peer.hash = SHA256()
            peer.channel.json(["kind": "accept", "id": peer.fileID])
            status("正在接收 \(safe)…")
        } else if message == "end" {
            guard object["id"] as? String == peer.fileID, let file = peer.file, let temporary = peer.temporary, let destination = peer.destination, peer.remaining == 0 else { throw PetLink.Failure.message("文件未完整收到。") }
            guard PetLink.hex(peer.hash.finalize()) == peer.expectedHash else { throw PetLink.Failure.message("文件校验失败，请重新发送。") }
            try file.synchronize(); try file.close(); peer.file = nil
            try FileManager.default.moveItem(at: temporary, to: destination)
            peer.temporary = nil; peer.destination = nil
            peer.channel.json(["kind": "saved", "id": peer.fileID, "name": destination.lastPathComponent])
            status("已收到 \(destination.lastPathComponent)")
            DispatchQueue.main.async { [weak self] in self?.onReceived?(destination, peer.name) }
        } else { throw PetLink.Failure.message("传输状态无效。") }
    }

    // MARK: - PetLink v2（Windows / liana-link 兼容服务端）

    private func acceptV2(_ connection: NWConnection) {
        guard peers.count + v2Peers.count < 8 else { connection.cancel(); return }
        let token = UUID()
        let channel = PetLinkV2Channel(connection, role: .server, key: profile.key)
        let peer = V2Peer(channel)
        v2Peers[token] = peer
        channel.onAuthenticated = { [weak self, weak peer] in
            guard let self, let peer else { return }
            self.receiveV2Request(peer)
        }
        channel.onClose = { [weak self, weak peer] _ in
            peer?.clean()
            self?.v2Peers.removeValue(forKey: token)
        }
        channel.start()
    }

    private func receiveV2Request(_ peer: V2Peer) {
        peer.channel.receiveFrame { [weak self, weak peer] result in
            guard let self, let peer else { return }
            switch result {
            case .failure(let message):
                peer.channel.close(message.message)
            case .success(let frame):
                let (headData, body) = Self.splitHeadBody(frame)
                guard let head = String(data: headData, encoding: .utf8) else {
                    self.replyV2(peer, "ERR")
                    return
                }
                self.handleV2Request(head: head, body: body, peer: peer)
            }
        }
    }

    private static func splitHeadBody(_ frame: Data) -> (Data, Data) {
        if let newline = frame.firstIndex(of: 0x0A) {
            return (Data(frame[..<newline]), Data(frame[frame.index(after: newline)...]))
        }
        return (frame, Data())
    }

    private static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        let bytes = Array(text.utf8)
        guard bytes.count > maxBytes else { return text }
        var cut = maxBytes
        while cut > 0 && (bytes[cut] & 0xC0) == 0x80 { cut -= 1 }
        return String(decoding: bytes[..<cut], as: UTF8.self)
    }

    private func replyV2(_ peer: V2Peer, _ text: String) {
        replyV2Data(peer, Data(text.utf8))
    }

    private func replyV2Data(_ peer: V2Peer, _ data: Data) {
        peer.channel.sendFrame(data) { [weak peer] ok in
            peer?.channel.close(ok ? "" : "发送失败。")
        }
    }

    private func handleV2Request(head: String, body: Data, peer: V2Peer) {
        if head == "CLIP_PUSH" {
            guard !body.isEmpty, body.count <= PetLinkV2.maxClipboardBytes,
                  let text = String(data: body, encoding: .utf8), let write = clipboardWrite else {
                replyV2(peer, "DENIED")
                return
            }
            let byteCount = body.count
            DispatchQueue.main.async { [weak self, weak peer] in
                guard let self, let peer else { return }
                do {
                    try write(text)
                    self.status("已接收对端文字并写入本机剪贴板（\(byteCount) 字节）")
                    PetLink.queue.async { self.replyV2(peer, "OK") }
                } catch {
                    PetLink.queue.async { self.replyV2(peer, "DENIED") }
                }
            }
            return
        }
        if head == "CLIP_PULL" {
            guard let read = clipboardRead else {
                replyV2(peer, "DENIED")
                return
            }
            DispatchQueue.main.async { [weak self, weak peer] in
                guard let self, let peer else { return }
                do {
                    let text = Self.truncateUTF8(try read(), maxBytes: PetLinkV2.maxClipboardBytes)
                    var payload = Data("OK\n".utf8)
                    payload.append(Data(text.utf8))
                    PetLink.queue.async { self.replyV2Data(peer, payload) }
                } catch {
                    PetLink.queue.async { self.replyV2(peer, "DENIED") }
                }
            }
            return
        }
        if head.hasPrefix("FILE_SEND ") {
            guard peer.file == nil else {
                replyV2(peer, "DENIED")
                return
            }
            let sizeText = String(head.dropFirst("FILE_SEND ".count))
            guard !sizeText.isEmpty, sizeText.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  let size = Int64(sizeText), size > 0, size <= PetLink.maxFileSize,
                  !body.isEmpty, let rawName = String(data: body, encoding: .utf8) else {
                replyV2(peer, "DENIED")
                return
            }
            do {
                let safe = try PetLink.safeName(rawName)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var destination: URL
                repeat {
                    destination = directory.appendingPathComponent(String(UUID().uuidString.prefix(8)) + "-" + safe)
                } while FileManager.default.fileExists(atPath: destination.path)
                let temporary = directory.appendingPathComponent(".partial-" + UUID().uuidString)
                guard FileManager.default.createFile(atPath: temporary.path, contents: nil),
                      let handle = try? FileHandle(forWritingTo: temporary) else {
                    throw PetLink.Failure.message("无法创建接收文件，请检查磁盘空间与文件夹权限。")
                }
                peer.file = handle
                peer.temporary = temporary
                peer.destination = destination
                peer.remaining = size
                status("正在接收 \(safe)…")
                peer.channel.sendFrame(Data("READY".utf8)) { [weak self, weak peer] ok in
                    guard let self, let peer else { return }
                    if ok {
                        self.receiveV2FileChunk(peer)
                    } else {
                        peer.clean()
                        peer.channel.close("发送失败。")
                    }
                }
            } catch {
                peer.clean()
                status(error.localizedDescription)
                replyV2(peer, "ERR")
            }
            return
        }
        if head == "SYNC_CRDT" {
            guard let wire = String(data: body, encoding: .utf8) else {
                replyV2(peer, "ERR")
                return
            }
            let local = SyncStoreHost.localSource?()
            let merged = SyncStoreHost.mergeIncoming(wire: wire, local: local)
            guard merged.applied >= 0 else {
                replyV2(peer, "ERR")
                return
            }
            var reply = Data("OK\n".utf8)
            reply.append(Data(merged.replyWire.utf8))
            guard reply.count <= 2 * 1024 * 1024 + 8 else {
                replyV2(peer, "ERR")
                return
            }
            replyV2Data(peer, reply)
            status("已应用 \(merged.applied) 条同步增量，并回传本端状态。")
            DispatchQueue.main.async { [weak self] in
                self?.onSyncApplied?(merged.wordfreqTsv, merged.settings)
            }
            return
        }
        replyV2(peer, "ERR")
    }

    private func receiveV2FileChunk(_ peer: V2Peer) {
        peer.channel.receiveFrame { [weak self, weak peer] result in
            guard let self, let peer else { return }
            guard let file = peer.file, let temporary = peer.temporary, let destination = peer.destination,
                  peer.remaining > 0 else {
                peer.clean()
                peer.channel.close("文件状态无效。")
                return
            }
            switch result {
            case .failure(let message):
                peer.clean()
                peer.channel.close(message.message)
            case .success(let chunk):
                guard !chunk.isEmpty, Int64(chunk.count) <= peer.remaining,
                      chunk.count <= PetLinkV2.fileChunkBytes else {
                    peer.clean()
                    peer.channel.close("文件数据超出约定长度。")
                    return
                }
                do {
                    try file.write(contentsOf: chunk)
                } catch {
                    peer.clean()
                    peer.channel.close("写入接收文件失败：\(error.localizedDescription)")
                    return
                }
                peer.remaining -= Int64(chunk.count)
                if peer.remaining > 0 {
                    self.receiveV2FileChunk(peer)
                } else {
                    do {
                        try file.synchronize()
                        try file.close()
                        peer.file = nil
                        try FileManager.default.moveItem(at: temporary, to: destination)
                        peer.temporary = nil
                        peer.destination = nil
                        let finalName = destination.lastPathComponent
                        self.status("已收到 \(finalName)")
                        DispatchQueue.main.async { [weak self] in
                            self?.onReceived?(destination, "局域网设备")
                        }
                        self.replyV2(peer, "OK")
                    } catch {
                        peer.clean()
                        self.status(error.localizedDescription)
                        self.replyV2(peer, "ERR")
                    }
                }
            }
        }
    }
}
