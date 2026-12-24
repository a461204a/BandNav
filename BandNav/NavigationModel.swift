import AVFoundation
import Combine
import CoreLocation
import MapKit

final class PlaceSearch: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var results: [MKLocalSearchCompletion] = []
    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func configure(region: MKCoordinateRegion?) {
        if let region {
            completer.region = region
        }
    }

    func search(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            results = []
            return
        }
        completer.queryFragment = trimmed
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        DispatchQueue.main.async {
            self.results = completer.results
        }
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        DispatchQueue.main.async {
            self.results = []
        }
    }
}

enum NavigationDeliveryMode: String, CaseIterable, Identifiable {
    case bandDirect
    case notificationOnly
    case both

    var id: String { rawValue }
    var label: String {
        switch self {
        case .bandDirect: return "B 級：藍牙大箭頭（主力）"
        case .notificationOnly: return "A 級：系統通知"
        case .both: return "雙模式：大箭頭＋通知"
        }
    }
}

@MainActor
final class NavigationModel: NSObject, ObservableObject, CLLocationManagerDelegate, AVSpeechSynthesizerDelegate {
    @Published var authorization: CLAuthorizationStatus = .notDetermined
    @Published var currentLocation: CLLocation?
    @Published var destination: MKMapItem?
    @Published var route: MKRoute?
    @Published var routeID = UUID()
    @Published var isNavigating = false
    @Published var nextInstruction = "請先規劃步行路線"
    @Published var distanceToManeuver: CLLocationDistance = 0
    @Published var remainingDistance: CLLocationDistance = 0
    @Published var eta: TimeInterval = 0
    @Published var message: String?

    let search = PlaceSearch()

    private let manager = CLLocationManager()
    private var backgroundSession: CLBackgroundActivitySession?
    private var engine = RouteFollowingEngine()
    private var lastUpdateDate: Date?
    private var lastProgress: CLLocationDistance = 0
    private var hasValidProgress = false
    private var offRouteCount = 0
    private var lastReroute: Date = .distantPast
    private var fired: Set<String> = []
    private let speech = AVSpeechSynthesizer()
    private let maxAcceptableAccuracy: CLLocationAccuracy = 30

    private var lastBandManeuverIndex: Int?
    private var lastBandMeters: Int?
    private var lastBandPushDate: Date = .distantPast

    private var lastMapRenderDate: Date = .distantPast
    private var lastMapCoordinate: CLLocationCoordinate2D?
    private var lastMapHeading: CLLocationDirection?
    private var mapRenderTask: Task<Void, Never>?

    private let thresholds: [(tag: String, distance: CLLocationDistance, key: String)] = [
        ("turn", 12, "remindTurn"),
        ("50", 50, "remind50"),
        ("100", 100, "remind100")
    ]

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = 5
        manager.activityType = .fitness
        authorization = manager.authorizationStatus
        speech.delegate = self

