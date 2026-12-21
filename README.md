# BandNav（手環導航）

BandNav 是專為小米手環 11 打造的繁體中文 iOS **步行導航** App。
目前階段先以 **A 級通知版** 走通「iPhone 鎖屏放口袋 → 透過官方通知轉發（ANCS）讓手環震動顯示轉彎指示」，穩定後再朝最終目標 **B 級完全版（手環自製小程式顯示大箭頭＋iPhone 直接藍牙推送）** 演進。

- 專案架構：SwiftUI + MapKit + CoreLocation（iOS 17+）
- Bundle ID：`com.dadi.bandnav`
- App 顯示名稱：`手環導航`
- 詳細規劃見 [架構規劃.md](./架構規劃.md)

## 目前實作功能（A 級：步行通知版）

- **步行路線規劃**：搜尋目的地、即時重選地點、預覽 Apple 地圖步行路線與逐步指示。
- **路線跟隨與防呆**：
  - 沿路線投影計算剩餘距離，採用局部視窗投影與單調轉彎點匹配，避免折返或自交路線跳步。
  - 支援 100 公尺、50 公尺與轉彎前（12 公尺內）提醒，單次定位最多觸發一則最貼近門檻，避免連續路口重複震動。
  - 過濾誤差大於 30 公尺的定位點；連續偏離超過 30 公尺時自動重新算路（附冷卻限頻）；離目的地 20 公尺內自動結束導航。
- **鎖屏背景保活**：使用 `CLBackgroundActivitySession` + `UIBackgroundModes: location`，並關閉系統自動暫停定位。
- **設定與語音**：通知路名預設關閉（以 `右轉 50m` 等短字為主避免手環截斷），另可切換繁體中文語音播報（支援背景 ducking）。
- **鎖屏實測除錯頁**：內建 5 秒後單則、5 秒後長字截斷、連發 2 則（5s/12s）、極短間隔（5s/8s）測試鈕，以及本地文字檔 log 記錄、清除與匯出。

## 建置與安裝

本專案透過 GitHub Actions（[.github/workflows/build-ipa.yml](./.github/workflows/build-ipa.yml)）在 macOS runner 上使用 XcodeGen 自動編譯未簽名 `.ipa`：

1. 下載 GitHub Actions 產出的 `BandNav-ipa` artifact。
2. 透過 SideStore 獨立簽名安裝至 iPhone（每 7 天續簽一次）。

若在 Mac 本機開發，先執行：

```sh
xcodegen generate
```

再以 Xcode 開啟 `BandNav.xcodeproj`。

## 建議驗證流程

1. **階段 0（通知轉發實測）**：開啟 iPhone 藍牙中手環的「共享系統通知」、確認通知預覽非「永不」，並在 Mi Fitness 開啟本 App（或「其他未列出應用」）通知轉發。至 App「除錯」頁按下「5秒後」系列測試鈕並**立刻鎖屏**，驗證手環震動、截斷長度與短間隔是否漏訊。
2. **階段 1～2（步行實測）**：規劃一條熟悉路線開始導航，手機鎖屏放口袋實走，檢視手環提醒時機並透過「除錯」頁匯出 log 對照 `accuracy` 與更新間隔。
