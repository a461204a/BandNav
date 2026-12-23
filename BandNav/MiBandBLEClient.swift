import Combine
import CoreBluetooth
import Foundation

enum MiBandConnectionState: Equatable {
    case idle
    case scanning
    case connecting
    case discovering
    case sessionConfig
    case authenticating
    case authenticated
    case failed(String)

    var label: String {
        switch self {
        case .idle: return "未連線"
        case .scanning: return "正在搜尋手環…"
        case .connecting: return "正在建立藍牙連線…"
        case .discovering: return "正在探索 FE95 服務…"
        case .sessionConfig: return "正在協商 V2 Session…"
        case .authenticating: return "正在進行加密握手…"
        case .authenticated: return "已通過加密認證"
        case .failed(let reason): return "失敗：\(reason)"
        }
    }

    var isActive: Bool {
        switch self {
        case .idle, .failed: return false
        default: return true
        }
    }
}

struct DiscoveredBand: Identifiable, Hashable {
    let id: UUID
    let name: String
    let isSystemConnected: Bool
}

struct BandNavigationPayload: Equatable {
    let dir: String
    let title: String
    let dist: String
    let road: String
    let sum: String
    let vib: Int
    let keepOn: Bool
}

@MainActor
final class MiBandBLEClient: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let shared = MiBandBLEClient()

    static let serviceFE95 = CBUUID(string: "FE95")
    static let serviceBattery = CBUUID(string: "180F")
    static let serviceDeviceInfo = CBUUID(string: "180A")

    static let charV2RX = CBUUID(string: "005E")
    static let charV2TX = CBUUID(string: "005F")
    static let charStdBattery = CBUUID(string: "2A19")

    static let bandAppPackageName = "com.dadi.bandnav"

    @Published var bluetoothState: CBManagerState = .unknown
    @Published var state: MiBandConnectionState = .idle
    @Published var candidates: [DiscoveredBand] = []
    @Published var connectedName: String = ""
    @Published var standardBatteryLevel: Int?
    @Published var encryptedBatteryLevel: Int?
    @Published var deviceInfo: MiBandDeviceInfo?
    @Published var installedApps: [MiBandRpkApp] = []
    @Published var identityMode: MiBandDeviceIdentityMode = .ios
    @Published var lastEvent: String = ""
    @Published var lastAckSummary: String = ""
    @Published var isNavigationSessionActive = false
    @Published var bandViewMode: String = "arrow"
    @Published var lastMapTransferStatus: String = ""
    @Published var isSendingMapImage = false

    var onBandViewModeChanged: ((String) -> Void)?
    var onNavigationReady: (() -> Void)?

    private var central: CBCentralManager!
    private var peripheralsById: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var rxChar: CBCharacteristic?
    private var txChar: CBCharacteristic?

    private var authKey: Data?
    private var appNonce: Data?
    private var sessionKeys: MiBandSessionKeys?
    private var txSeq: UInt8 = 0
    private var navSeq: Int = 0
    private var lastNavSendDate: Date?
    private let decoder = MiBandV2StreamDecoder()
    private var writeQueue: [Data] = []
    private var sentFrames: [UInt8: Data] = [:]
    private var scanStopTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var autoLaunchPending = false
    private var pendingPayload: BandNavigationPayload?

    private var mapFrameId: Int = 0
    private var mapTransferTask: Task<Void, Never>?
    private var mapAckContinuation: CheckedContinuation<Bool, Never>?
    private var waitingMapFrameId: Int?
    private var waitingMapAckIdx: Int?

    var installedBandNavApp: MiBandRpkApp? {
        installedApps.first { $0.packageName == Self.bandAppPackageName }
    }

    var isReadyForBandNavigation: Bool {
        state == .authenticated
    }

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    var bluetoothStatusText: String {
        switch bluetoothState {
        case .poweredOn: return "藍牙已開啟"
        case .poweredOff: return "藍牙未開啟，請到系統設定開啟"
        case .unauthorized: return "未授予藍牙權限，請至設定開啟"
        case .unsupported: return "裝置不支援低功耗藍牙"
        case .resetting: return "藍牙重置中…"
        default: return "藍牙狀態檢查中…"
        }
    }

    func refreshCandidates() {
        guard central.state == .poweredOn else {
            lastEvent = bluetoothStatusText
            return
        }
        peripheralsById.removeAll()
        var found: [DiscoveredBand] = []
        let connected = central.retrieveConnectedPeripherals(withServices: [
            Self.serviceFE95,
            Self.serviceBattery,
            Self.serviceDeviceInfo
        ])
        for peripheral in connected {
            peripheralsById[peripheral.identifier] = peripheral
            found.append(
                DiscoveredBand(
                    id: peripheral.identifier,
                    name: peripheral.name ?? "未命名 BLE 裝置",
                    isSystemConnected: true
                )
            )
        }
        candidates = sortCandidates(found)
        log("系統已連線 BLE 裝置：\(candidates.count) 個")

        if candidates.isEmpty {
            state = .scanning
            central.scanForPeripherals(withServices: [Self.serviceFE95], options: nil)
            scanStopTask?.cancel()
            scanStopTask = Task {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                if !Task.isCancelled {
                    self.central.stopScan()
                    if self.state == .scanning {
                        self.state = .idle
                        self.log("掃描結束，共找到 \(self.candidates.count) 個裝置")
                    }
                }
            }
        }
    }

    func connectAndProbe(authKeyHex: String, peripheralId: UUID? = nil) {
        guard central.state == .poweredOn else {
            state = .failed(bluetoothStatusText)
            return
        }
        guard let parsedKey = MiBandCrypto.parseAuthKey(authKeyHex) else {
            state = .failed("AuthKey 格式錯誤，需為 32 位十六進位字元")
            return
        }

        authKey = parsedKey
        resetSessionData()

        if let peripheralId, let target = peripheralsById[peripheralId] {
            startConnecting(target)
            return
        }

        // 若未指定裝置，先抓系統已連線的 FE95 周邊
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.serviceFE95])
        if let preferred = pickPreferredPeripheral(connected) {
            peripheralsById[preferred.identifier] = preferred
            candidates = sortCandidates(
                connected.map {
                    DiscoveredBand(id: $0.identifier, name: $0.name ?? "小米手環", isSystemConnected: true)
                }
            )
            startConnecting(preferred)
            return
        }

        // 系統未回傳 FE95 時，嘗試用電池服務再找一次並列出候選
        let fallback = central.retrieveConnectedPeripherals(withServices: [Self.serviceBattery])
        if let preferred = pickPreferredPeripheral(fallback) {
            peripheralsById[preferred.identifier] = preferred
            candidates = sortCandidates(
                fallback.map {
                    DiscoveredBand(id: $0.identifier, name: $0.name ?? "BLE 裝置", isSystemConnected: true)
                }
            )
            startConnecting(preferred)
            return
        }

        state = .failed("找不到已連線的小米手環（請確認手環已在系統藍牙連線）")
        log("retrieveConnectedPeripherals 未找到手環")
    }

    func disconnect() {
        scanStopTask?.cancel()
        cancelMapTransfer()
        central.stopScan()
        if let peripheral = activePeripheral {
            if let rxChar, rxChar.isNotifying {
                peripheral.setNotifyValue(false, for: rxChar)
            }
            central.cancelPeripheralConnection(peripheral)
        }
        activePeripheral = nil
        rxChar = nil
        txChar = nil
        sessionKeys = nil
        appNonce = nil
        decoder.reset()
        state = .idle
        log("已斷開手環 BLE 連線")
    }

    func refreshDeviceData() {
        guard state == .authenticated else { return }
        sendEncryptedCommand(MiBandProtocol.encodeBatteryRequest(), label: "2/1 讀取電量")
        sendEncryptedCommand(MiBandProtocol.encodeDeviceInfoRequest(), label: "2/2 讀取裝置資訊")
        sendEncryptedCommand(MiBandProtocol.encodeRpkListRequest(), label: "20/0 讀取 RPK 清單")
    }

    func launchBandNavApp() {
        guard state == .authenticated else { return }
        let app = installedBandNavApp ?? MiBandRpkApp(packageName: Self.bandAppPackageName, fingerprint: Data(), name: "手環導航")
        sendEncryptedCommand(
            MiBandProtocol.encodeRpkLaunch(app, uri: "hap://app/\(app.packageName)/pages/index"),
            label: "20/4 喚醒手環導航頁"
        )
    }

    func sendNavigationFrame(
        dir: String,
        title: String,
        dist: String,
        road: String,
        sum: String = "",
        vib: Int = 0,
        keepOn: Bool = false,
        preferredView: String? = nil
    ) {
        guard state == .authenticated else { return }
        let app = installedBandNavApp ?? MiBandRpkApp(packageName: Self.bandAppPackageName, fingerprint: Data(), name: "手環導航")
        navSeq += 1
        var payloadObj: [String: Any] = [
            "type": "nav",
            "seq": navSeq,
            "dir": dir,
            "title": title,
            "dist": dist,
            "road": road,
            "sum": sum,
            "vib": vib,
            "keepOn": keepOn
        ]
        if let preferredView {
            payloadObj["view"] = preferredView
        }
        guard let jsonData = try? JSONSerialization.data(withJSONObject: payloadObj, options: []) else {
            log("導航 JSON 編碼失敗")
            return
        }
        lastNavSendDate = Date()
        sendEncryptedCommand(
            MiBandProtocol.encodeRpkSyncStatus(app, connected: true),
            label: "20/7 確認通道連線"
        )
        sendEncryptedCommand(
            MiBandProtocol.encodeRpkMessage(app, payload: jsonData),
            label: "20/8 推送幀 #\(navSeq) (\(dir) \(dist))"
        )
    }

    func sendNavigationStop() {
        cancelMapTransfer()
        guard state == .authenticated else { return }
        let app = installedBandNavApp ?? MiBandRpkApp(packageName: Self.bandAppPackageName, fingerprint: Data(), name: "手環導航")
        navSeq += 1
        let payloadObj: [String: Any] = ["type": "stop", "seq": navSeq]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: payloadObj, options: []) else { return }
        lastNavSendDate = Date()
        sendEncryptedCommand(
            MiBandProtocol.encodeRpkMessage(app, payload: jsonData),
            label: "20/8 推送結束導航"
        )
    }

    func setBandViewMode(_ mode: String) {
        let normalized = mode == "map" ? "map" : "arrow"
        bandViewMode = normalized
        guard state == .authenticated else { return }
        let app = installedBandNavApp ?? MiBandRpkApp(packageName: Self.bandAppPackageName, fingerprint: Data(), name: "手環導航")
        guard let jsonData = try? JSONSerialization.data(withJSONObject: ["type": "set_view", "mode": normalized], options: []) else {
            return
        }
        sendEncryptedCommand(
            MiBandProtocol.encodeRpkSyncStatus(app, connected: true),
            label: "20/7 確認通道連線"
        )
        sendEncryptedCommand(
            MiBandProtocol.encodeRpkMessage(app, payload: jsonData),
            label: "20/8 切換手環模式 (\(normalized))"
        )
    }

    func cancelMapTransfer() {
        mapTransferTask?.cancel()
        mapTransferTask = nil
        resolveMapAck(false)
        isSendingMapImage = false
    }

    /// 將 JPEG／PNG 地圖分塊推送至手環（每塊 ≤ 900B 原始資料 / ~1,200 字元 Base64；優先採用逐塊 ACK 流控，若未收到回執則自動降級為等速串流保底）
    func sendMapImage(_ imageData: Data, ext: String = "jpg", autoSwitchToMap: Bool = false) {
        guard state == .authenticated, !imageData.isEmpty else { return }

        cancelMapTransfer()
        let app = installedBandNavApp ?? MiBandRpkApp(packageName: Self.bandAppPackageName, fingerprint: Data(), name: "手環導航")
        let rawChunkSize = 900
        var chunks: [String] = []
        var offset = 0
        while offset < imageData.count {
            let end = min(imageData.count, offset + rawChunkSize)
            chunks.append(imageData.subdata(in: offset..<end).base64EncodedString())
            offset = end
        }
        guard !chunks.isEmpty else { return }

        mapFrameId += 1
        let frameId = mapFrameId
        isSendingMapImage = true
        lastMapTransferStatus = "傳送地圖 #\(frameId)（\(imageData.count)B / \(chunks.count) 塊）…"

        mapTransferTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let startedAt = Date()
            defer {
                if self.mapFrameId == frameId {
                    self.isSendingMapImage = false
                }
            }

            let startObj: [String: Any] = [
                "type": "map_start",
                "id": frameId,
                "total": chunks.count,
                "size": imageData.count,
                "ext": ext,
                "autoView": autoSwitchToMap
            ]
            guard let startJson = try? JSONSerialization.data(withJSONObject: startObj, options: []) else {
                self.lastMapTransferStatus = "地圖封裝失敗"
                return
            }

            if autoSwitchToMap {
                self.bandViewMode = "map"
            }

            self.sendEncryptedCommand(
                MiBandProtocol.encodeRpkMessage(app, payload: startJson),
                label: "20/8 地圖開始 #\(frameId) (\(chunks.count) 塊)"
            )
            var useAckMode = await self.waitForMapAck(frameId: frameId, expectedIdx: -1, timeoutSeconds: 1.2)
            guard !Task.isCancelled, self.state == .authenticated else { return }

            if !useAckMode {
                self.log("地圖 #\(frameId) 未收到開始回執，改採等速分段串流（\(chunks.count) 塊）")
            }

            for (idx, b64) in chunks.enumerated() {
                guard !Task.isCancelled, self.state == .authenticated else { return }
                await self.waitForWriteQueueDrain()
                guard !Task.isCancelled, self.state == .authenticated else { return }

                let chunkObj: [String: Any] = [
                    "type": "map_chunk",
                    "id": frameId,
                    "idx": idx,
                    "data": b64
                ]
                guard let chunkJson = try? JSONSerialization.data(withJSONObject: chunkObj, options: []) else {
                    self.lastMapTransferStatus = "地圖分塊編碼失敗"
                    return
                }
                self.sendEncryptedCommand(
                    MiBandProtocol.encodeRpkMessage(app, payload: chunkJson),
                    label: "20/8 地圖 #\(frameId) [\(idx + 1)/\(chunks.count)]"
                )

                let isLast = idx == chunks.count - 1
                if useAckMode {
                    let expectedIdx = isLast ? Int.max : idx
                    let timeout = isLast ? 3.0 : 1.5
                    let ok = await self.waitForMapAck(frameId: frameId, expectedIdx: expectedIdx, timeoutSeconds: timeout)
                    guard !Task.isCancelled, self.state == .authenticated else { return }
                    if !ok {
                        if isLast {
                            self.log("地圖 #\(frameId) 末塊寫檔回執逾時（圖片可能已完成寫入）")
                        } else {
                            useAckMode = false
                            self.log("地圖 #\(frameId) 第 \(idx + 1) 塊回執逾時，續改等速串流")
                        }
                    }
                } else {
                    let delayNs: UInt64 = isLast ? 350_000_000 : 180_000_000
                    try? await Task.sleep(nanoseconds: delayNs)
                }
            }

            let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            let modeLabel = useAckMode ? "ACK" : "串流"
            self.lastMapTransferStatus = "地圖 #\(frameId) 已送達（\(modeLabel) · \(imageData.count)B · \(elapsedMs)ms）"
            self.log("✓ \(self.lastMapTransferStatus)")
        }
    }

    private func waitForWriteQueueDrain() async {
        var rounds = 0
        while !writeQueue.isEmpty && rounds < 20 && !Task.isCancelled {
            rounds += 1
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func waitForMapAck(frameId: Int, expectedIdx: Int, timeoutSeconds: Double) async -> Bool {
        resolveMapAck(false)
        waitingMapFrameId = frameId
        waitingMapAckIdx = expectedIdx
        return await withCheckedContinuation { continuation in
            self.mapAckContinuation = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard let self,
                      self.waitingMapFrameId == frameId,
                      self.waitingMapAckIdx == expectedIdx
                else { return }
                self.resolveMapAck(false)
            }
        }
    }

    private func resolveMapAck(_ ok: Bool) {
        waitingMapFrameId = nil
        waitingMapAckIdx = nil
        if let continuation = mapAckContinuation {
            mapAckContinuation = nil
            continuation.resume(returning: ok)
        }
    }

    func startNavigationSession(autoLaunch: Bool, initialPayload: BandNavigationPayload?) {
        isNavigationSessionActive = true
        autoLaunchPending = autoLaunch
        pendingPayload = initialPayload
        reconnectTask?.cancel()

        if state == .authenticated {
            flushNavigationAfterReady()
            return
        }

        if !state.isActive {
            attemptAutoConnect()
        }
    }

    @discardableResult
    func pushNavigationPayload(_ payload: BandNavigationPayload, preferredView: String? = nil) -> Bool {
        pendingPayload = payload
        if state == .authenticated {
            sendNavigationFrame(
                dir: payload.dir,
                title: payload.title,
                dist: payload.dist,
                road: payload.road,
                sum: payload.sum,
                vib: payload.vib,
                keepOn: payload.keepOn,
                preferredView: preferredView
            )
            return true
        }
        if isNavigationSessionActive && !state.isActive {
            attemptAutoConnect()
        }
        return false
    }

    func endNavigationSession(sendStop: Bool) {
        isNavigationSessionActive = false
        autoLaunchPending = false
        pendingPayload = nil
        reconnectTask?.cancel()
        cancelMapTransfer()
        if sendStop && state == .authenticated {
            sendNavigationStop()
        }
    }

    private func attemptAutoConnect() {
        guard central.state == .poweredOn else { return }
        guard let savedHex = AuthKeyStore.loadHex(), !savedHex.isEmpty else {
            log("尚未設定 AuthKey，略過自動連線手環（將由 A 級通知保底）")
            return
        }
        connectAndProbe(authKeyHex: savedHex, peripheralId: nil)
    }

    private func flushNavigationAfterReady() {
        guard isNavigationSessionActive, state == .authenticated else { return }
        if autoLaunchPending {
            autoLaunchPending = false
            launchBandNavApp()
            if let payload = pendingPayload {
                Task {
                    try? await Task.sleep(nanoseconds: 550_000_000)
                    guard self.isNavigationSessionActive, self.state == .authenticated else { return }
                    let latest = self.pendingPayload ?? payload
                    self.sendNavigationFrame(
                        dir: latest.dir,
                        title: latest.title,
                        dist: latest.dist,
                        road: latest.road,
                        sum: latest.sum,
                        vib: latest.vib,
                        keepOn: latest.keepOn,
                        preferredView: self.bandViewMode
                    )
                    self.onNavigationReady?()
                }
            }
        } else if let payload = pendingPayload {
            sendNavigationFrame(
                dir: payload.dir,
                title: payload.title,
                dist: payload.dist,
                road: payload.road,
                sum: payload.sum,
                vib: payload.vib,
                keepOn: payload.keepOn,
                preferredView: bandViewMode
            )
            onNavigationReady?()
        }
    }

    private func scheduleReconnectIfNeeded() {
        guard isNavigationSessionActive else { return }
        reconnectTask?.cancel()
        reconnectTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, self.isNavigationSessionActive, !self.state.isActive else { return }
            self.log("導航期間自動嘗試重連手環…")
            self.attemptAutoConnect()
        }
    }

    // MARK: - Connection & Handshake Flow

    private func startConnecting(_ peripheral: CBPeripheral) {
        scanStopTask?.cancel()
        central.stopScan()
        if let old = activePeripheral, old.identifier != peripheral.identifier {
            central.cancelPeripheralConnection(old)
        }
        activePeripheral = peripheral
        peripheral.delegate = self
        connectedName = peripheral.name ?? "小米手環"
        state = .connecting
        log("開始連線 \(connectedName)（Key: \(authKey.map(MiBandCrypto.redactedKey) ?? "無")，身份: \(identityMode.label)）")
        central.connect(peripheral, options: nil)
    }

    private func resetSessionData() {
        cancelMapTransfer()
        standardBatteryLevel = nil
        encryptedBatteryLevel = nil
        deviceInfo = nil
        installedApps = []
        lastAckSummary = ""
        lastMapTransferStatus = ""
        rxChar = nil
        txChar = nil
        sessionKeys = nil
        appNonce = nil
        txSeq = 0
        writeQueue.removeAll()
        sentFrames.removeAll()
        decoder.reset()
    }

    private func nextSeq() -> UInt8 {
        let current = txSeq
        txSeq &+= 1
        return current
    }

    private func writeFrame(_ frame: Data, label: String) {
        guard let peripheral = activePeripheral, txChar != nil else {
            log("寫入略過（缺少 TX 特徵）：\(label)")
            return
        }
        let mtu = max(20, peripheral.maximumWriteValueLength(for: .withoutResponse))
        var offset = 0
        while offset < frame.count {
            let end = min(frame.count, offset + mtu)
            writeQueue.append(frame.subdata(in: offset..<end))
            offset = end
        }
        pumpWriteQueue()
        log("→ \(label)（\(frame.count)B）")
    }

    private func pumpWriteQueue() {
        guard let peripheral = activePeripheral, let txChar else { return }
        while !writeQueue.isEmpty && peripheral.canSendWriteWithoutResponse {
            let chunk = writeQueue.removeFirst()
            peripheral.writeValue(chunk, for: txChar, type: .withoutResponse)
        }
    }

    private func sendPlainCommand(_ command: Data, label: String) {
        do {
            let seq = nextSeq()
            let frame = try MiBandV2Framing.encodeDataFrame(
                seq: seq,
                channel: .protobuf,
                body: command,
                keys: nil,
                encrypted: false
            )
            sentFrames[seq] = frame
            writeFrame(frame, label: "\(label) [seq=\(seq)]")
        } catch {
            fail("封裝明文指令失敗：\(error.localizedDescription)")
        }
    }

    private func sendEncryptedCommand(_ command: Data, label: String) {
        do {
            let seq = nextSeq()
            let frame = try MiBandV2Framing.encodeDataFrame(
                seq: seq,
                channel: .protobuf,
                body: command,
                keys: sessionKeys,
                encrypted: true
            )
            sentFrames[seq] = frame
            writeFrame(frame, label: "\(label) [seq=\(seq)]")
        } catch {
            fail("封裝加密指令失敗：\(error.localizedDescription)")
        }
    }

    private func handleFrame(_ frame: MiBandV2Frame) {
        switch frame.type {
        case .ack:
            return
        case .nack:
            let pending = txSeq &- frame.seq
            if pending > 0 && pending <= 32 {
                log("← 收到 NACK seq=\(frame.seq)，重傳 \(pending) 筆")
                for offset in 0..<pending {
                    let s = frame.seq &+ offset
                    if let cached = sentFrames[s] {
                        writeFrame(cached, label: "重傳 seq=\(s)")
                    }
                }
            } else {
                log("← 收到 NACK seq=\(frame.seq)")
            }
            return
        case .sessionConfig:
            log("← 收到 SessionConfig 回應（\(frame.payload.count)B）")
            if state == .sessionConfig {
                startAuthStep1()
            }
        case .data:
            // 收到每個 Data 封包都回覆 ACK
            let ack = MiBandV2Framing.encodeAck(seq: frame.seq)
            writeFrame(ack, label: "ACK(\(frame.seq))")

            guard let channel = frame.channel,
                  let opcode = frame.dataOpcode,
                  let rawBody = frame.dataBody
            else { return }

            guard channel == MiBandV2Channel.protobuf.rawValue else {
                log("← 非 Protobuf 通道 ch=\(channel) len=\(rawBody.count)")
                return
            }

            let commandBytes: Data
            if opcode == MiBandV2DataOpcode.encrypted.rawValue {
                guard let keys = sessionKeys else {
                    log("← 收到加密封包但尚未完成金鑰派生")
                    return
                }
                do {
                    commandBytes = try MiBandCrypto.aes128CTRCrypt(
                        key: keys.decryptionKey,
                        iv: keys.decryptionKey,
                        data: rawBody
                    )
                } catch {
                    log("← 解密失敗：\(error.localizedDescription)")
                    return
                }
            } else {
                commandBytes = rawBody
            }

            let cmd = MiBandProtocol.decodeCommand(commandBytes)
            handleCommand(cmd)
        }
    }

    private func startAuthStep1() {
        do {
            let nonce = try MiBandCrypto.randomBytes(count: 16)
            appNonce = nonce
            state = .authenticating
            let cmd = MiBandProtocol.encodeAuthStep1(appNonce: nonce)
            sendPlainCommand(cmd, label: "Auth Step1 (1/26)")
        } catch {
            fail("產生隨機數失敗：\(error.localizedDescription)")
        }
    }

    private func handleCommand(_ cmd: MiBandCommand) {
        let subText = cmd.subtype.map(String.init) ?? "-"
        log("← Cmd \(cmd.type)/\(subText) status=\(cmd.status.map(String.init) ?? "-")")

        switch (cmd.type, cmd.subtype) {
        case (MiBandProtocol.cmdAuth, MiBandProtocol.authSubtypeNonce):
            handleAuthStep2(cmd)

        case (MiBandProtocol.cmdAuth, MiBandProtocol.authSubtypeConfirm):
            if let status = cmd.status, status != 0 {
                fail("手環拒絕認證（status=\(status)）")
                return
            }
            state = .authenticated
            log("✓ 加密握手完成！開始查詢電量、裝置資訊與 RPK 清單")
            refreshDeviceData()

        case (MiBandProtocol.cmdSystem, MiBandProtocol.sysSubtypeBattery):
            if let sys = cmd.systemBytes, let bat = MiBandProtocol.decodeBattery(sys) {
                encryptedBatteryLevel = bat.level
                log("✓ 加密電量：\(bat.level.map { "\($0)%" } ?? "未知")（狀態 \(bat.state.map(String.init) ?? "-")）")
            }

        case (MiBandProtocol.cmdSystem, MiBandProtocol.sysSubtypeDeviceInfo):
            if let sys = cmd.systemBytes, let info = MiBandProtocol.decodeDeviceInfo(sys) {
                deviceInfo = info
                log("✓ 裝置資訊：model=\(info.model) fw=\(info.firmware) sn=\(info.serialNumber)")
            }

        case (MiBandProtocol.cmdRpk, MiBandProtocol.rpkSubtypeList):
            if let rpk = cmd.rpkBytes {
                let apps = MiBandProtocol.decodeRpkList(rpk)
                installedApps = apps
                log("✓ 已安裝快應用：共 \(apps.count) 個")
                if isNavigationSessionActive {
                    flushNavigationAfterReady()
                }
            }

        case (MiBandProtocol.cmdRpk, MiBandProtocol.rpkSubtypeLaunched):
            if let rpk = cmd.rpkBytes, let app = MiBandProtocol.decodeRpkLaunched(rpk) {
                log("← 手環快應用詢問連線狀態：\(app.packageName)")
                sendEncryptedCommand(MiBandProtocol.encodeRpkSyncStatus(app, connected: true), label: "20/7 回覆已連線")
            }

        case (MiBandProtocol.cmdRpk, MiBandProtocol.rpkSubtypeMessage),
             (MiBandProtocol.cmdRpk, MiBandProtocol.rpkSubtypeWearMessage):
            if let rpk = cmd.rpkBytes {
                let (app, payload) = MiBandProtocol.decodeRpkMessage(rpk)
                handleWearMessage(payload, packageName: app?.packageName ?? "rpk")
            }

        default:
            break
        }
    }

    private func handleWearMessage(_ payload: Data, packageName: String) {
        let text = String(data: payload, encoding: .utf8) ?? "\(payload.count)B"
        if let json = (try? JSONSerialization.jsonObject(with: payload, options: [])) as? [String: Any],
           let type = json["type"] as? String {
            if type != "view",
               let reportedMode = json["mode"] as? String,
               (reportedMode == "map" || reportedMode == "arrow"),
               reportedMode != bandViewMode {
                bandViewMode = reportedMode
                onBandViewModeChanged?(reportedMode)
            }

            switch type {
            case "map_ack":
                let frameId = (json["id"] as? Int) ?? -1
                let idx = (json["idx"] as? Int) ?? -99
                let ok = (json["ok"] as? Bool) ?? false
                if frameId == waitingMapFrameId && idx == waitingMapAckIdx {
                    resolveMapAck(ok)
                }
                return

            case "map_done":
                let frameId = (json["id"] as? Int) ?? -1
                let ok = (json["ok"] as? Bool) ?? false
                if frameId == waitingMapFrameId && waitingMapAckIdx == Int.max {
                    resolveMapAck(ok)
                }
                lastAckSummary = text
                log("← 地圖回執 [\(packageName)]：\(text)")
                return

            case "view":
                let mode = (json["mode"] as? String) == "map" ? "map" : "arrow"
                let changed = mode != bandViewMode
                bandViewMode = mode
                lastAckSummary = "手環切換為：\(mode == "map" ? "街道地圖" : "大箭頭")"
                log("← 手環切換顯示模式：\(mode)")
                if changed || mode == "map" {
                    onBandViewModeChanged?(mode)
                }
                return

            default:
                break
            }
        }

        let rttText: String
        if let sent = lastNavSendDate {
            let ms = Int(Date().timeIntervalSince(sent) * 1000)
            rttText = "（延遲 \(ms)ms）"
        } else {
            rttText = ""
        }
        lastAckSummary = "\(text)\(rttText)"
        log("✓ 收到手環回執 [\(packageName)]：\(text)\(rttText)")
    }

    private func handleAuthStep2(_ cmd: MiBandCommand) {
        guard let authBytes = cmd.authBytes,
              let (deviceNonce, deviceHMAC) = MiBandProtocol.decodeAuthDeviceVerify(authBytes),
              let authKey,
              let appNonce
        else {
            fail("Auth Step2 封包解析失敗")
            return
        }

        do {
            let keys = try MiBandCrypto.deriveSessionKeys(
                authKey: authKey,
                appNonce: appNonce,
                deviceNonce: deviceNonce
            )

            // 驗證手環 HMAC = HMAC-SHA256(decryptionKey, deviceNonce || appNonce)
            var watchMsg = Data(capacity: deviceNonce.count + appNonce.count)
            watchMsg.append(deviceNonce)
            watchMsg.append(appNonce)
            let expectedHMAC = MiBandCrypto.hmacSHA256(key: keys.decryptionKey, message: watchMsg)

            guard expectedHMAC == deviceHMAC else {
                fail("AuthKey 不符（手環 HMAC 驗證失敗），請確認是否為目前配對的金鑰")
                disconnectKeepingFailure()
                return
            }

            sessionKeys = keys

            // 手機認證證明 = HMAC-SHA256(encryptionKey, appNonce || deviceNonce)
            var phoneMsg = Data(capacity: appNonce.count + deviceNonce.count)
            phoneMsg.append(appNonce)
            phoneMsg.append(deviceNonce)
            let encryptedNonces = MiBandCrypto.hmacSHA256(key: keys.encryptionKey, message: phoneMsg)

            // AES-128-CCM 加密 CompanionDevice
            let companion = MiBandProtocol.encodeCompanionDevice(deviceType: identityMode)
            let nonce12 = keys.ccmNonce(base4: keys.encryptionNonce, counter: 0)
            let encryptedInfo = try MiBandCrypto.aes128CCMEncrypt(
                key: keys.encryptionKey,
                nonce12: nonce12,
                plaintext: companion,
                tagLength: 4
            )

            let confirmCmd = MiBandProtocol.encodeAuthStep2Confirm(
                encryptedNonces: encryptedNonces,
                encryptedDeviceInfo: encryptedInfo
            )
            sendPlainCommand(confirmCmd, label: "Auth Step3 Confirm (1/27)")
        } catch {
            fail("Auth Step3 加密失敗：\(error.localizedDescription)")
        }
    }

    private func disconnectKeepingFailure() {
        if let peripheral = activePeripheral {
            if let rxChar, rxChar.isNotifying {
                peripheral.setNotifyValue(false, for: rxChar)
            }
            central.cancelPeripheralConnection(peripheral)
        }
        activePeripheral = nil
        rxChar = nil
        txChar = nil
    }

    private func fail(_ reason: String) {
        state = .failed(reason)
        log("✗ \(reason)")
    }

    private func log(_ message: String) {
        lastEvent = message
        DebugLog.shared.add("[BLE] \(message)")
    }

    private func sortCandidates(_ list: [DiscoveredBand]) -> [DiscoveredBand] {
        list.sorted { lhs, rhs in
            bandPriority(lhs.name) < bandPriority(rhs.name)
        }
    }

    private func pickPreferredPeripheral(_ list: [CBPeripheral]) -> CBPeripheral? {
        list.sorted { bandPriority($0.name ?? "") < bandPriority($1.name ?? "") }.first
    }

    private func bandPriority(_ name: String) -> Int {
        let lower = name.lowercased()
        if lower.contains("band 11") || lower.contains("手环 11") || lower.contains("手環 11") { return 0 }
        if lower.contains("band") || lower.contains("xiaomi") || lower.contains("mi ") || lower.contains("手環") || lower.contains("手环") { return 1 }
        return 2
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bluetoothState = central.state
        if central.state == .poweredOn {
            refreshCandidates()
            if isNavigationSessionActive && !state.isActive {
                attemptAutoConnect()
            }
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        peripheralsById[peripheral.identifier] = peripheral
        if !candidates.contains(where: { $0.id == peripheral.identifier }) {
            let item = DiscoveredBand(
                id: peripheral.identifier,
                name: peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? "未知 FE95 裝置",
                isSystemConnected: false
            )
            candidates = sortCandidates(candidates + [item])
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        state = .discovering
        log("已連上 \(peripheral.name ?? "手環")，探索 FE95 與標準電池服務…")
        peripheral.discoverServices([Self.serviceFE95, Self.serviceBattery])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        fail("無法連線手環：\(error?.localizedDescription ?? "未知錯誤")")
        scheduleReconnectIfNeeded()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        cancelMapTransfer()
        if case .failed = state {
            scheduleReconnectIfNeeded()
            return
        }
        if let error {
            log("手環已斷線：\(error.localizedDescription)")
        } else {
            log("手環已斷線")
        }
        state = .idle
        scheduleReconnectIfNeeded()
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            fail("探索服務失敗：\(error.localizedDescription)")
            return
        }
        guard let services = peripheral.services, !services.isEmpty else {
            fail("找不到藍牙服務")
            return
        }

        var foundFE95 = false
        for service in services {
            if service.uuid == Self.serviceFE95 {
                foundFE95 = true
                peripheral.discoverCharacteristics([Self.charV2RX, Self.charV2TX], for: service)
            } else if service.uuid == Self.serviceBattery {
                peripheral.discoverCharacteristics([Self.charStdBattery], for: service)
            }
        }
        if !foundFE95 {
            fail("手環未提供 FE95 服務")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            fail("探索特徵失敗：\(error.localizedDescription)")
            return
        }
        guard let characteristics = service.characteristics else { return }

        for char in characteristics {
            if char.uuid == Self.charStdBattery {
                peripheral.readValue(for: char)
            } else if char.uuid == Self.charV2RX {
                rxChar = char
            } else if char.uuid == Self.charV2TX {
                txChar = char
            }
        }

        if service.uuid == Self.serviceFE95 {
            guard let rxChar, txChar != nil else {
                fail("找不到 BLE V2 特徵（005E / 005F）")
                return
            }
            log("已找到 005E / 005F，訂閱通知中…")
            peripheral.setNotifyValue(true, for: rxChar)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            fail("訂閱 005E 通知失敗：\(error.localizedDescription)")
            return
        }
        guard characteristic.uuid == Self.charV2RX, characteristic.isNotifying else { return }
        state = .sessionConfig
        txSeq = 0
        let configFrame = MiBandV2Framing.encodeSessionConfigStart(seq: 0)
        writeFrame(configFrame, label: "SessionConfig START")
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        pumpWriteQueue()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            log("讀取特徵失敗：\(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value else { return }

        if characteristic.uuid == Self.charStdBattery, let first = data.first {
            standardBatteryLevel = Int(first)
            log("標準電池服務電量：\(first)%")
            return
        }

        if characteristic.uuid == Self.charV2RX {
            let frames = decoder.feed(data)
            for frame in frames {
                handleFrame(frame)
            }
        }
    }
}