        MiBandBLEClient.shared.onBandViewModeChanged = { [weak self] mode in
            guard let self, mode == "map", self.isNavigating else { return }
            self.triggerImmediateMapPush()
        }
        MiBandBLEClient.shared.onNavigationReady = { [weak self] in
            guard let self, self.isNavigating, MiBandBLEClient.shared.bandViewMode == "map" else { return }
            self.triggerImmediateMapPush()
        }
    }

    func requestLocationPermission() {
        if authorization == .notDetermined {
            manager.requestWhenInUseAuthorization()
        } else if authorization == .authorizedAlways || authorization == .authorizedWhenInUse {
            manager.requestLocation()
        }
    }

    func clearDestination() {
        destination = nil
        route = nil
        routeID = UUID()
        nextInstruction = "請先規劃步行路線"
        distanceToManeuver = 0
        remainingDistance = 0
        eta = 0
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorization = manager.authorizationStatus
        if authorization == .authorizedAlways || authorization == .authorizedWhenInUse {
            manager.requestLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if let clError = error as? CLError, clError.code == .denied || clError.code == .locationUnknown {
            DebugLog.shared.add("定位暫時失敗（不提示）：\(error.localizedDescription)")
            return
        }
        message = "定位錯誤：\(error.localizedDescription)"
        DebugLog.shared.add("定位錯誤：\(error.localizedDescription)")
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        currentLocation = location
        search.configure(region: MKCoordinateRegion(center: location.coordinate, latitudinalMeters: 20_000, longitudinalMeters: 20_000))

        let elapsed = lastUpdateDate.map { Date().timeIntervalSince($0) } ?? 0
        lastUpdateDate = Date()

        guard isNavigating, let route else {
            DebugLog.shared.add(
                String(
                    format: "位置 %.5f, %.5f accuracy %.1fm dt %.1fs（未導航）",
                    location.coordinate.latitude,
                    location.coordinate.longitude,
                    location.horizontalAccuracy,
                    elapsed
                )
            )
            return
        }

        let accuracyValid = location.horizontalAccuracy >= 0 && location.horizontalAccuracy <= maxAcceptableAccuracy
        let progress = engine.progress(
            for: location.coordinate,
            hintDistance: hasValidProgress ? lastProgress : nil
        )
        let next = engine.nextManeuver(after: progress.distanceAlongRoute)
        remainingDistance = max(0, engine.totalDistance - progress.distanceAlongRoute)
        distanceToManeuver = next.map { max(0, $0.distanceAlongRoute - progress.distanceAlongRoute) } ?? remainingDistance
        nextInstruction = next?.instruction ?? "即將抵達目的地"
        eta = route.expectedTravelTime * (engine.totalDistance > 0 ? remainingDistance / engine.totalDistance : 0)

        DebugLog.shared.add(
            String(
                format: "位置 %.5f, %.5f accuracy %.1fm dt %.1fs progress %.1fm maneuver %.1fm cross %.1fm%@",
                location.coordinate.latitude,
                location.coordinate.longitude,
                location.horizontalAccuracy,
                elapsed,
                progress.distanceAlongRoute,
                distanceToManeuver,
                progress.crossTrackDistance,
                accuracyValid ? "" : "（精度不足略過）"
            )
        )

        guard accuracyValid else { return }

        lastProgress = progress.distanceAlongRoute
        hasValidProgress = true

        let directDistanceToDest: CLLocationDistance = destination.map { item in
            let coord = item.placemark.coordinate
            return location.distance(from: CLLocation(latitude: coord.latitude, longitude: coord.longitude))
        } ?? .greatestFiniteMagnitude

        if remainingDistance <= 20 || directDistanceToDest <= 20 {
            arrive()
            return
        }

        if progress.crossTrackDistance > 30 {
            offRouteCount += 1
        } else {
            offRouteCount = 0
        }

        if offRouteCount >= 3, Date().timeIntervalSince(lastReroute) >= 20 {
            reroute(from: location)
            return
        }

        guard let next else { return }
        let alertResult = evaluateAlerts(for: next, distance: distanceToManeuver)
        if currentDeliveryMode != .notificationOnly {
            pushLiveBandFrameIfNeeded(
                for: next,
                distance: distanceToManeuver,
                alertVib: alertResult.vib,
                isTurn: alertResult.isTurn,
                force: alertResult.triggered
            )
            pushMapSnapshotIfNeeded(
                location: location,
                progress: progress.distanceAlongRoute,
                next: next,
                force: false
            )
        }
    }

    func resolve(_ completion: MKLocalSearchCompletion) {
        message = nil
        MKLocalSearch(request: MKLocalSearch.Request(completion: completion)).start { [weak self] response, error in
            Task { @MainActor in
                guard let self else { return }
                if let item = response?.mapItems.first {
                    self.destination = item
                    self.planRoute()
                } else {
                    self.message = error?.localizedDescription ?? "找不到這個地點"
                }
            }
        }
    }

    func selectFavorite(_ place: FavoritePlace) {
        message = nil
        destination = place.toMapItem()
        planRoute()
    }

    func planRoute() {
        guard let currentLocation, let destination else {
            message = "請先允許定位並選擇目的地"
            return
        }
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: currentLocation.coordinate))
        request.destination = destination
        request.transportType = .walking

        MKDirections(request: request).calculate { [weak self] response, error in
            Task { @MainActor in
                guard let self else { return }
                guard let route = response?.routes.first else {
                    self.message = error?.localizedDescription ?? "Apple 地圖找不到步行路線"
                    DebugLog.shared.add("路線錯誤：\(self.message ?? "無路線")")
                    return
                }
                self.install(route)
            }
        }
    }

    func begin() {
        guard route != nil else { return }
        fired.removeAll()
        offRouteCount = 0
        lastProgress = 0
        hasValidProgress = false
        resetBandPushThrottle()

        var initialProgress: CLLocationDistance = 0
        if let location = currentLocation {
            let currentProgress = engine.progress(for: location.coordinate).distanceAlongRoute
            initialProgress = currentProgress
            lastProgress = currentProgress
            hasValidProgress = true
            markAlreadyPassedThresholds(at: currentProgress)
        }

        isNavigating = true
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = 5
        manager.activityType = .fitness
        manager.allowsBackgroundLocationUpdates = true
        manager.pausesLocationUpdatesAutomatically = false
        manager.showsBackgroundLocationIndicator = true
        backgroundSession?.invalidate()
        backgroundSession = CLBackgroundActivitySession()
        manager.startUpdatingLocation()
        NotificationManager.shared.requestPermission()

        if currentDeliveryMode != .notificationOnly {
            let firstManeuver = engine.nextManeuver(after: initialProgress)
            let initialDist = firstManeuver.map { max(0, $0.distanceAlongRoute - initialProgress) } ?? remainingDistance
            let initialPayload = makeBandPayload(
                for: firstManeuver,
                distance: initialDist,
                isTurn: initialDist <= 12,
                vib: 0
            )
            lastBandManeuverIndex = firstManeuver?.index
            lastBandMeters = Int(max(0, initialDist).rounded())
            lastBandPushDate = Date()
            MiBandBLEClient.shared.bandViewMode = (bandMiniMapEnabled && bandDefaultViewMode == "map") ? "map" : "arrow"
            MiBandBLEClient.shared.startNavigationSession(
                autoLaunch: bandAutoLaunchEnabled,
                initialPayload: initialPayload
            )
        }

        DebugLog.shared.add("開始步行導航（模式：\(currentDeliveryMode.label)）")
    }

    func stop(sendBandStop: Bool = true) {
        isNavigating = false
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        manager.showsBackgroundLocationIndicator = false
        backgroundSession?.invalidate()
        backgroundSession = nil
        speech.stopSpeaking(at: .immediate)
        resetBandPushThrottle()
        if currentDeliveryMode != .notificationOnly {
            MiBandBLEClient.shared.endNavigationSession(sendStop: sendBandStop)
        }
        DebugLog.shared.add("停止導航")
    }

    func triggerImmediateMapPush() {
        guard isNavigating, currentDeliveryMode != .notificationOnly, bandMiniMapEnabled else { return }
        let coord: CLLocationCoordinate2D
        let location: CLLocation
        if let currentLocation {
            coord = currentLocation.coordinate
            location = currentLocation
        } else if let first = engine.coordinates.first {
            coord = first
            location = CLLocation(latitude: first.latitude, longitude: first.longitude)
        } else {
            return
        }
        let prog = engine.progress(for: coord, hintDistance: hasValidProgress ? lastProgress : nil)
        let next = engine.nextManeuver(after: prog.distanceAlongRoute)
        pushMapSnapshotIfNeeded(location: location, progress: prog.distanceAlongRoute, next: next, force: true)
    }

    private func pushMapSnapshotIfNeeded(
        location: CLLocation,
        progress: CLLocationDistance,
        next: Maneuver?,
        force: Bool
    ) {
        guard isNavigating,
              currentDeliveryMode != .notificationOnly,
              bandMiniMapEnabled,
              MiBandBLEClient.shared.isReadyForBandNavigation,
              MiBandBLEClient.shared.bandViewMode == "map"
        else { return }

        let now = Date()
        let heading = resolvedHeading(for: location, progress: progress)

        if !force {
            guard !MiBandBLEClient.shared.isSendingMapImage else { return }
            guard now.timeIntervalSince(lastMapRenderDate) >= 4.5 else { return }

            let movedEnough: Bool
            if let prev = lastMapCoordinate {
                let prevLoc = CLLocation(latitude: prev.latitude, longitude: prev.longitude)
                movedEnough = location.distance(from: prevLoc) >= 8
            } else {
                movedEnough = true
            }

            let turnedEnough: Bool
            if let prevHeading = lastMapHeading {
                let diff = abs(heading - prevHeading).truncatingRemainder(dividingBy: 360)
                let shortest = diff > 180 ? 360 - diff : diff
                turnedEnough = shortest >= 25
            } else {
                turnedEnough = true
            }

            guard movedEnough || turnedEnough else { return }
        }

        lastMapRenderDate = now
        lastMapCoordinate = location.coordinate
        lastMapHeading = heading

        let input = BandMapRenderInput(
            userCoordinate: location.coordinate,
            headingDegrees: heading,
            routeCoordinates: engine.coordinates,
            walkedIndex: engine.walkedIndex(at: progress),
            nextManeuverCoordinate: next?.coordinate,
            destinationCoordinate: destination?.placemark.coordinate ?? engine.coordinates.last,
            style: bandMapStyle
        )

        mapRenderTask?.cancel()
        mapRenderTask = Task { @MainActor [weak self] in
            let output = await BandMapRenderer.shared.render(input: input)
            guard !Task.isCancelled,
                  let self,
                  self.isNavigating,
                  let output,
                  MiBandBLEClient.shared.isReadyForBandNavigation,
                  MiBandBLEClient.shared.bandViewMode == "map"
            else { return }

            MiBandBLEClient.shared.sendMapImage(output.jpegData, ext: "jpg", autoSwitchToMap: false)
        }
    }

    private func resolvedHeading(for location: CLLocation, progress: CLLocationDistance) -> CLLocationDirection {
        if let tangent = engine.routeBearing(at: progress, lookahead: 22) {
            return tangent
        }
        if location.course >= 0 && location.speed >= 0.6 {
            return location.course
        }
        return lastMapHeading ?? 0
    }

    private var currentDeliveryMode: NavigationDeliveryMode {
        let raw = UserDefaults.standard.string(forKey: "deliveryMode") ?? NavigationDeliveryMode.bandDirect.rawValue
        return NavigationDeliveryMode(rawValue: raw) ?? .bandDirect
    }

    private var bandAutoLaunchEnabled: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: "bandAutoLaunch") == nil || defaults.bool(forKey: "bandAutoLaunch")
    }

    private var bandKeepScreenOnEnabled: Bool {
        UserDefaults.standard.bool(forKey: "bandKeepScreenOn")
    }

    private var bandMiniMapEnabled: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: "bandMiniMapEnabled") == nil || defaults.bool(forKey: "bandMiniMapEnabled")
    }

    private var bandDefaultViewMode: String {
        UserDefaults.standard.string(forKey: "bandDefaultViewMode") ?? "arrow"
    }

    private var bandMapStyle: BandMapStyle {
        let raw = UserDefaults.standard.string(forKey: "bandMapStyle") ?? BandMapStyle.voyagerLight.rawValue
        return BandMapStyle(rawValue: raw) ?? .voyagerLight
    }

    private func shouldSendSystemNotification() -> Bool {
        switch currentDeliveryMode {
        case .notificationOnly, .both:
            return true
        case .bandDirect:
            return !MiBandBLEClient.shared.isReadyForBandNavigation
        }
    }

    private func resetBandPushThrottle() {
        lastBandManeuverIndex = nil
        lastBandMeters = nil
        lastBandPushDate = .distantPast
        lastMapRenderDate = .distantPast
        lastMapCoordinate = nil
        lastMapHeading = nil
        mapRenderTask?.cancel()
        mapRenderTask = nil
    }

    private func install(_ route: MKRoute) {
        self.route = route
        self.routeID = UUID()
        engine.load(route)
        message = nil
        remainingDistance = route.distance
        eta = route.expectedTravelTime
        let firstUpcoming = engine.nextManeuver(after: 0)
        nextInstruction = firstUpcoming?.instruction ?? "沿路前進"
        distanceToManeuver = firstUpcoming?.distanceAlongRoute ?? route.distance
    }

    private func markAlreadyPassedThresholds(at progress: CLLocationDistance) {
        guard let maneuver = engine.nextManeuver(after: progress) else { return }
        let remaining = maneuver.distanceAlongRoute - progress
        for item in thresholds where remaining < item.distance {
            fired.insert(markerKey(for: maneuver, tag: item.tag))
        }
    }

    private func evaluateAlerts(for next: Maneuver, distance: CLLocationDistance) -> (vib: Int, isTurn: Bool, triggered: Bool) {
        guard distance >= 0 else { return (0, false, false) }
        let settings = UserDefaults.standard

        // thresholds 已由近到遠排序（12m -> 50m -> 100m），單次定位最多只觸發一則最貼近的提醒
        for (idx, item) in thresholds.enumerated() {
            guard distance <= item.distance else { continue }

            let isEnabled = settings.object(forKey: item.key) == nil || settings.bool(forKey: item.key)
            let marker = markerKey(for: next, tag: item.tag)

            if isEnabled && fired.insert(marker).inserted {
                // 將更遠的門檻一併標記為已觸發，避免短路口或 GPS 回飄重複通知
                for farther in thresholds[idx...] {
                    fired.insert(markerKey(for: next, tag: farther.tag))
                }

                let isTurn = item.tag == "turn"
                let meters = Int(max(0, distance).rounded())
                let title = notificationTitle(for: next, isTurn: isTurn, meters: meters)
                let bodyOn = settings.object(forKey: "includeRoadName") == nil || settings.bool(forKey: "includeRoadName")
                let body = bodyOn ? next.instruction : ""

                if shouldSendSystemNotification() {
                    NotificationManager.shared.sendNow(title: title, body: body)
                }
                DebugLog.shared.add("提醒 \(title)\(body.isEmpty ? "" : " / \(body)")")

                if settings.bool(forKey: "voiceAnnouncements") {
                    let spoken = isTurn ? next.instruction : "\(meters)公尺後，\(next.instruction)"
                    speak(spoken)
                }
                return (isTurn ? 2 : 1, isTurn, true)
            }
            break
        }
        return (0, distance <= 12, false)
    }

    private func pushLiveBandFrameIfNeeded(
        for next: Maneuver,
        distance: CLLocationDistance,
        alertVib: Int,
        isTurn: Bool,
        force: Bool
    ) {
        let meters = Int(max(0, distance).rounded())
        let now = Date()
        let elapsed = now.timeIntervalSince(lastBandPushDate)
        let maneuverChanged = lastBandManeuverIndex != next.index
        let stepThreshold = meters <= 50 ? 3 : 5
        let distanceChangedEnough = lastBandMeters.map { abs($0 - meters) >= stepThreshold } ?? true

        let shouldPush = force
            || maneuverChanged
            || (distanceChangedEnough && elapsed >= 1.2)
            || (elapsed >= 5.0 && lastBandMeters != meters)

        guard shouldPush else { return }

        let payload = makeBandPayload(
            for: next,
            distance: distance,
            isTurn: isTurn,
            vib: alertVib
        )
        MiBandBLEClient.shared.pushNavigationPayload(payload)
        lastBandManeuverIndex = next.index
        lastBandMeters = meters
        lastBandPushDate = now
    }

    private func makeBandPayload(
        for maneuver: Maneuver?,
        distance: CLLocationDistance,
        isTurn: Bool,
        vib: Int
    ) -> BandNavigationPayload {
        let settings = UserDefaults.standard
        let bodyOn = settings.object(forKey: "includeRoadName") == nil || settings.bool(forKey: "includeRoadName")
        let meters = Int(max(0, distance).rounded())
        let distText = meters >= 1000 ? String(format: "%.1fkm", Double(meters) / 1000.0) : "\(meters)m"

        let remMeters = Int(max(0, remainingDistance).rounded())
        let remText = remMeters >= 1000 ? String(format: "%.1fkm", Double(remMeters) / 1000.0) : "\(remMeters)m"
        let etaMin = max(1, Int((eta / 60.0).rounded()))
        let summary = "剩 \(remText) · \(etaMin)分"

        guard let maneuver else {
            return BandNavigationPayload(
                dir: "straight",
                title: "沿路前進",
                dist: distText,
                road: bodyOn ? (destination?.name ?? "") : "",
                sum: summary,
                vib: vib,
                keepOn: bandKeepScreenOnEnabled
            )
        }

        let dirKey = bandDirectionKey(for: maneuver.direction)
        let shortTitle: String
        if isTurn {
            switch maneuver.direction {
            case "到達": shortTitle = "即將到達"
            case "前方": shortTitle = "前方轉彎"
            default: shortTitle = "現在\(maneuver.direction)"
            }
        } else {
            shortTitle = maneuver.direction == "前方" ? "直行" : maneuver.direction
        }

        return BandNavigationPayload(
            dir: dirKey,
            title: shortTitle,
            dist: distText,
            road: bodyOn ? maneuver.instruction : "",
            sum: summary,
            vib: vib,
            keepOn: bandKeepScreenOnEnabled
        )
    }

    private func bandDirectionKey(for direction: String) -> String {
        switch direction {
        case "右轉", "靠右": return "right"
        case "左轉", "靠左": return "left"
        case "微右轉": return "slight_right"
        case "微左轉": return "slight_left"
        case "迴轉": return "uturn"
        case "進圓環": return "roundabout"
        case "到達": return "arrive"
        default: return "straight"
        }
    }

    private func directionSymbol(for direction: String) -> String {
        switch direction {
        case "左轉", "靠左": return "← "
        case "右轉", "靠右": return "→ "
        case "微左轉": return "↖ "
        case "微右轉": return "↗ "
        case "迴轉": return "↩ "
        case "直行", "前方": return "↑ "
        default: return ""
        }
    }

    private func notificationTitle(for maneuver: Maneuver, isTurn: Bool, meters: Int) -> String {
        let prefix = directionSymbol(for: maneuver.direction)
        if isTurn {
            switch maneuver.direction {
            case "到達":
                return "即將到達"
            case "前方":
                return "\(prefix)前方轉彎"
            default:
                return "\(prefix)現在\(maneuver.direction)"
            }
        }
        return "\(prefix)\(maneuver.direction) \(meters)m"
    }

    private func markerKey(for maneuver: Maneuver, tag: String) -> String {
        "\(maneuver.index)-\(tag)"
    }

    private func reroute(from location: CLLocation) {
        guard let destination else { return }
        lastReroute = Date()
        offRouteCount = 0

        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: location.coordinate))
        request.destination = destination
        request.transportType = .walking

        MKDirections(request: request).calculate { [weak self] response, error in
            Task { @MainActor in
                guard let self else { return }
                if let newRoute = response?.routes.first {
                    self.install(newRoute)
                    self.fired.removeAll()
                    self.lastProgress = 0
                    self.hasValidProgress = false
                    self.resetBandPushThrottle()
                    self.markAlreadyPassedThresholds(at: 0)

                    if self.currentDeliveryMode != .notificationOnly {
                        let next = self.engine.nextManeuver(after: 0)
                        let dist = next?.distanceAlongRoute ?? newRoute.distance
                        let payload = self.makeBandPayload(for: next, distance: dist, isTurn: false, vib: 2)
                        let pushed = MiBandBLEClient.shared.pushNavigationPayload(payload)
                        if pushed && MiBandBLEClient.shared.bandViewMode == "map" {
                            self.triggerImmediateMapPush()
                        }
                        if !pushed || self.currentDeliveryMode == .both {
                            NotificationManager.shared.sendNow(title: "重新規劃", body: "走錯了，重新算路")
                        }
                    } else {
                        NotificationManager.shared.sendNow(title: "重新規劃", body: "走錯了，重新算路")
                    }
                    DebugLog.shared.add("重新規劃成功")
                } else {
                    DebugLog.shared.add("重新規劃失敗：\(error?.localizedDescription ?? "無路線")")
                }
            }
        }
    }

    private func arrive() {
        let destName = destination?.name ?? "目的地"
        var sentArriveToBand = false

        if currentDeliveryMode != .notificationOnly {
            let arrivePayload = BandNavigationPayload(
                dir: "arrive",
                title: "已抵達",
                dist: "",
                road: destName,
                sum: "",
                vib: 2,
                keepOn: false
            )
            sentArriveToBand = MiBandBLEClient.shared.pushNavigationPayload(arrivePayload)
        }

        if !sentArriveToBand || currentDeliveryMode != .bandDirect {
            NotificationManager.shared.sendNow(title: "已到達目的地", body: destName)
        }

        DebugLog.shared.add("抵達目的地")
        stop(sendBandStop: !sentArriveToBand)
    }

    private func speak(_ text: String) {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
        try? session.setActive(true)
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-TW")
        speech.speak(utterance)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
