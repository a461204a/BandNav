import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct BandTab: View {
    @ObservedObject private var ble = MiBandBLEClient.shared
    @State private var authKeyInput = ""
    @State private var savedKeyMask = ""
    @State private var importMessage: String?
    @State private var extractedKeys: [ExtractedBandKey] = []
    @State private var showingPicker = false
    @State private var isRenderingTestMap = false
    @State private var testMapPreview: UIImage?
    @State private var testMapInfo = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("階段 B0：藍牙直連驗證") {
                    HStack {
                        Label(ble.bluetoothStatusText, systemImage: "dot.radiowaves.left.and.right")
                        Spacer()
                        Text(ble.state.label)
                            .font(.caption.bold())
                            .foregroundStyle(stateColor)
                    }
                    if !ble.lastEvent.isEmpty {
                        Text(ble.lastEvent)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("1. 手環 AuthKey（32 位十六進位）") {
                    if !savedKeyMask.isEmpty {
                        HStack {
                            Text("已儲存金鑰")
                            Spacer()
                            Text(savedKeyMask)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }

                    TextField("貼上 32 位 hex AuthKey（可含 0x）", text: $authKeyInput)
                        .font(.system(.footnote, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    HStack {
                        Button("儲存金鑰") {
                            saveManualKey()
                        }
                        .buttonStyle(.borderedProminent)

                        Button("從 Mi Fitness 匯入") {
                            showingPicker = true
                        }
                        .buttonStyle(.bordered)
                    }

                    if let importMessage {
                        Text(importMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if !extractedKeys.isEmpty {
                        ForEach(extractedKeys) { item in
                            Button {
                                applyKey(item.authKeyHex, note: "已套用 \(item.name) 的金鑰")
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name).foregroundStyle(.primary)
                                    Text("\(item.authKeyHex.prefix(6))****\(item.authKeyHex.suffix(6)) · \(item.sourceHint)")
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    Text("可於「檔案 App → 我的 iPhone」挑選 Mi Fitness 資料夾（或裡面的 manifest.sqlite），或直接從 AstroBox 貼上 32 位 AuthKey。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("2. 連線與握手測試") {
                    Picker("握手身份", selection: $ble.identityMode) {
                        ForEach(MiBandDeviceIdentityMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }

                    if ble.state.isActive {
                        if ble.state == .authenticated {
                            Button {
                                ble.refreshDeviceData()
                            } label: {
                                Label("重新讀取電量與 RPK 清單", systemImage: "arrow.clockwise")
                            }
                        }
                        Button(role: .destructive) {
                            ble.disconnect()
                        } label: {
                            Label("斷開手環連線", systemImage: "xmark.circle")
                        }
                    } else {
                        Button {
                            connect(peripheralId: nil)
                        } label: {
                            Label("自動連線並驗證手環 11", systemImage: "bolt.horizontal.circle.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(effectiveKeyHex.isEmpty)

                        Button {
                            ble.refreshCandidates()
                        } label: {
                            Label("重新搜尋系統已連線手環", systemImage: "magnifyingglass")
                        }
                    }

                    if !ble.candidates.isEmpty {
                        ForEach(ble.candidates) { band in
                            Button {
                                connect(peripheralId: band.id)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(band.name).foregroundStyle(.primary)
                                        Text(band.isSystemConnected ? "系統藍牙已連線" : "藍牙掃描發現")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("連線")
                                        .font(.caption)
                                        .foregroundStyle(.blue)
                                }
                            }
                            .disabled(effectiveKeyHex.isEmpty)
                        }
                    }
                }

                if ble.standardBatteryLevel != nil || ble.encryptedBatteryLevel != nil || ble.deviceInfo != nil || !ble.installedApps.isEmpty {
                    Section("3. 加密通道讀取結果") {
                        if !ble.connectedName.isEmpty {
                            infoRow("裝置名稱", ble.connectedName)
                        }
                        if let std = ble.standardBatteryLevel {
                            infoRow("標準 BLE 電量 (180F)", "\(std)%")
                        }
                        if let enc = ble.encryptedBatteryLevel {
                            infoRow("加密通道電量 (2/1)", "\(enc)%")
                        }
                        if let info = ble.deviceInfo {
                            if !info.model.isEmpty { infoRow("型號 (2/2)", info.model) }
                            if !info.firmware.isEmpty { infoRow("韌體版本", info.firmware) }
                            if !info.serialNumber.isEmpty { infoRow("序號", info.serialNumber) }
                        }
                    }

                    Section("4. 手環已安裝快應用 (20/0，共 \(ble.installedApps.count) 個)") {
                        if ble.installedApps.isEmpty {
                            Text("尚未回傳或手環目前沒有第三方快應用。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(ble.installedApps) { app in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(app.name).font(.subheadline.bold())
                                    Text(app.packageName)
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    Text("指紋：\(app.shortFingerprint)")
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    if ble.state == .authenticated {
                        Section("5. 階段 B1：手環大箭頭推送測試") {
                            if let app = ble.installedBandNavApp {
                                Label("已偵測到快應用：\(app.name)（\(app.packageName)）", systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            } else {
                                Text("尚未在清單中偵測到 com.dadi.bandnav，請先用 AstroBox 安裝 debug.rpk 後按「重新讀取」。")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }

                            if !ble.lastAckSummary.isEmpty {
                                Text("手環回執：\(ble.lastAckSummary)")
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.blue)
                            }

                            Button {
                                ble.launchBandNavApp()
                            } label: {
                                Label("自動喚醒手環導航頁 (20/4)", systemImage: "arrow.up.forward.app")
                            }

                            Button {
                                ble.sendNavigationFrame(
                                    dir: "right",
                                    title: "右轉",
                                    dist: "50m",
                                    road: "中山北路三段",
                                    sum: "剩 420m · 5分",
                                    vib: 1
                                )
                            } label: {
                                Label("推送：右轉 50m（大箭頭＋短震）", systemImage: "arrow.turn.up.right")
                            }

                            Button {
                                ble.sendNavigationFrame(
                                    dir: "left",
                                    title: "左轉",
                                    dist: "120m",
                                    road: "市民大道四段",
                                    sum: "剩 300m · 4分",
                                    vib: 0
                                )
                            } label: {
                                Label("推送：左轉 120m（大箭頭）", systemImage: "arrow.turn.up.left")
                            }

                            Button {
                                ble.sendNavigationFrame(
                                    dir: "uturn",
                                    title: "現在迴轉",
                                    dist: "10m",
                                    road: "前方路口迴轉",
                                    sum: "剩 180m · 2分",
                                    vib: 2
                                )
                            } label: {
                                Label("推送：現在迴轉（長震）", systemImage: "arrow.uturn.left")
                            }

                            Button {
                                ble.sendNavigationFrame(
                                    dir: "arrive",
                                    title: "已抵達",
                                    dist: "",
                                    road: "台北車站",
                                    sum: "",
                                    vib: 2
                                )
                            } label: {
                                Label("推送：已抵達目的地", systemImage: "flag.checkered")
                            }

                            Button(role: .destructive) {
                                ble.sendNavigationStop()
                            } label: {
                                Label("推送：結束導航", systemImage: "stop.circle")
                            }
                        }

                        Section("6. 階段 C：手環迷你街道地圖測試") {
                            HStack {
                                Text("手環目前畫面")
                                Spacer()
                                Text(ble.bandViewMode == "map" ? "街道地圖模式" : "滿版大箭頭模式")
                                    .font(.caption.bold())
                                    .foregroundStyle(ble.bandViewMode == "map" ? .blue : .green)
                            }

                            if !ble.lastMapTransferStatus.isEmpty {
                                Text(ble.lastMapTransferStatus)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }

                            HStack {
                                Button("切至大箭頭") {
                                    ble.setBandViewMode("arrow")
                                }
                                .buttonStyle(.bordered)

                                Button("切至街道地圖") {
                                    ble.setBandViewMode("map")
                                }
                                .buttonStyle(.bordered)
                            }

                            Button {
                                sendSampleMap(style: .voyagerLight)
                            } label: {
                                Label(
                                    isRenderingTestMap ? "正在合成街道圖磚…" : "推送測試地圖（明亮街道）",
                                    systemImage: "map.fill"
                                )
                            }
                            .disabled(isRenderingTestMap || ble.isSendingMapImage)

                            Button {
                                sendSampleMap(style: .darkMatter)
                            } label: {
                                Label(
                                    isRenderingTestMap ? "正在合成街道圖磚…" : "推送測試地圖（深色 OLED）",
                                    systemImage: "moon.stars.fill"
                                )
                            }
                            .disabled(isRenderingTestMap || ble.isSendingMapImage)

                            if let preview = testMapPreview {
                                HStack(spacing: 12) {
                                    Image(uiImage: preview)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 88, height: 192)
                                        .clipShape(RoundedRectangle(cornerRadius: 16))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 16)
                                                .stroke(.secondary.opacity(0.3), lineWidth: 1)
                                        )
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text("手機端算圖預覽")
                                            .font(.subheadline.bold())
                                        Text(testMapInfo)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Text("點一下手環螢幕，即可在「大箭頭」與「街道地圖」之間即時切換。")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }
            }
            .navigationTitle("手環直連 (B/C)")
            .onAppear {
                loadSavedKey()
                ble.refreshCandidates()
            }
            .fileImporter(
                isPresented: $showingPicker,
                allowedContentTypes: [.folder, .item],
                allowsMultipleSelection: false
            ) { result in
                handleFilePick(result)
            }
        }
    }

    private var effectiveKeyHex: String {
        if let parsed = MiBandCrypto.parseAuthKey(authKeyInput) {
            return MiBandCrypto.hexString(parsed)
        }
        return AuthKeyStore.loadHex() ?? ""
    }

    private var stateColor: Color {
        switch ble.state {
        case .authenticated: return .green
        case .failed: return .red
        case .idle: return .secondary
        default: return .blue
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    private func loadSavedKey() {
        if let hex = AuthKeyStore.loadHex(), let data = MiBandCrypto.parseAuthKey(hex) {
            savedKeyMask = MiBandCrypto.redactedKey(data)
        } else {
            savedKeyMask = ""
        }
    }

    private func saveManualKey() {
        guard let data = MiBandCrypto.parseAuthKey(authKeyInput) else {
            importMessage = "格式不正確：請輸入 32 位十六進位 AuthKey"
            return
        }
        applyKey(MiBandCrypto.hexString(data), note: "AuthKey 已安全儲存至 Keychain")
    }

    private func applyKey(_ hex: String, note: String) {
        if AuthKeyStore.save(hex), let data = MiBandCrypto.parseAuthKey(hex) {
            savedKeyMask = MiBandCrypto.redactedKey(data)
            authKeyInput = ""
            importMessage = note
        } else {
            importMessage = "儲存金鑰失敗"
        }
    }

    private func handleFilePick(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let keys = MiFitnessKeyReader.extractKeys(from: url)
            extractedKeys = keys
            if keys.isEmpty {
                importMessage = "在選擇的路徑裡找不到 encryptKey，請確認是否選到 Mi Fitness 資料夾，或改用 AstroBox 取得後手動貼上。"
                DebugLog.shared.add("[BLE] 未在 \(url.lastPathComponent) 找到 AuthKey")
            } else if keys.count == 1 {
                applyKey(keys[0].authKeyHex, note: "已自動匯入 \(keys[0].name) 的 AuthKey！")
                DebugLog.shared.add("[BLE] 已從 \(url.lastPathComponent) 自動匯入 1 組 AuthKey")
            } else {
                importMessage = "找到 \(keys.count) 組金鑰，請在下方點選要使用的手環。"
                DebugLog.shared.add("[BLE] 從 \(url.lastPathComponent) 找到 \(keys.count) 組 AuthKey")
            }
        case .failure(let error):
            importMessage = "開啟檔案失敗：\(error.localizedDescription)"
        }
    }

    private func connect(peripheralId: UUID?) {
        let key = effectiveKeyHex
        guard !key.isEmpty else {
            importMessage = "請先輸入或匯入 AuthKey"
            return
        }
        if !authKeyInput.isEmpty {
            _ = AuthKeyStore.save(key)
            loadSavedKey()
        }
        ble.connectAndProbe(authKeyHex: key, peripheralId: peripheralId)
    }

    private func sendSampleMap(style: BandMapStyle) {
        guard !isRenderingTestMap else { return }
        isRenderingTestMap = true
        testMapInfo = "正在下載圖磚並合成…"

        // 先送一筆模擬導航底部卡片資料，並通知手環切換到地圖模式
        ble.sendNavigationFrame(
            dir: "right",
            title: "右轉",
            dist: "50m",
            road: "忠孝西路一段",
            sum: "剩 320m · 4分",
            vib: 0,
            keepOn: false,
            preferredView: "map"
        )

        Task { @MainActor in
            let input = BandMapRenderer.shared.makeSampleInput(center: nil, style: style)
            let output = await BandMapRenderer.shared.render(input: input)
            isRenderingTestMap = false

            guard let output else {
                testMapInfo = "地圖合成失敗"
                return
            }

            testMapPreview = output.previewImage
            let kb = String(format: "%.1f", Double(output.jpegData.count) / 1024.0)
            testMapInfo = "圖磚 \(output.tilesLoaded)/\(output.totalTiles) · JPEG \(kb) KB"
            ble.sendMapImage(output.jpegData, ext: "jpg", autoSwitchToMap: true)
        }
    }
}
