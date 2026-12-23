import MapKit
import SwiftUI

struct RootView: View {
    var body: some View {
        TabView {
            NavigationTab().tabItem { Label("導航", systemImage: "figure.walk") }
            BandTab().tabItem { Label("手環", systemImage: "applewatch.radiowaves.left.and.right") }
            SettingsTab().tabItem { Label("設定", systemImage: "gearshape") }
            DebugTab().tabItem { Label("除錯", systemImage: "ladybug") }
        }
        .tint(.blue)
        .onAppear { NotificationManager.shared.requestPermission() }
    }
}

struct NavigationTab: View {
    @StateObject private var model = NavigationModel()
    @ObservedObject private var ble = MiBandBLEClient.shared
    @ObservedObject private var favorites = FavoritePlacesStore.shared
    @AppStorage("deliveryMode") private var deliveryModeRaw = NavigationDeliveryMode.bandDirect.rawValue
    @State private var query = ""
    @State private var selectedQuery = ""
    @State private var showingAddFavorite = false
    @State private var favoriteLabelInput = ""
    @State private var favoriteSymbol = "mappin.circle.fill"
    @FocusState private var searchFocused: Bool

    var body: some View {
        NavigationStack {
            Group {
                if model.isNavigating {
                    activeView
                } else {
                    planningView
                }
            }
            .navigationTitle("步行導航")
            .navigationBarTitleDisplayMode(.inline)
            .alert(
                "導航訊息",
                isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })
            ) {
                Button("好", role: .cancel) { model.message = nil }
            } message: {
                Text(model.message ?? "")
            }
            .sheet(isPresented: $showingAddFavorite) {
                addFavoriteSheet
                    .presentationDetents([.medium])
            }
        }
        .onAppear { model.requestLocationPermission() }
    }

    private var addFavoriteSheet: some View {
        NavigationStack {
            Form {
                Section("快速標籤") {
                    HStack(spacing: 10) {
                        presetChip(title: "家", symbol: "house.fill")
                        presetChip(title: "公司", symbol: "briefcase.fill")
                        presetChip(title: "常用", symbol: "mappin.circle.fill")
                    }
                    .padding(.vertical, 4)
                }
                Section("顯示名稱") {
                    TextField("例如：家、公司、健身房", text: $favoriteLabelInput)
                }
                if let dest = model.destination {
                    Section("地點") {
                        Text(dest.name ?? "已選地點")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("加入常用地點")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showingAddFavorite = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("儲存") {
                        if let dest = model.destination {
                            favorites.add(label: favoriteLabelInput, mapItem: dest, symbol: favoriteSymbol)
                        }
                        showingAddFavorite = false
                    }
                    .disabled(model.destination == nil)
                }
            }
        }
    }

    private func presetChip(title: String, symbol: String) -> some View {
        Button {
            favoriteLabelInput = title
            favoriteSymbol = symbol
        } label: {
            Label(title, systemImage: symbol)
                .font(.subheadline)
        }
        .buttonStyle(.bordered)
        .tint(favoriteSymbol == symbol && favoriteLabelInput == title ? .blue : .secondary)
    }

    private var planningView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: hasLocationPermission ? "location.fill" : "location.slash")
                    Text(locationStatus)
                    Spacer()
                    if model.authorization == .notDetermined {
                        Button("允許定位") { model.requestLocationPermission() }
                    }
                }
                .font(.subheadline)

                HStack(spacing: 8) {
                    TextField("搜尋目的地", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .focused($searchFocused)
                        .onChange(of: query) { _, value in
                            if model.destination != nil && value != selectedQuery {
                                model.clearDestination()
                            }
                            model.search.search(value)
                        }
                    if !query.isEmpty {
                        Button {
                            query = ""
                            selectedQuery = ""
                            model.clearDestination()
                            model.search.search("")
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityLabel("清除目的地")
                    }
                }

                if !favorites.places.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("常用地點（長按可刪除）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(favorites.places) { place in
                                    Button {
                                        selectedQuery = place.label
                                        query = place.label
                                        searchFocused = false
                                        model.selectFavorite(place)
                                    } label: {
                                        Label(place.label, systemImage: place.symbol)
                                            .font(.subheadline.weight(.medium))
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 7)
                                            .background(.blue.opacity(0.12), in: Capsule())
                                    }
                                    .contextMenu {
                                        Button(role: .destructive) {
                                            favorites.remove(id: place.id)
                                        } label: {
                                            Label("刪除「\(place.label)」", systemImage: "trash")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                if !query.isEmpty && model.destination == nil {
                    ForEach(Array(model.search.results.enumerated()), id: \.offset) { item in
                        let result = item.element
                        Button {
                            selectedQuery = result.title
                            query = result.title
                            searchFocused = false
                            model.resolve(result)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(result.title).foregroundStyle(.primary)
                                if !result.subtitle.isEmpty {
                                    Text(result.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 5)
                        }
                    }
                }

                if let destination = model.destination {
                    HStack {
                        Label(destination.name ?? "目的地", systemImage: "mappin.and.ellipse")
                            .font(.headline)
                        Spacer()
                        let saved = favorites.isSaved(coordinate: destination.placemark.coordinate)
                        Button {
                            favoriteLabelInput = destination.name ?? ""
                            favoriteSymbol = "mappin.circle.fill"
                            showingAddFavorite = true
                        } label: {
                            Label(saved ? "已收藏" : "加入常用", systemImage: saved ? "star.fill" : "star")
                                .font(.caption.bold())
                        }
                        .buttonStyle(.bordered)
                        .tint(saved ? .orange : .blue)
                    }
                }

                if let route = model.route {
                    Map(initialPosition: .rect(route.polyline.boundingMapRect)) {
                        MapPolyline(route.polyline).stroke(.blue, lineWidth: 6)
                    }
                    .id(model.routeID)
                    .frame(height: 240)
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                    HStack {
                        Label(distanceText(route.distance), systemImage: "figure.walk")
                        Spacer()
                        Label(timeText(route.expectedTravelTime), systemImage: "clock")
                    }
                    .font(.subheadline)

                    Text("路線步驟").font(.headline)
                    ForEach(Array(route.steps.enumerated()), id: \.offset) { item in
                        let index = item.offset
                        let step = item.element
                        if !step.instructions.isEmpty {
                            HStack(alignment: .top, spacing: 10) {
                                Text("\(index + 1)")
                                    .font(.caption.bold())
                                    .frame(width: 24, height: 24)
                                    .background(.blue.opacity(0.12), in: Circle())
                                VStack(alignment: .leading) {
                                    Text(step.instructions)
                                    Text(distanceText(step.distance))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 3)
                        }
                    }

                    Button { model.begin() } label: {
                        Label("開始導航", systemImage: "location.north.fill")
                            .frame(maxWidth: .infinity)
                            .padding()
                    }
                    .buttonStyle(.borderedProminent)
                }

                if model.route == nil {
                    Text("搜尋並選擇目的地，即可預覽步行路線。開始導航後將手機鎖屏放口袋，接近轉彎時會透過通知推送到手環。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
        }
    }

    private var activeView: some View {
        VStack(spacing: 20) {
            bandStatusBar
                .padding(.horizontal)
            Spacer()
            Image(systemName: maneuverSymbol)
                .font(.system(size: 50))
                .foregroundStyle(.blue)
            Text(model.nextInstruction)
                .font(.largeTitle.bold())
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.65)
                .padding(.horizontal)
            Text(distanceText(model.distanceToManeuver))
                .font(.system(size: 40, weight: .semibold, design: .rounded))
            Text("到下一個路口")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Divider().padding(.horizontal)
            HStack {
                VStack {
                    Text(distanceText(model.remainingDistance)).font(.title2.bold())
                    Text("剩餘距離").font(.caption)
                }
                Spacer()
                VStack {
                    Text(timeText(model.eta)).font(.title2.bold())
                    Text("預估時間").font(.caption)
                }
            }
            .padding(.horizontal, 32)
            Spacer()
            Button(role: .destructive) { model.stop() } label: {
                Label("停止導航", systemImage: "stop.fill")
                    .frame(maxWidth: .infinity)
                    .padding()
            }
            .buttonStyle(.borderedProminent)
            .padding()
        }
        .padding(.top)
    }

    private var bandStatusBar: some View {
        let mode = NavigationDeliveryMode(rawValue: deliveryModeRaw) ?? .bandDirect
        return HStack(spacing: 8) {
            if mode == .notificationOnly {
                Image(systemName: "bell.badge.fill").foregroundStyle(.blue)
                Text("A 級模式：系統通知轉發")
                    .font(.caption.bold())
                Spacer()
            } else if ble.isReadyForBandNavigation {
                Image(systemName: ble.bandViewMode == "map" ? "map.fill" : "applewatch.radiowaves.left.and.right")
                    .foregroundStyle(.green)
                Text(ble.bandViewMode == "map" ? "手環直連（街道地圖）" : "手環直連（大箭頭）")
                    .font(.caption.bold())
                Spacer()
                Button(ble.bandViewMode == "map" ? "切箭頭" : "切地圖") {
                    let target = ble.bandViewMode == "map" ? "arrow" : "map"
                    ble.setBandViewMode(target)
                    if target == "map" {
                        model.triggerImmediateMapPush()
                    }
                }
                .font(.caption.bold())
                .buttonStyle(.bordered)
                Button("喚醒") {
                    ble.launchBandNavApp()
                }
                .font(.caption.bold())
                .buttonStyle(.bordered)
            } else {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("手環連線中（暫用通知保底）")
                    .font(.caption.bold())
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    private var hasLocationPermission: Bool {
        model.authorization == .authorizedAlways || model.authorization == .authorizedWhenInUse
    }

    private var locationStatus: String {
        switch model.authorization {
        case .authorizedAlways: return "定位權限：永遠允許"
        case .authorizedWhenInUse: return "定位權限：使用 App 期間"
        case .denied: return "定位權限已拒絕，請至設定開啟"
        case .restricted: return "定位權限受限制"
        default: return "尚未取得定位權限"
        }
    }

    private var maneuverSymbol: String {
        if model.nextInstruction.contains("到達") || model.nextInstruction.contains("抵達") || model.nextInstruction.contains("目的地") {
            return "flag.checkered"
        }
        if model.nextInstruction.contains("迴轉") || model.nextInstruction.contains("掉頭") {
            return "arrow.uturn.left"
        }
        if model.nextInstruction.contains("左") {
            return "arrow.turn.up.left"
        }
        if model.nextInstruction.contains("右") {
            return "arrow.turn.up.right"
        }
        return "arrow.up"
    }
}

struct SettingsTab: View {
    @AppStorage("deliveryMode") private var deliveryModeRaw = NavigationDeliveryMode.bandDirect.rawValue
    @AppStorage("bandAutoLaunch") private var bandAutoLaunch = true
    @AppStorage("bandKeepScreenOn") private var bandKeepScreenOn = false
    @AppStorage("bandMiniMapEnabled") private var bandMiniMapEnabled = true
    @AppStorage("bandDefaultViewMode") private var bandDefaultViewMode = "arrow"
    @AppStorage("bandMapStyle") private var bandMapStyleRaw = BandMapStyle.voyagerLight.rawValue
    @AppStorage("includeRoadName") private var includeRoadName = true
    @AppStorage("voiceAnnouncements") private var voiceAnnouncements = false
    @AppStorage("remind100") private var remind100 = true
    @AppStorage("remind50") private var remind50 = true
    @AppStorage("remindTurn") private var remindTurn = true

    var body: some View {
        NavigationStack {
            Form {
                Section("手環顯示模式（B 級完全版）") {
                    Picker("導航輸出模式", selection: $deliveryModeRaw) {
                        ForEach(NavigationDeliveryMode.allCases) { mode in
                            Text(mode.label).tag(mode.rawValue)
                        }
                    }
                    Toggle("開始導航自動喚醒手環頁", isOn: $bandAutoLaunch)
                    Toggle("導航期間手環螢幕常亮", isOn: $bandKeepScreenOn)
                }
                Section("階段 C：手環迷你街道地圖") {
                    Toggle("啟用手環迷你地圖", isOn: $bandMiniMapEnabled)
                    if bandMiniMapEnabled {
                        Picker("導航預設畫面", selection: $bandDefaultViewMode) {
                            Text("滿版大箭頭（最省電）").tag("arrow")
                            Text("街道迷你地圖（類 Google／Apple 地圖）").tag("map")
                        }
                        Picker("地圖色彩樣式", selection: $bandMapStyleRaw) {
                            ForEach(BandMapStyle.allCases) { style in
                                Text(style.label).tag(style.rawValue)
                            }
                        }
                    }
                }
                Section("顯示與播報內容") {
                    Toggle("包含道路名稱／完整指示", isOn: $includeRoadName)
                    Toggle("語音播報（繁體中文）", isOn: $voiceAnnouncements)
                }
                Section("震動／提醒距離") {
                    Toggle("100 公尺前（短震）", isOn: $remind100)
                    Toggle("50 公尺前（短震）", isOn: $remind50)
                    Toggle("轉彎時 12 公尺內（長震）", isOn: $remindTurn)
                }
                Section {
                    Text("導航期間輕點手環螢幕即可在「滿版大箭頭」與「街道迷你地圖」間即時切換。停在大箭頭模式時不會下載或傳送地圖圖磚以節省電量；地圖採純 CPU 合成，手機鎖屏放口袋也能持續更新。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("設定")
        }
    }
}

struct DebugTab: View {
    @StateObject private var log = DebugLog.shared

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    Text("提示：ANCS 通常在手機鎖屏時才轉發到手環。按下「5秒後」系列測試鈕後，請立刻按電源鍵鎖定螢幕。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 4)

                    HStack {
                        debugButton("5秒後單則") {
                            NotificationManager.shared.schedule(title: "→ 右轉 50m", body: "", after: 5, label: "debug-single")
                            DebugLog.shared.add("已排程測試：5秒後單則（→ 右轉 50m）")
                        }
                        debugButton("5秒後長字") {
                            NotificationManager.shared.schedule(
                                title: "→ 右轉 50m",
                                body: "前方中山北路三段，請於路口右轉並繼續直行",
                                after: 5,
                                label: "debug-long"
                            )
                            DebugLog.shared.add("已排程測試：5秒後長字截斷")
                        }
                    }

                    HStack {
                        debugButton("連發2則 (5s/12s)") {
                            NotificationManager.shared.schedule(title: "→ 右轉 50m", body: "第 1 則測試", after: 5, label: "debug-pair-1")
                            NotificationManager.shared.schedule(title: "→ 現在右轉", body: "第 2 則測試", after: 12, label: "debug-pair-2")
                            DebugLog.shared.add("已排程測試：連發2則（5秒／12秒）")
                        }
                        debugButton("極短間隔 (5s/8s)") {
                            NotificationManager.shared.schedule(title: "← 左轉 50m", body: "極短第 1 則", after: 5, label: "debug-burst-1")
                            NotificationManager.shared.schedule(title: "← 現在左轉", body: "極短第 2 則", after: 8, label: "debug-burst-2")
                            DebugLog.shared.add("已排程測試：極短間隔2則（5秒／8秒）")
                        }
                    }

                    HStack {
                        debugButton("立即發通知") {
                            NotificationManager.shared.sendNow(title: "測試通知", body: "手環導航即時測試")
                            DebugLog.shared.add("已發送測試：立即發通知")
                        }
                        Button(role: .destructive) {
                            log.clear()
                        } label: {
                            Text("清除紀錄").frame(maxWidth: .infinity).padding(8)
                        }
                        .buttonStyle(.bordered)
                    }

                    ShareLink(
                        item: log.exportText,
                        subject: Text("BandNav 除錯記錄"),
                        preview: SharePreview("BandNav-log.txt")
                    ) {
                        Label("匯出除錯記錄（共 \(log.entries.count) 筆）", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                            .padding(9)
                    }
                    .buttonStyle(.bordered)

                    ForEach(Array(log.entries.reversed().enumerated()), id: \.offset) { item in
                        Text(item.element)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                .padding()
            }
            .navigationTitle("除錯")
        }
    }

    private func debugButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .frame(maxWidth: .infinity)
            .padding(8)
            .buttonStyle(.bordered)
    }
}

private func distanceText(_ meters: CLLocationDistance) -> String {
    meters >= 1000 ? String(format: "%.1f 公里", meters / 1000) : "\(Int(meters.rounded())) 公尺"
}

private func timeText(_ seconds: TimeInterval) -> String {
    let minutes = max(0, Int(seconds / 60))
    return minutes < 60 ? "約 \(minutes) 分鐘" : "約 \(minutes / 60) 小時 \(minutes % 60) 分鐘"
}
