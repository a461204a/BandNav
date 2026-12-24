import CoreGraphics
import CoreLocation
import Foundation
import UIKit

enum BandMapStyle: String, CaseIterable, Identifiable {
    case voyagerLight
    case darkMatter

    var id: String { rawValue }

    var label: String {
        switch self {
        case .voyagerLight: return "明亮街道（台灣電子地圖／OSM）"
        case .darkMatter: return "深色 OLED（夜間省電）"
        }
    }

    var backgroundColor: UIColor {
        switch self {
        case .voyagerLight: return UIColor(red: 0.94, green: 0.93, blue: 0.90, alpha: 1.0)
        case .darkMatter: return UIColor(red: 0.08, green: 0.10, blue: 0.14, alpha: 1.0)
        }
    }

    var gridColor: UIColor {
        switch self {
        case .voyagerLight: return UIColor(red: 0.82, green: 0.80, blue: 0.76, alpha: 0.9)
        case .darkMatter: return UIColor(red: 0.18, green: 0.25, blue: 0.35, alpha: 0.9)
        }
    }
}

struct BandMapRenderInput {
    let userCoordinate: CLLocationCoordinate2D
    let headingDegrees: CLLocationDirection
    let routeCoordinates: [CLLocationCoordinate2D]
    let walkedIndex: Int
    let nextManeuverCoordinate: CLLocationCoordinate2D?
    let destinationCoordinate: CLLocationCoordinate2D?
    let style: BandMapStyle
}

struct BandMapRenderOutput {
    let jpegData: Data
    let previewImage: UIImage
    let tilesLoaded: Int
    let totalTiles: Int
}

final class BandMapRenderer {
    static let shared = BandMapRenderer()

    private let zoom = 17
    private let tileSize: CGFloat = 256
    private let canvasWidth: CGFloat = 160
    private let canvasHeight: CGFloat = 392
    private let maxTargetBytes = 12_500

    private let memoryCache = NSCache<NSString, UIImage>()
    private let session: URLSession
    private let diskCacheURL: URL?

    private init() {
        memoryCache.countLimit = 80
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 3.5
        config.timeoutIntervalForResource = 6.0
        config.httpAdditionalHeaders = [
            "User-Agent": "BandNav-iOS/1.0 (+https://github.com/a461204a/BandNav)"
        ]
        session = URLSession(configuration: config)

        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            // 清除舊版 CartoDB 浮水印圖磚快取，改用獨立的 v2 快取資料夾
            let legacyDir = caches.appendingPathComponent("BandMapTiles", isDirectory: true)
            try? FileManager.default.removeItem(at: legacyDir)

            let dir = caches.appendingPathComponent("BandMapTilesV2", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            diskCacheURL = dir
        } else {
            diskCacheURL = nil
        }
    }

    /// 完全使用 CPU CoreGraphics 合成街道圖磚＋藍色步行路線＋使用者方向箭頭，鎖屏背景也可正常運作
    func render(input: BandMapRenderInput) async -> BandMapRenderOutput? {
        let userWorld = Self.worldPoint(for: input.userCoordinate, zoom: zoom)
        let centerTileX = Int(floor(userWorld.x / Double(tileSize)))
        let centerTileY = Int(floor(userWorld.y / Double(tileSize)))
        let maxTile = (1 << zoom) - 1
        let preferTaiwanNLSC = Self.isInTaiwanRegion(input.userCoordinate)

        var neededTiles: [(x: Int, y: Int)] = []
        for dy in -1...1 {
            for dx in -1...1 {
                let tx = (centerTileX + dx + (1 << zoom)) & maxTile
                let ty = centerTileY + dy
                if ty >= 0 && ty <= maxTile {
                    neededTiles.append((tx, ty))
                }
            }
        }

        // 並發抓取 3×3 圖磚（記憶體／磁碟快取命中時幾乎零延遲）
        var loadedTiles: [String: UIImage] = [:]
        await withTaskGroup(of: (Int, Int, UIImage?).self) { group in
            for tile in neededTiles {
                group.addTask { [weak self] in
                    guard let self else { return (tile.x, tile.y, nil) }
                    let img = await self.fetchTile(
                        z: self.zoom,
                        x: tile.x,
                        y: tile.y,
                        style: input.style,
                        preferTaiwanNLSC: preferTaiwanNLSC
                    )
                    return (tile.x, tile.y, img)
                }
            }
            for await (tx, ty, img) in group {
                if let img {
                    loadedTiles["\(tx)_\(ty)"] = img
                }
            }
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: canvasWidth, height: canvasHeight), format: format)
        let image = renderer.image { rendererCtx in
            let ctx = rendererCtx.cgContext

            // 1. 底色
            ctx.setFillColor(input.style.backgroundColor.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight))

