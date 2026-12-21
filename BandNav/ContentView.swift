import MapKit
import SwiftUI

struct RootView: View {
    var body: some View {
        TabView {
            NavigationTab().tabItem { Label("導航", systemImage: "figure.walk") }
            SettingsTab().tabItem { Label("設定", systemImage: "gearshape") }
            DebugTab().tabItem { Label("除錯", systemImage: "ladybug") }
        }
        .tint(.blue)
        .onAppear { NotificationManager.shared.requestPermission() }
    }
}

struct NavigationTab: View {
    @StateObject private var model = NavigationModel()
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        NavigationStack {
            Group {
                if model.isNavigating { activeView }
                else { planningView }
            }
            .navigationTitle("步行導航")
            .navigationBarTitleDisplayMode(.inline)
            .alert("導航訊息", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
                Button("好", role: .cancel) { model.message = nil }
            } message: { Text(model.message ?? "") }
        }
        .onAppear { model.requestLocationPermission() }
    }

    private var planningView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: model.authorization == .authorizedAlways || model.authorization == .authorizedWhenInUse ? "location.fill" : "location.slash")
                    Text(locationStatus)
                    Spacer()
                    if model.authorization == .notDetermined { Button("允許定位") { model.requestLocationPermission() } }
                }.font(.subheadline)
                TextField("搜尋目的地", text: $query)
                    .textFieldStyle(.roundedBorder).focused($searchFocused)
                    .onChange(of: query) { _, value in model.search.search(value) }
                if !query.isEmpty && model.destination == nil {
                    ForEach(Array(model.search.results.enumerated()), id: \.offset) { item in
                        let result = item.element
                        Button { query = result.title; searchFocused = false; model.resolve(result) } label: {
                            VStack(alignment: .leading, spacing: 3) { Text(result.title).foregroundStyle(.primary); if !result.subtitle.isEmpty { Text(result.subtitle).font(.caption).foregroundStyle(.secondary) } }
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5)
                        }
                    }
                }
                if let destination = model.destination { Label(destination.name ?? "目的地", systemImage: "mappin.and.ellipse").font(.headline) }
                if let route = model.route {
                    Map(initialPosition: .rect(route.polyline.boundingMapRect)) { MapPolyline(route.polyline).stroke(.blue, lineWidth: 6) }
                        .frame(height: 240).clipShape(RoundedRectangle(cornerRadius: 12))
                    HStack { Label(distanceText(route.distance), systemImage: "figure.walk"); Spacer(); Label(timeText(route.expectedTravelTime), systemImage: "clock") }.font(.subheadline)
                    Text("路線步驟").font(.headline)
                    ForEach(Array(route.steps.enumerated()), id: \.offset) { item in
                        let index = item.offset
                        let step = item.element
                        if !step.instructions.isEmpty {
                            HStack(alignment: .top, spacing: 10) {
                                Text("\(index + 1)").font(.caption.bold()).frame(width: 24, height: 24).background(.blue.opacity(0.12), in: Circle())
                                VStack(alignment: .leading) { Text(step.instructions); Text(distanceText(step.distance)).font(.caption).foregroundStyle(.secondary) }
                            }.padding(.vertical, 3)
                        }
                    }
                    Button { model.begin() } label: { Label("開始導航", systemImage: "location.north.fill").frame(maxWidth: .infinity).padding() }
                        .buttonStyle(.borderedProminent)
                }
                if model.route == nil { Text("搜尋並選擇目的地，即可預覽步行路線。請在熟悉的步行路線上測試。此功能使用 Apple 地圖路線資料。").font(.footnote).foregroundStyle(.secondary) }
            }.padding()
        }
    }

    private var activeView: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: maneuverSymbol).font(.system(size: 50)).foregroundStyle(.blue)
            Text(model.nextInstruction).font(.largeTitle.bold()).multilineTextAlignment(.center).minimumScaleFactor(0.65)
            Text(distanceText(model.distanceToManeuver)).font(.system(size: 40, weight: .semibold, design: .rounded))
            Text("到下一個路口").font(.subheadline).foregroundStyle(.secondary)
            Divider().padding(.horizontal)
            HStack { VStack { Text(distanceText(model.remainingDistance)).font(.title2.bold()); Text("剩餘距離").font(.caption) }; Spacer(); VStack { Text(timeText(model.eta)).font(.title2.bold()); Text("預估時間").font(.caption) } }.padding(.horizontal, 32)
            Spacer()
            Button(role: .destructive) { model.stop() } label: { Label("停止導航", systemImage: "stop.fill").frame(maxWidth: .infinity).padding() }.buttonStyle(.borderedProminent).padding()
        }.padding(.top)
    }

    private var locationStatus: String {
        switch model.authorization { case .authorizedAlways: return "定位權限：永遠允許"; case .authorizedWhenInUse: return "定位權限：使用 App 期間"; case .denied: return "定位權限已拒絕，請至設定開啟"; case .restricted: return "定位權限受限制"; default: return "尚未取得定位權限" }
    }
    private var maneuverSymbol: String { model.nextInstruction.contains("左") ? "arrow.turn.up.left" : model.nextInstruction.contains("右") ? "arrow.turn.up.right" : "arrow.up" }
}

