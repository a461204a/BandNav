# BandNav（手環導航）

BandNav 是專為**小米手環 11**（Vela OS，`212×520` AMOLED）打造的繁體中文 iOS **步行導航**系統，支援 iPhone 鎖屏放口袋期間透過加密藍牙直連，即時在手環上顯示**滿版大箭頭**與**真實街道迷你地圖**。

- 專案架構：iOS（SwiftUI + MapKit + CoreLocation + CoreBluetooth + CoreGraphics，iOS 17+）＋ 手環端（Xiaomi Vela QuickApp）
- Bundle ID / Package：`com.dadi.bandnav`
- App 顯示名稱：`手環導航`
- 詳細規劃見 [架構規劃.md](./架構規劃.md)

## 核心功能

### 階段 A：步行路線跟隨與 ANCS 通知保底
- **步行路線規劃與常用地點**：搜尋目的地、收藏「家／公司／常用地點」一鍵規劃步行路線。
- **路線跟隨防呆**：局部視窗投影、單調轉彎點匹配、30m 定位精度過濾、偏離自動重新算路、20m 自動抵達判定。
- **鎖屏背景保活**：`CLBackgroundActivitySession` ＋ `UIBackgroundModes`（`location`、`audio`、`bluetooth-central`）。
- **自動降級保底**：若藍牙直連暫時斷開，自動以 A 級系統通知（ANCS）保底提醒。

### 階段 B：小米手環 11 加密藍牙直連與滿版大箭頭（已完成實機驗證）
- **純 Swift MiWear V2 加密引擎**：支援 `FE95` / `005E` / `005F`、`HKDF-SHA256`、`AES-128-CCM`、`AES-128-CTR`、`CRC-16/ARC` 與 Protobuf2 指令封裝，無需第三方依賴。
- **手環自製快應用（`band-app/`）**：滿版 OLED 高對比方向圖示、距離、路名、剩餘時間、短震／長震提示與可選螢幕常亮（`system.brightness`）。
- **自動連線與喚醒**：開始導航自動直連已配對手環並透過 `20/4` 喚醒手環導航頁，斷線 3 秒自動重連。

### 階段 C：手環真實街道迷你地圖（v0.3.0）
- **類 Google Maps／Apple Maps 導航視圖**：手環端採 `<stack>` 疊加全幅街道地圖＋底部浮動轉彎資訊卡（方向小圖示＋距離＋路名）＋頂部剩餘時間膠囊，**輕點手環螢幕即可在「滿版大箭頭」與「街道迷你地圖」間即時切換**。
- **純 CPU 鎖屏算圖（`BandMapRenderer.swift`）**：完全不依賴 Metal GPU（`MKMapSnapshotter`），以純 `CoreGraphics` 合成 CartoDB Voyager（明亮街道）／Dark Matter（深色 OLED）圖磚、行進方向朝上旋轉、藍色步行路線（白描邊＋已走過淡化）、下一個轉彎點與指北針，**手機鎖屏放口袋也能持續更新**；離線時自動改以網格路線保底。
- **ACK 節流分段傳圖**：自適應壓縮為 ≤10 KB JPEG，每塊 ≤900B（Base64 ~1,200 字元）經 `interconnect` 逐塊 ACK 傳輸，手環端純 JS 解碼後透過 `@system.file` 雙緩衝檔名（`map_0.jpg`／`map_1.jpg`）無閃爍刷新。
- **省電按需傳輸**：手環停在「滿版大箭頭」模式時完全不下載或傳送地圖圖磚。

## 建置與安裝

本專案透過 GitHub Actions 自動產出兩個安裝檔：

1. **iOS App（`.ipa`）**：由 [.github/workflows/build-ipa.yml](./.github/workflows/build-ipa.yml) 編譯未簽名 `BandNav-ipa`，透過 SideStore 安裝至 iPhone。
2. **手環端快應用（`.rpk`）**：由 [.github/workflows/build-rpk.yml](./.github/workflows/build-rpk.yml) 編譯 `com.dadi.bandnav.debug.0.3.0.rpk`，透過 AstroBox 安裝至小米手環 11。

本機編譯手環端快應用：

```sh
cd band-app && npm install && npm run build
```

## 快速實測步驟（階段 C）

1. 使用 **AstroBox** 將新版 `com.dadi.bandnav.debug.0.3.0.rpk` 覆蓋安裝至小米手環 11，並使用 **SideStore** 更新新版 iPhone `.ipa`。
2. 室內免出門即可驗證：打開 iPhone App →「手環」分頁 → 連線手環 → 點擊 **「推送測試地圖（明亮街道）」** 或 **「推送測試地圖（深色 OLED）」**，確認手環畫面立刻顯示街道地圖＋藍色路線＋底部轉彎卡。
3. 輕點手環螢幕，確認能在「街道地圖」與「滿版大箭頭」間即時切換，且手機端會同步顯示目前模式。
4. 戶外步行實測：於「設定」挑選預設畫面與地圖樣式，規劃路線開始導航後將手機鎖屏放口袋，驗證邊走邊自動旋轉更新地圖與轉彎震動。