            // 使用者箭頭置於畫面中上偏下（避開底部 146px 浮動轉彎卡，保留上方大片前方街景視野）
            let anchorX = canvasWidth * 0.5
            let anchorY = canvasHeight * 0.48
            let headingRad = CGFloat(input.headingDegrees * .pi / 180.0)

            // 2. 世界座標（行進方向朝上旋轉）
            ctx.saveGState()
            ctx.translateBy(x: anchorX, y: anchorY)
            ctx.rotate(by: -headingRad)
            ctx.translateBy(x: -CGFloat(userWorld.x), y: -CGFloat(userWorld.y))

            if loadedTiles.isEmpty {
                drawOfflineGrid(in: ctx, around: userWorld, style: input.style)
            } else {
                for dy in -1...1 {
                    for dx in -1...1 {
                        let rawX = centerTileX + dx
                        let wrappedX = (rawX + (1 << zoom)) & maxTile
                        let ty = centerTileY + dy
                        if let tileImg = loadedTiles["\(wrappedX)_\(ty)"] {
                            let rect = CGRect(
                                x: CGFloat(rawX) * tileSize,
                                y: CGFloat(ty) * tileSize,
                                width: tileSize,
                                height: tileSize
                            )
                            tileImg.draw(in: rect)
                        }
                    }
                }
            }

            // 3. 繪製步行導航藍色路線（已走過段落淡化，剩餘段落亮藍＋白描邊）
            if input.routeCoordinates.count >= 2 {
                let worldPoints = input.routeCoordinates.map { coord -> CGPoint in
                    let p = Self.worldPoint(for: coord, zoom: zoom)
                    return CGPoint(x: p.x, y: p.y)
                }
                let split = min(max(0, input.walkedIndex), worldPoints.count - 1)

                if split >= 1 {
                    let walkedPoints = Array(worldPoints[0...split])
                    drawPolyline(walkedPoints, in: ctx, color: UIColor(white: 1.0, alpha: 0.85), width: 9.0)
                    drawPolyline(walkedPoints, in: ctx, color: UIColor(red: 0.55, green: 0.64, blue: 0.72, alpha: 0.9), width: 5.0)
                }

                let remainingPoints = Array(worldPoints[split..<worldPoints.count])
                if remainingPoints.count >= 2 {
                    drawPolyline(remainingPoints, in: ctx, color: UIColor.white, width: 11.0)
                    drawPolyline(
                        remainingPoints,
                        in: ctx,
                        color: UIColor(red: 0.10, green: 0.45, blue: 0.91, alpha: 1.0),
                        width: 6.5
                    )
                }
            }

            // 4. 下一個轉彎點提示圓圈
            if let nextCoord = input.nextManeuverCoordinate {
                let p = Self.worldPoint(for: nextCoord, zoom: zoom)
                let pt = CGPoint(x: p.x, y: p.y)
                ctx.setFillColor(UIColor.white.cgColor)
                ctx.fillEllipse(in: CGRect(x: pt.x - 7, y: pt.y - 7, width: 14, height: 14))
                ctx.setFillColor(UIColor(red: 0.0, green: 0.78, blue: 0.45, alpha: 1.0).cgColor)
                ctx.fillEllipse(in: CGRect(x: pt.x - 4.5, y: pt.y - 4.5, width: 9, height: 9))
            }