struct SettingsTab: View {
    @AppStorage("includeRoadName") private var includeRoadName = true
    @AppStorage("voiceAnnouncements") private var voiceAnnouncements = false
    @AppStorage("remind100") private var remind100 = true
    @AppStorage("remind50") private var remind50 = true
    @AppStorage("remindTurn") private var remindTurn = true
    var body: some View {
        NavigationStack {
            Form {
                Section("通知內容") { Toggle("通知內包含道路名稱／指示", isOn: $includeRoadName); Toggle("語音播報（繁體中文）", isOn: $voiceAnnouncements) }
                Section("提醒距離") { Toggle("100 公尺前", isOn: $remind100); Toggle("50 公尺前", isOn: $remind50); Toggle("轉彎時（12 公尺內）", isOn: $remindTurn) }
                Section { Text("提醒會透過 iPhone 通知送至已連線的手環。手環顯示內容長度依裝置而異。") .font(.footnote).foregroundStyle(.secondary) }
            }.navigationTitle("設定")
        }
    }
}

struct DebugTab: View {
    @StateObject private var log = DebugLog.shared
    var body: some View {
        NavigationStack {
            ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        HStack { debugButton("立即發通知") { NotificationManager.shared.sendNow(title: "測試通知", body: "手環導航測試") }; debugButton("5秒後") { NotificationManager.shared.schedule(title: "延遲通知", body: "五秒後送達", after: 5, label: "debug") } }
                        HStack { debugButton("連發2則") { NotificationManager.shared.sendNow(title: "第一則通知", body: "第一則測試"); NotificationManager.shared.schedule(title: "第二則通知", body: "第二則測試", after: 10, label: "debug-two") }; debugButton("長文字截斷") { NotificationManager.shared.sendNow(title: "右轉 50m", body: "前方中山北路三段，請於路口右轉並繼續直行") } }
                        ShareLink(item: log.exportText, subject: Text("BandNav 除錯記錄"), preview: SharePreview("BandNav-log.txt")) { Label("匯出除錯記錄", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity).padding(9) }.buttonStyle(.bordered)
                        ForEach(Array(log.entries.reversed().enumerated()), id: \.offset) { item in Text(item.element).font(.system(size: 11, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                    }.padding()
            }.navigationTitle("除錯")
        }
    }
    private func debugButton(_ title: String, action: @escaping () -> Void) -> some View { Button(title, action: action).frame(maxWidth: .infinity).padding(8).buttonStyle(.bordered) }
}

private func distanceText(_ meters: CLLocationDistance) -> String { meters >= 1000 ? String(format: "%.1f 公里", meters / 1000) : "\(Int(meters.rounded())) 公尺" }
private func timeText(_ seconds: TimeInterval) -> String { let minutes = max(0, Int(seconds / 60)); return minutes < 60 ? "約 \(minutes) 分鐘" : "約 \(minutes / 60) 小時 \(minutes % 60) 分鐘" }
