import Foundation
import Network

final class PetLinkSender {
    var onStatus: ((String) -> Void)?
    var onClipboard: ((String?) -> Void)?
    private var clipboardID: String?
    private var clipboardSupported = false
    private var syncSupported = false
    private var syncInFlight = false
    private var syncToken = UUID()
    var onReady: (() -> Void)?
    var onSaved: ((String) -> Void)?
    var onProgress: ((Double) -> Void)?
    var onDisconnected: (() -> Void)?
    var onFailure: (() -> Void)?
    /// 对端回传的同步载荷已应用：回传合并后的用户词频 TSV 与配置快照。
    var onSyncReceived: ((String, [String: String]) -> Void)?
    private(set) var ready = false
    private var browser: NWBrowser?
    private var channel: PetLinkChannel?
    private var v2Profile: PetLink.Profile?
    private var v2Endpoint: NWEndpoint?
    private var v2Probe: PetLinkV2Channel?
    private var v2Operation: PetLinkV2Channel?
    private var v2FileName = ""
    private var discoveryTimeout: DispatchWorkItem?
    private var file: FileHandle?
    private var currentID: String?
    private var size: Int64 = 0
    private var sent: Int64 = 0
    private var scopedURL: URL?
    private var hasScope = false
    private let deviceID: UUID
    private let deviceName: String