            // 5. 目的地紅點
            if let destCoord = input.destinationCoordinate {
                let p = Self.worldPoint(for: destCoord, zoom: zoom)
                let pt = CGPoint(x: p.x, y: p.y)
                ctx.setFillColor(UIColor.white.cgColor)
                ctx.fillEllipse(in: CGRect(x: pt.x - 8, y: pt.y - 8, width: 16, height: 16))
                ctx.setFillColor(UIColor(red: 0.92, green: 0.22, blue: 0.21, alpha: 1.0).cgColor)
                ctx.fillEllipse(in: CGRect(x: pt.x - 5.5, y: pt.y - 5.5, width: 11, height: 11))
            }

            ctx.restoreGState()

            // 6. 螢幕固定座標：繪製使用者方向藍箭頭（永遠指向上方）
            drawUserNavigationArrow(in: ctx, center: CGPoint(x: anchorX, y: anchorY))

            // 7. 右上角迷你指北針（完整落於手環 212×520 頂部膠囊圓角安全區內）
            drawCompassNorth(in: ctx, center: CGPoint(x: canvasWidth - 22, y: 68), headingRad: headingRad)
        }

        guard let jpegData = compressAdaptiveJPEG(image) else {
            return nil
        }

        return BandMapRenderOutput(
            jpegData: jpegData,
            previewImage: image,
            tilesLoaded: loadedTiles.count,
            totalTiles: neededTiles.count
        )
    }

    /// 產生室內測試用的虛擬步行路線（以目前位置或台北車站為中心）
    func makeSampleInput(center: CLLocationCoordinate2D?, style: BandMapStyle) -> BandMapRenderInput {
        let base = center ?? CLLocationCoordinate2D(latitude: 25.0478, longitude: 121.5170)
        let route: [CLLocationCoordinate2D] = [
            CLLocationCoordinate2D(latitude: base.latitude - 0.0005, longitude: base.longitude),
            base,
            CLLocationCoordinate2D(latitude: base.latitude + 0.00075, longitude: base.longitude),
            CLLocationCoordinate2D(latitude: base.latitude + 0.00075, longitude: base.longitude + 0.0009),
            CLLocationCoordinate2D(latitude: base.latitude + 0.0014, longitude: base.longitude + 0.0009)
        ]
        return BandMapRenderInput(
            userCoordinate: base,
            headingDegrees: 0,
            routeCoordinates: route,
            walkedIndex: 1,
            nextManeuverCoordinate: route[2],
            destinationCoordinate: route.last,
            style: style
        )
    }

    // MARK: - Tile Fetching & Caching

    private func fetchTile(z: Int, x: Int, y: Int, style: BandMapStyle, preferTaiwanNLSC: Bool) async -> UIImage? {
        let styledKey = "\(style.rawValue)_\(z)_\(x)_\(y)"
        if let cached = memoryCache.object(forKey: styledKey as NSString) {
            return cached
        }

        let baseKey = "base_\(z)_\(x)_\(y)"
        var baseImage: UIImage? = memoryCache.object(forKey: baseKey as NSString)

        if baseImage == nil,
           let diskURL = diskCacheURL?.appendingPathComponent("\(baseKey).png"),
           let data = try? Data(contentsOf: diskURL),
           let img = UIImage(data: data) {
            baseImage = img
            memoryCache.setObject(img, forKey: baseKey as NSString)
        }

        if baseImage == nil {
            // 免 API Key 圖源：台灣地區優先使用國土測繪中心臺灣通用電子地圖（EMAP，繁中路名最完整），失敗或海外自動降級 OpenStreetMap
            var candidateURLs: [String] = []
            if preferTaiwanNLSC {
                candidateURLs.append("https://wmts.nlsc.gov.tw/wmts/EMAP/default/GoogleMapsCompatible/\(z)/\(y)/\(x)")
            }
            candidateURLs.append("https://tile.openstreetmap.org/\(z)/\(x)/\(y).png")

            for urlString in candidateURLs {
                guard let url = URL(string: urlString) else { continue }
                do {
                    let (data, response) = try await session.data(from: url)
                    guard let http = response as? HTTPURLResponse,
                          (200...299).contains(http.statusCode),
                          let img = UIImage(data: data)
                    else {
                        continue
                    }
                    baseImage = img
                    memoryCache.setObject(img, forKey: baseKey as NSString)
                    if let diskURL = diskCacheURL?.appendingPathComponent("\(baseKey).png") {
                        try? data.write(to: diskURL, options: .atomic)
                    }
                    break
                } catch {
                    continue
                }
            }
        }

        guard let baseImage else { return nil }
        let finalImage: UIImage
        if style == .darkMatter {
            finalImage = Self.convertTileToNightMode(baseImage) ?? baseImage
        } else {
            finalImage = baseImage
        }
        memoryCache.setObject(finalImage, forKey: styledKey as NSString)
        return finalImage
    }

    /// 純 CPU HSL 明度反轉（保留原始色相：公園變深綠、河流變深藍、道路變深灰高對比、路名變亮白），鎖屏背景下安全執行
    private static func convertTileToNightMode(_ image: UIImage) -> UIImage? {
        guard let cg = image.cgImage else { return nil }
        let width = cg.width
        let height = cg.height
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))

        var i = 0
        let count = pixels.count
        while i < count {
            let r = Int(pixels[i])
            let g = Int(pixels[i + 1])
            let b = Int(pixels[i + 2])

            // HSL 明度反轉：L' = 255 - L，維持色相與彩度
            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let delta = 255 - maxC - minC

            // 略微壓低背景亮度並提升文字／道路對比，更適合 OLED 手環
            let nr = ((r + delta) * 90) / 100
            let ng = ((g + delta) * 92) / 100
            let nb = min(255, ((b + delta) * 98) / 100 + 6)

            pixels[i] = UInt8(min(255, max(0, nr)))
            pixels[i + 1] = UInt8(min(255, max(0, ng)))
            pixels[i + 2] = UInt8(min(255, max(0, nb)))
            i += 4
        }

        guard let outCG = ctx.makeImage() else { return nil }
        return UIImage(cgImage: outCG)
    }

    private static func isInTaiwanRegion(_ coord: CLLocationCoordinate2D) -> Bool {
        coord.latitude >= 21.5 && coord.latitude <= 26.5 && coord.longitude >= 118.0 && coord.longitude <= 123.0
    }

    // MARK: - Drawing Helpers

    private func drawOfflineGrid(in ctx: CGContext, around center: (x: Double, y: Double), style: BandMapStyle) {
        ctx.setStrokeColor(style.gridColor.cgColor)
        ctx.setLineWidth(1.0)
        let step = 48.0
        let startX = floor((center.x - 400) / step) * step
        let startY = floor((center.y - 400) / step) * step
        for i in 0...18 {
            let x = CGFloat(startX + Double(i) * step)
            ctx.move(to: CGPoint(x: x, y: CGFloat(startY)))
            ctx.addLine(to: CGPoint(x: x, y: CGFloat(startY + 18 * step)))
            let y = CGFloat(startY + Double(i) * step)
            ctx.move(to: CGPoint(x: CGFloat(startX), y: y))
            ctx.addLine(to: CGPoint(x: CGFloat(startX + 18 * step), y: y))
        }
        ctx.strokePath()
    }

    private func drawPolyline(_ points: [CGPoint], in ctx: CGContext, color: UIColor, width: CGFloat) {
        guard points.count >= 2 else { return }
        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(width)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.beginPath()
        ctx.move(to: points[0])
        for pt in points.dropFirst() {
            ctx.addLine(to: pt)
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawUserNavigationArrow(in ctx: CGContext, center: CGPoint) {
        ctx.saveGState()

        // 柔和藍光定位圈
        ctx.setFillColor(UIColor(red: 0.10, green: 0.45, blue: 0.91, alpha: 0.24).cgColor)
        ctx.fillEllipse(in: CGRect(x: center.x - 19, y: center.y - 19, width: 38, height: 38))

        // 導航指標箭頭（白色描邊＋亮藍填色）
        let path = CGMutablePath()
        path.move(to: CGPoint(x: center.x, y: center.y - 13))
        path.addLine(to: CGPoint(x: center.x + 10, y: center.y + 10))
        path.addLine(to: CGPoint(x: center.x, y: center.y + 5))
        path.addLine(to: CGPoint(x: center.x - 10, y: center.y + 10))
        path.closeSubpath()

        ctx.addPath(path)
        ctx.setFillColor(UIColor(red: 0.10, green: 0.45, blue: 0.91, alpha: 1.0).cgColor)
        ctx.setStrokeColor(UIColor.white.cgColor)
        ctx.setLineWidth(2.6)
        ctx.setLineJoin(.round)
        ctx.drawPath(using: .fillStroke)
        ctx.restoreGState()
    }

    private func drawCompassNorth(in ctx: CGContext, center: CGPoint, headingRad: CGFloat) {
        ctx.saveGState()
        ctx.setFillColor(UIColor(red: 0.05, green: 0.09, blue: 0.16, alpha: 0.78).cgColor)
        ctx.fillEllipse(in: CGRect(x: center.x - 11, y: center.y - 11, width: 22, height: 22))

        ctx.translateBy(x: center.x, y: center.y)
        ctx.rotate(by: -headingRad)

        let needle = CGMutablePath()
        needle.move(to: CGPoint(x: 0, y: -8))
        needle.addLine(to: CGPoint(x: 4, y: 2))
        needle.addLine(to: CGPoint(x: 0, y: 0))
        needle.addLine(to: CGPoint(x: -4, y: 2))
        needle.closeSubpath()

        ctx.addPath(needle)
        ctx.setFillColor(UIColor(red: 0.96, green: 0.26, blue: 0.21, alpha: 1.0).cgColor)
        ctx.fillPath()

        let south = CGMutablePath()
        south.move(to: CGPoint(x: 0, y: 8))
        south.addLine(to: CGPoint(x: 3.5, y: 1))
        south.addLine(to: CGPoint(x: -3.5, y: 1))
        south.closeSubpath()
        ctx.addPath(south)
        ctx.setFillColor(UIColor(white: 0.85, alpha: 0.9).cgColor)
        ctx.fillPath()
        ctx.restoreGState()
    }

    private func compressAdaptiveJPEG(_ image: UIImage) -> Data? {
        let qualities: [CGFloat] = [0.58, 0.48, 0.38, 0.28]
        var lastData: Data?
        for q in qualities {
            guard let data = image.jpegData(compressionQuality: q) else { continue }
            lastData = data
            if data.count <= maxTargetBytes {
                return data
            }
        }
        return lastData
    }

    private static func worldPoint(for coord: CLLocationCoordinate2D, zoom: Int) -> (x: Double, y: Double) {
        let n = pow(2.0, Double(zoom))
        let x = (coord.longitude + 180.0) / 360.0 * n * 256.0
        let clampedLat = min(max(coord.latitude, -85.0511), 85.0511)
        let latRad = clampedLat * .pi / 180.0
        let y = (1.0 - log(tan(latRad) + 1.0 / cos(latRad)) / .pi) / 2.0 * n * 256.0
        return (x, y)
    }
}