    init(deviceID: UUID, deviceName: String) { self.deviceID = deviceID; self.deviceName = String(deviceName.prefix(80)) }
    private func status(_ message: String) { DispatchQueue.main.async { [weak self] in self?.onStatus?(message) } }
    func connect(profile: PetLink.Profile, endpoint: NWEndpoint? = nil) {
        PetLink.queue.async { [weak self] in
            guard let self else { return }
            self.disconnectNow()
            self.status("正在寻找 \(profile.name)…")
            if profile.isV2Direct {
                self.openV2Probe(profile: profile, endpoint: endpoint)
                return
            }
            if let endpoint { self.open(endpoint, profile: profile); return }
            let browser = NWBrowser(for: .bonjour(type: PetLink.serviceType, domain: "local."), using: .tcp)
            self.browser = browser
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                guard let self, self.channel == nil else { return }
                if let result = results.first(where: { if case .service(let name, _, _, _) = $0.endpoint { return name == profile.service }; return false }) {
                    self.discoveryTimeout?.cancel(); self.browser?.cancel(); self.browser = nil
                    self.open(result.endpoint, profile: profile)
                }
            }
            browser.stateUpdateHandler = { [weak self] state in if case .failed(let error) = state { self?.status("无法发现对端：\(error.localizedDescription)。请检查本地网络权限。"); self?.disconnectNow() } }
            browser.start(queue: PetLink.queue)
            let timeout = DispatchWorkItem { [weak self] in self?.status("未找到对端，请开启桌宠接收并保持同一局域网，再点连接。"); self?.disconnectNow() }
            self.discoveryTimeout = timeout
            PetLink.queue.asyncAfter(deadline: .now() + 15, execute: timeout)
        }
    }
    private func v2Target(profile: PetLink.Profile, endpoint: NWEndpoint?) -> NWEndpoint? {
        if let endpoint { return endpoint }
        guard let host = profile.host, let portValue = profile.port, let port = NWEndpoint.Port(rawValue: portValue) else { return nil }
        return .hostPort(host: NWEndpoint.Host(host), port: port)
    }
    private func openV2Probe(profile: PetLink.Profile, endpoint: NWEndpoint?) {
        guard let target = v2Target(profile: profile, endpoint: endpoint) else {
            status("配对码缺少对端地址，请重新粘贴。")
            DispatchQueue.main.async { [weak self] in self?.onDisconnected?() }
            return
        }
        let channel = PetLinkV2Channel(NWConnection(to: target, using: PetLinkV2.parameters()), role: .client, key: profile.key)
        v2Probe = channel
        v2Profile = profile
        v2Endpoint = endpoint
        channel.onAuthenticated = { [weak self, weak channel] in
            guard let self, let channel, self.v2Probe === channel else { return }
            self.v2Probe = nil
            channel.finish()
            self.ready = true
            self.clipboardSupported = true
            self.syncSupported = true
            self.status("已连接 \(profile.name)。")
            DispatchQueue.main.async { [weak self] in self?.onReady?() }
        }
        channel.onClose = { [weak self, weak channel] reason in
            guard let self, let channel, self.v2Probe === channel else { return }
            self.v2Probe = nil
            self.v2Profile = nil
            self.v2Endpoint = nil
            self.ready = false
            self.status(reason.isEmpty ? "连接已断开。" : reason)
            DispatchQueue.main.async { [weak self] in self?.onDisconnected?() }
        }
        channel.start()
    }
    private func open(_ endpoint: NWEndpoint, profile: PetLink.Profile) {
        let channel = PetLinkChannel(NWConnection(to: endpoint, using: PetLink.parameters(key: profile.key)))
        self.channel = channel
        channel.onReady = { [weak self, weak channel] in
            guard let self else { return }
            self.status("加密连接已建立，首次连接请在 Mac 允许配对。")
            channel?.json(["kind": "hello", "version": 1, "device": self.deviceID.uuidString, "name": self.deviceName])
        }
        channel.onClose = { [weak self, weak channel] reason in
            guard let self, self.channel === channel else { return }
            self.ready = false
            self.clearFile()
            self.channel = nil
            self.status(reason)
            DispatchQueue.main.async { [weak self] in self?.onDisconnected?() }
        }
        channel.onFrame = { [weak self] kind, data in self?.receive(kind, data) }
        channel.start()
    }
    func disconnect(silent: Bool = false) { PetLink.queue.async { [self] in disconnectNow(); if !silent { status("已断开连接。") } } }
    private func disconnectNow() {
        let wasActive = channel != nil || v2Probe != nil || v2Operation != nil || browser != nil || ready
        discoveryTimeout?.cancel(); browser?.cancel(); browser = nil
        let old = channel; channel = nil; old?.close("已断开连接。")
        let oldProbe = v2Probe; v2Probe = nil; oldProbe?.finish()
        let oldOperation = v2Operation; v2Operation = nil; oldOperation?.finish()
        v2Profile = nil; v2Endpoint = nil
        ready = false; clipboardID = nil; clipboardSupported = false; syncSupported = false; syncInFlight = false; clearFile()
        if wasActive { DispatchQueue.main.async { [weak self] in self?.onDisconnected?() } }
    }
    private func clearFile() {
        try? file?.close(); file = nil; currentID = nil; v2FileName = ""
        if hasScope { scopedURL?.stopAccessingSecurityScopedResource() }
        scopedURL = nil; hasScope = false
    }
    func send(_ url: URL) {
        PetLink.queue.async { [weak self] in
            guard let self, self.ready, self.currentID == nil, self.clipboardID == nil else {
                self?.status("请先连接对端，或等待当前文件完成。")
                DispatchQueue.main.async { [weak self] in self?.onFailure?() }
                return
            }
            if let profile = self.v2Profile {
                self.sendV2(url: url, profile: profile)
                return
            }
            guard let channel = self.channel else {
                self.status("请先连接对端，或等待当前文件完成。")
                DispatchQueue.main.async { [weak self] in self?.onFailure?() }
                return
            }
            do {
                self.hasScope = url.startAccessingSecurityScopedResource(); self.scopedURL = url
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values.isRegularFile == true, let count = values.fileSize, count <= PetLink.maxFileSize else { throw PetLink.Failure.message("仅支持不超过 200MB 的普通文件。") }
                let name = try PetLink.safeName(url.lastPathComponent)
                let digest = try PetLink.sha256(url)
                self.file = try FileHandle(forReadingFrom: url)
                let id = UUID().uuidString
                self.currentID = id; self.size = Int64(count); self.sent = 0
                self.status("准备发送 \(name)…")
                channel.json(["kind": "offer", "id": id, "name": name, "size": count, "sha256": digest])
            } catch { self.clearFile(); self.status(error.localizedDescription); DispatchQueue.main.async { [weak self] in self?.onFailure?() } }
        }
    }
    private func sendV2(url: URL, profile: PetLink.Profile) {
        do {
            hasScope = url.startAccessingSecurityScopedResource(); scopedURL = url
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let count = values.fileSize, count > 0, Int64(count) <= PetLink.maxFileSize else {
                throw PetLink.Failure.message("仅支持不超过 200MB 的非空普通文件。")
            }
            let name = try PetLink.safeName(url.lastPathComponent)
            file = try FileHandle(forReadingFrom: url)
            let id = UUID().uuidString
            currentID = id; size = Int64(count); sent = 0; v2FileName = name
            status("准备发送 \(name)…")
            openV2Operation(profile: profile) { [weak self] channel in
                guard let self else { return }
                channel.sendFrame(Data("FILE_SEND \(count)\n\(name)".utf8)) { [weak self, weak channel] ok in
                    guard let self, let channel, ok else {
                        self?.failV2("发送文件失败：无法连接对端。")
                        return
                    }
                    self.receiveV2Response(channel) { [weak self, weak channel] response in
                        guard let self, let channel else { return }
                        guard response == "READY" else {
                            self.failV2(response == "DENIED" ? "对端拒绝接收文件。" : "对端无法接收文件。")
                            return
                        }
                        self.status("正在发送 \(name)…")
                        self.nextV2Chunk(channel: channel)
                    }
                }
            }
        } catch { clearFile(); status(error.localizedDescription); DispatchQueue.main.async { [weak self] in self?.onFailure?() } }
    }
    /// A user-triggered foreground exchange; no background clipboard observation.
    func clipboard(text: String? = nil) {
        PetLink.queue.async { [weak self] in
            guard let self else { return }
            guard self.ready, self.currentID == nil, self.clipboardID == nil else {
                self.status("请先连接对端，并等待当前传输完成。")
                DispatchQueue.main.async { [weak self] in self?.onFailure?() }; return
            }
            if let profile = self.v2Profile {
                self.clipboardV2(text: text, profile: profile)
                return
            }
            guard self.clipboardSupported, let channel = self.channel else {
                self.status("请连接支持剪贴板同步的新版松萝，并等待当前传输完成。")
                DispatchQueue.main.async { [weak self] in self?.onFailure?() }; return
            }
            let id = UUID().uuidString
            var object: [String: Any] = ["kind": text == nil ? "clipboardPull" : "clipboardPush", "id": id]
            if let text { object["text"] = text }
            guard (text?.utf8.count ?? 0) <= 4000, let encoded = try? JSONSerialization.data(withJSONObject: object), encoded.count <= 8192 else {
                self.status("剪贴板文字过长，单次最多 4KB，请改用文件传输。")
                DispatchQueue.main.async { [weak self] in self?.onFailure?() }; return
            }
            self.clipboardID = id; channel.json(object)
            PetLink.queue.asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self, self.clipboardID == id else { return }
                self.clipboardID = nil; self.status("剪贴板同步超时，请检查对端权限与网络后重试。")
                DispatchQueue.main.async { [weak self] in self?.onFailure?() }
            }
        }
    }
    private func clipboardV2(text: String?, profile: PetLink.Profile) {
        guard (text?.utf8.count ?? 0) <= PetLinkV2.maxClipboardBytes else {
            status("剪贴板文字过长，单次最多 4KB，请改用文件传输。")
            DispatchQueue.main.async { [weak self] in self?.onFailure?() }
            return
        }
        let id = UUID().uuidString
        clipboardID = id
        let command = text == nil ? "CLIP_PULL" : "CLIP_PUSH\n" + (text ?? "")
        openV2Operation(profile: profile) { [weak self] channel in
            guard let self else { return }
            channel.sendFrame(Data(command.utf8)) { [weak self, weak channel] ok in
                guard let self, let channel, ok else {
                    self?.failV2("剪贴板同步失败：无法连接对端。")
                    return
                }
                self.receiveV2Response(channel) { [weak self, weak channel] response in
                    guard let self, let channel else { return }
                    if text != nil {
                        guard response == "OK" else {
                            self.failV2(response == "DENIED" ? "对端未允许剪贴板同步（需在对端勾选允许）。" : "对端拒绝写入剪贴板。")
                            return
                        }
                        self.clipboardID = nil
                        self.status("文字已发送到对端剪贴板。")
                        DispatchQueue.main.async { [weak self] in self?.onClipboard?(nil) }
                        self.finishV2Operation(channel)
                    } else {
                        guard response.hasPrefix("OK\n") else {
                            self.failV2(response == "DENIED" ? "对端未允许剪贴板同步（需在对端勾选允许）。" : "对端无法读取剪贴板。")
                            return
                        }
                        let payload = String(response.dropFirst(3))
                        guard payload.utf8.count <= PetLinkV2.maxClipboardBytes else {
                            self.failV2("对端剪贴板超过 4KB，请改用文件传输。")
                            return
                        }
                        self.clipboardID = nil
                        self.status("已接收对端剪贴板文字。")
                        DispatchQueue.main.async { [weak self] in self?.onClipboard?(payload) }
                        self.finishV2Operation(channel)
                    }
                }
            }
        }
        PetLink.queue.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.clipboardID == id else { return }
            self.failV2("剪贴板同步超时，请检查对端权限与网络后重试。")
        }
    }
    /// 推送本端词库增量与配置快照；对端回传它的 Store，一次交换双向收敛。
    func sendSync(userTsv: String, device: String) {
        PetLink.queue.async { [weak self] in
            guard let self else { return }
            guard self.ready, self.currentID == nil, self.clipboardID == nil, !self.syncInFlight else {
                self.status("请连接支持词库同步的新版松萝，并等待当前传输完成。")
                DispatchQueue.main.async { [weak self] in self?.onFailure?() }
                return
            }
            let wire = SyncStoreHost.stageAndExport(userTsv: userTsv, device: device)
            let bytes = Data(wire.utf8)
            guard bytes.count <= 65_000 else {
                self.status("同步载荷超过 64KB，请先清理部分学习词再同步。")
                DispatchQueue.main.async { [weak self] in self?.onFailure?() }
                return
            }
            let token = UUID()
            self.syncToken = token
            self.syncInFlight = true
            self.status("正在同步词库与配置…")
            if let profile = self.v2Profile {
                self.openV2Operation(profile: profile) { [weak self] channel in
                    guard let self else { return }
                    channel.sendFrame(Data(("SYNC_CRDT\n" + wire).utf8)) { [weak self, weak channel] ok in
                        guard let self, let channel, ok else {
                            self?.failV2("词库同步失败：无法连接对端。")
                            return
                        }
                        self.receiveV2Response(channel) { [weak self, weak channel] response in
                            guard let self, let channel else { return }
                            guard response.hasPrefix("OK\n") else {
                                self.failV2("词库同步失败（对端拒绝或解析失败）。")
                                return
                            }
                            let reply = String(response.dropFirst(3))
                            let merged = SyncStoreHost.mergeIncoming(wire: reply)
                            self.syncInFlight = false
                            if merged.applied >= 0 {
                                self.status("同步完成：已应用对端 \(merged.applied) 条增量。")
                                DispatchQueue.main.async { [weak self] in
                                    self?.onSyncReceived?(merged.wordfreqTsv, merged.settings)
                                }
                                self.finishV2Operation(channel)
                            } else {
                                self.failV2("同步载荷解析失败：两端松萝版本可能不一致。")
                            }
                        }
                    }
                }
                PetLink.queue.asyncAfter(deadline: .now() + 20) { [weak self] in
                    guard let self, self.syncInFlight, self.syncToken == token else { return }
                    self.failV2("词库同步超时，请检查对端状态与网络后重试。")
                }
                return
            }
            guard self.syncSupported, let channel = self.channel else {
                self.syncInFlight = false
                self.status("请连接支持词库同步的新版松萝，并等待当前传输完成。")
                DispatchQueue.main.async { [weak self] in self?.onFailure?() }
                return
            }
            channel.send(3, bytes)
            PetLink.queue.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self, self.syncInFlight, self.syncToken == token else { return }
                self.syncInFlight = false
                self.status("词库同步超时，请检查对端状态与网络后重试。")
                DispatchQueue.main.async { [weak self] in self?.onFailure?() }
            }
        }
    }
    private func openV2Operation(profile: PetLink.Profile, completion: @escaping (PetLinkV2Channel) -> Void) {
        guard let target = v2Target(profile: profile, endpoint: v2Endpoint) else {
            failV2("配对码缺少对端地址，请重新粘贴。")
            return
        }
        let channel = PetLinkV2Channel(NWConnection(to: target, using: PetLinkV2.parameters()), role: .client, key: profile.key)
        v2Operation = channel
        channel.onAuthenticated = { [weak self, weak channel] in
            guard let self, let channel, self.v2Operation === channel else { return }
            completion(channel)
        }
        channel.onClose = { [weak self, weak channel] reason in
            guard let self, let channel, self.v2Operation === channel else { return }
            self.v2Operation = nil
            self.failV2(reason.isEmpty ? "连接已断开。" : reason)
        }
        channel.start()
    }
    private func finishV2Operation(_ channel: PetLinkV2Channel) {
        if v2Operation === channel { v2Operation = nil }
        channel.finish()
    }
    private func failV2(_ message: String) {
        let channel = v2Operation
        v2Operation = nil
        channel?.finish()
        clipboardID = nil
        syncInFlight = false
        clearFile()
        status(message)
        DispatchQueue.main.async { [weak self] in self?.onFailure?() }
    }
    private func receiveV2Response(_ channel: PetLinkV2Channel, completion: @escaping (String) -> Void) {
        channel.receiveFrame { [weak self, weak channel] result in
            guard let self, let channel, self.v2Operation === channel else { return }
            switch result {
            case .failure(let message): self.failV2(message.message)
            case .success(let data):
                guard let text = String(data: data, encoding: .utf8) else {
                    self.failV2("对端返回了无效消息。")
                    return
                }
                completion(text)
            }
        }
    }
    private func nextV2Chunk(channel: PetLinkV2Channel) {
        guard currentID != nil, let file else { return }
        do {
            let remaining = size - sent
            if remaining <= 0 {
                status("正在等待对端保存…")
                receiveV2Response(channel) { [weak self, weak channel] response in
                    guard let self, let channel else { return }
                    guard response == "OK" else {
                        self.failV2(response == "DENIED" ? "对端拒绝接收文件。" : "对端保存文件失败。")
                        return
                    }
                    let name = self.v2FileName
                    self.clearFile()
                    self.status("对端已保存：\(name)")
                    DispatchQueue.main.async { [weak self] in self?.onSaved?(name) }
                    self.finishV2Operation(channel)
                }
                return
            }
            let block = try file.read(upToCount: min(PetLinkV2.fileChunkBytes, Int(remaining))) ?? Data()
            guard !block.isEmpty, Int64(block.count) <= remaining else {
                throw PetLink.Failure.message("发送中文件发生变化，请重新选择。")
            }
            channel.sendFrame(block) { [weak self, weak channel] ok in
                guard let self, let channel, ok else {
                    self?.failV2("发送失败：连接已断开。")
                    return
                }
                self.sent += Int64(block.count)
                let value = self.size == 0 ? 1 : Double(self.sent) / Double(self.size)
                DispatchQueue.main.async { [weak self] in self?.onProgress?(value) }
                self.nextV2Chunk(channel: channel)
            }
        } catch { failV2(error.localizedDescription) }
    }
    private func receive(_ kind: UInt8, _ data: Data) {
        if kind == 3 {
            syncInFlight = false
            guard let wire = String(data: data, encoding: .utf8) else { channel?.close("同步回传无效。"); return }
            let merged = SyncStoreHost.mergeIncoming(wire: wire)
            if merged.applied >= 0 {
                status("同步完成：已应用对端 \(merged.applied) 条增量。")
                DispatchQueue.main.async { [weak self] in
                    self?.onSyncReceived?(merged.wordfreqTsv, merged.settings)
                }
            } else {
                status("同步载荷解析失败：两端松萝版本可能不一致。")
                DispatchQueue.main.async { [weak self] in self?.onFailure?() }
            }
            return
        }
        guard kind == 1, data.count <= 8192, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let message = object["kind"] as? String else { channel?.close("对端返回了无效消息。"); return }
        if message == "ready" {
            clipboardSupported = object["clipboard"] as? Int == 1
            syncSupported = object["sync"] as? Int == 1
            ready = true; status("已连接，可选择文件发送到桌宠。")
            DispatchQueue.main.async { [weak self] in self?.onReady?() }
        } else if message == "clipboardValue", let text = object["text"] as? String, text.utf8.count <= 4000, object["id"] as? String == clipboardID, clipboardID != nil {
            clipboardID = nil; status("已接收对端剪贴板文字。")
            DispatchQueue.main.async { [weak self] in self?.onClipboard?(text) }
        } else if message == "clipboardSaved", object["id"] as? String == clipboardID, clipboardID != nil {
            clipboardID = nil; status("文字已发送到对端剪贴板。")
            DispatchQueue.main.async { [weak self] in self?.onClipboard?(nil) }
        } else if message == "clipboardError", object["id"] as? String == clipboardID, clipboardID != nil {
            clipboardID = nil; status(object["message"] as? String ?? "对端未允许剪贴板同步。")
            DispatchQueue.main.async { [weak self] in self?.onFailure?() }
        } else if message == "accept", object["id"] as? String == currentID, currentID != nil { nextChunk() }
        else if message == "saved", object["id"] as? String == currentID, let name = object["name"] as? String {
            clearFile(); status("对端已校验并保存：\(name)")
            DispatchQueue.main.async { [weak self] in self?.onSaved?(name) }
        } else if message == "error" { channel?.close(object["message"] as? String ?? "对端无法接收文件。") }
        else { channel?.close("对端传输状态无效。") }
    }
    private func nextChunk() {
        guard let file, let id = currentID, let channel else { return }
        do {
            let block = try file.read(upToCount: 65_536) ?? Data()
            if block.isEmpty { channel.json(["kind": "end", "id": id]); status("正在等待对端校验和保存…"); return }
            guard sent + Int64(block.count) <= size else { throw PetLink.Failure.message("发送中文件发生变化，请重新选择。") }
            channel.send(2, block) { [weak self] in
                guard let self else { return }
                self.sent += Int64(block.count)
                let value = self.size == 0 ? 1 : Double(self.sent) / Double(self.size)
                DispatchQueue.main.async { [weak self] in self?.onProgress?(value) }
                self.nextChunk()
            }
        } catch { channel.close(error.localizedDescription) }
    }
}
