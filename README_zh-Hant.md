[English](./README.md) · [简体中文](./README_zh-Hans.md) · **繁體中文** · [한국어](./README_ko.md) · [日本語](./README_ja.md) · [Русский](./README_ru.md) · [Français](./README_fr.md)

<div align="center">
  <img src="design/logo/stroke-mouse-app-icon.png" width="128" alt="StrokeMouse" />
  <h1>StrokeMouse</h1>
  <p>
    <a href="./LICENSE"><img alt="License: AGPL-3.0" src="https://img.shields.io/badge/License-AGPL%20v3-blue.svg" /></a>
  </p>
</div>

macOS 滑鼠與觸控式軌跡板手勢自訂工具。可按住滑鼠鍵繪製軌跡、按住單一修飾鍵進行觸控板繪製，也可使用實驗性的多指觸控手勢；比對成功後執行快捷鍵、開啟應用程式、視窗操作、媒體鍵、Shell / AppleScript 等。支援**全域或指定 App** 生效，手勢設定可**匯入匯出**，本機執行、選單列常駐。

<p align="center">
  <a href="https://strokemouse.com/video/strokemouse-promo.mp4?v=d269ecf1"><img src="website/static/video/strokemouse-promo-thumb.jpg" width="800" alt="StrokeMouse 宣傳片" /></a>
  <br />
  <sub><a href="https://strokemouse.com/video/strokemouse-promo.mp4?v=d269ecf1">▶ 點擊觀看 1 分 42 秒宣傳片（片中文字為簡體中文）</a></sub>
</p>

## 介面預覽

| 手勢設定列表 | 手勢測試 |
|:---:|:---:|
| <img src="website/static/screenshots/1.png" width="400" alt="手勢設定列表" /> | <img src="website/static/screenshots/2.png" width="400" alt="手勢測試" /> |

| 一般設定 | 權限與引擎狀態 |
|:---:|:---:|
| <img src="website/static/screenshots/3.png" width="400" alt="一般設定" /> | <img src="website/static/screenshots/4.png" width="400" alt="權限與引擎狀態" /> |

| 新增手勢 · 錄製軌跡 | 應用範圍 |
|:---:|:---:|
| <img src="website/static/screenshots/5.png" width="400" alt="新增手勢 · 錄製軌跡" /> | <img src="website/static/screenshots/6.png" width="400" alt="應用範圍" /> |

## 功能

- **選單列常駐**：啟停手勢、開啟設定、結束；圖示隨狀態變色（正常 / 暫停 / 缺權限）；可**隱藏選單列圖示**（與隱藏 Dock 同時開啟會二次確認；隱藏後點 Dock 或再開 App 進入設定）
- **手勢庫管理**：側邊欄依**全域 / 各 App** 組織（新增時預填範圍）；搜尋 / 篩選 / 排序；多選批次啟停刪除；**JSON 匯入匯出**（重複項可略過或強制匯入）；可在**通用 → 停用全域手勢的應用程式**或側邊欄各 App 中停用全域手勢
- **滑鼠繪製**：每條手勢可獨立選擇右鍵、中鍵或側鍵，只監聽已啟用設定用到的按鈕；可另設 **第二動作**，繪製中點擊一次左鍵，放開後只執行第二動作
- **滑鼠組合**：按住右鍵並向上 / 向下捲動、點擊左鍵或拖曳捲動，也可在螢幕上下左右邊緣點擊右鍵或捲動滾輪（無需繪製軌跡），或從邊緣開始繪製「右鍵手勢」。在「手勢 → 新增 → 滑鼠組合」中設定，可沿用所有動作和應用範圍，詳見[使用說明](docs/mouse-combinations.md)（簡體中文）。
- **滑鼠按鍵對應**：按一下側鍵或中鍵直接執行動作（如側鍵後退 → ⌘[），無需繪製，也可要求同時按住某個修飾鍵（如僅 ⌘ + 側鍵後退觸發）；同一按鍵也用於滑鼠繪製時，未達到最小滑動距離按點擊處理、超過則辨識為繪製，不會重複觸發；沿用全域 / 按應用範圍，目標應用沒有對應時保留原生按鍵行為
- **觸控板繪製**：按住一個 Fn / Control / Option / Shift / Command（預設 Fn）後移動指標繪製；必須精確按住單一支援鍵，額外修飾鍵會取消本次辨識
- **實驗性觸控手勢**：內建觸控式軌跡板支援 40 類三至五指輕點 / 輕點兩下 / 按一下 / 按兩下 / 四向滑動，以及二至五指捏合 / 張開 / 順逆時針旋轉
- **觸控手勢總開關**：可隨時關閉觸控手勢通道而不刪除已設定手勢；私有後端故障只降級觸控通道，不影響滑鼠與觸控板繪製
- **Magic Mouse 手勢**：Magic Mouse 表面支援 28 類雙指起步的手勢（二至四指輕點 / 輕點兩下 / 按一下 / 按兩下 / 四向滑動、雙指捏合 / 張開、TipTap 左 / 右）；搭在表面不動的手指不計入手指數，同樣受觸控手勢總開關控制
- **捲動增強**：滑鼠滾輪與觸控板 / 巧控滑鼠的縱向、橫向可分別反向，一般滾輪還可選平滑捲動（柔和 / 標準 / 靈敏，或自訂速度、時長與加速）；排除清單以前景應用程式判斷，設定只留在本機，不進入備份同步；與其他捲動工具同時運行可能被處理兩次，只讀取整數行增量的應用程式（部分遊戲、虛擬機、遠端桌面）請加入排除清單
- **每條手勢獨立目標**：可選按下觸發鍵時的目前前景應用程式或指標位置所屬應用程式；若存在一般視窗則同時鎖定精確視窗，應用範圍判斷與目標相關動作始終重用該目標
- **自由軌跡辨識**：每條手勢可錄製 1–5 個樣本（建議 3 個），比對時取最高分樣本；使用弧長彈性對齊，以筆畫方向為主、位置為輔，容忍曲線、抖動與端點小鉤，拒絕反向、鏡像、截斷或明顯多畫的軌跡；可在一般設定調整全域比對閾值，按住觸發鍵時顯示即時軌跡 HUD，並在筆尖旁提示此刻鬆手將執行的手勢
- **App 範圍**：全域，或從已安裝應用程式中選圖示新增（支援搜尋 / 瀏覽 `.app`）
- **多種動作**：系統動作（指揮中心、應用程式視窗、上一個 / 下一個空間，可自訂綁定的系統快速鍵）、快捷鍵（支援單獨使用 Fn/地球儀或與其他按鍵組合，可追加依序按下的後續按鍵，如 ⌘V 後按 Return）、開啟 / 切換 App、URL、媒體鍵、視窗操作、Shell / AppleScript（語法醒目提示；AppleScript 含睡眠、鎖定螢幕、清空廢紙簍等預設與自訂）
- **體驗**：介面支援英語、簡體中文、繁體中文、韓語、日語、俄語、法語（也可跟隨系統語言），深淺色（跟隨系統 / 強制）、登入時啟動、隱藏 Dock / 選單列圖示、Sparkle 應用內更新（失敗可回落到 GitHub Releases）

## 系統需求

- macOS 14 Sonoma 或更高
- Xcode 16+（開發建置）
- 滑鼠或觸控式軌跡板均可完成繪製手勢；直接多指觸控優先支援 Mac 內建觸控式軌跡板
- 外接 Magic Trackpad 為 best-effort 支援，可能因機型或系統版本而異

## 安裝

### Homebrew（建議）

透過 StrokeMouse 專案維護的 [Licoy Homebrew Tap](https://github.com/Licoy/homebrew-tap) 安裝：

```bash
brew install --cask licoy/tap/strokemouse
```

StrokeMouse 同時支援應用內更新；如希望透過 Homebrew 強制檢查並升級，請使用：

```bash
brew upgrade --cask --greedy strokemouse
```

解除安裝時預設保留設定，加上 `--zap` 可同時移除設定：

```bash
brew uninstall --cask strokemouse
brew uninstall --cask --zap strokemouse
```

也可前往 [官網下載頁](https://strokemouse.com/zh-hant/download) 手動下載對應架構的 DMG。自 0.0.40 起，發行版使用 Apple Developer ID 簽署並經過 Apple 公證；從 0.0.39 及更早版本升級時需重新授權一次輔助使用：在權限頁點擊 **重設授權**，再重新打開 StrokeMouse 的開關即可。

## 權限

| 權限 | 用途 |
|------|------|
| **輔助使用（Accessibility）** | 全域滑鼠 / 修飾鍵 / 捲動事件監聽（CGEventTap）、快捷鍵注入、視窗 AX 操作 |
| **自動化（Automation）** | 可選；AppleScript 控制其他 App 時按需授權 |

首次啟動或 **設定 → 權限** 可使用應用內**引導授權**：開啟系統設定並將 StrokeMouse 拖入清單完成開關。未授權時引擎不會假裝在監聽。

### 實驗性觸控手勢

觸控手勢透過執行時期 `dlopen` / `dlsym` 載入 Apple 未公開的 `MultitouchSupport`，不靜態連結該私有框架。它可能在 macOS 更新後失效；缺少框架、符號、裝置或裝置啟動失敗都會顯示為觸控通道故障，滑鼠與觸控板繪製仍可繼續使用，不會模擬回退或靜默重試。

StrokeMouse 不會攔截觸控式軌跡板原生手勢，因此系統手勢可能與綁定動作同時發生。唯一的例外是按一下：用已設定按一下手勢的手指數按壓觸控式軌跡板時，這次點按由手勢接管，不會再傳給應用程式。按壓過觸控式軌跡板的觸點序列不會再辨識為輕點或滑動。應用程式也不會儲存或記錄原始觸點軌跡。第一次儲存、啟用或匯入已啟用的觸控手勢設定時會顯示實驗風險確認；之後可用總開關暫停觸控手勢而不刪除設定。

支援的 40 類觸控手勢：

| 類別 | 手指數 | 變體 | 數量 |
|------|--------|------|------|
| 輕點 | 三 / 四 / 五指 | 輕點、輕點兩下 | 6 |
| 按壓 | 三 / 四 / 五指 | 按一下、按兩下 | 6 |
| 滑動 | 三 / 四 / 五指 | 上、下、左、右 | 12 |
| 縮放 | 二 / 三 / 四 / 五指 | 捏合、張開 | 8 |
| 旋轉 | 二 / 三 / 四 / 五指 | 逆時針、順時針 | 8 |
| **合計** |  |  | **40** |

觸控式軌跡板首版不支援兩指輕觸 / 滑動、修飾鍵組合、特定手指身分、連續重複動作或使用者調整辨識閾值。

### Magic Mouse 手勢

支援 28 類 Magic Mouse 表面手勢，全部雙指起步：二至四指輕點 / 輕點兩下（6）、按一下 / 按兩下（6）、四向滑動（12）、雙指捏合 / 張開（2），以及 TipTap 左 / 右（2，一指搭著不動，另一指在其左 / 右側輕點一下）。已在 Magic Mouse 2 上驗收；搭著不動的手指不計入手指數，按一下只看按下瞬間表面上的手指數，Magic Mouse 序列也不會佔用手勢仲裁，右鍵繪製、按鍵對應和滑鼠組合照常可用。

StrokeMouse 同樣不會攔截系統手勢：若與已綁定的手勢衝突，請在 系統設定 › 滑鼠 中關閉“在頁面之間輕掃 / 在全螢幕 App 之間輕掃”（雙指左右滑動）和“Mission Control”（雙指輕點兩下）。藍牙滑鼠睡眠喚醒後會自動重新辨識裝置。

## 建置與執行

### 相依套件

```bash
brew install xcodegen
```

### 產生專案並開啟

```bash
./scripts/generate_project.sh
open StrokeMouse.xcodeproj
```

或在 Xcode 中直接 **Run**（Scheme: `StrokeMouse`）。

### 命令列建置（建議）

固定產出到倉庫下 `output/StrokeMouse.app`，路徑穩定，減少重複授權輔助使用。  
Debug 顯示名稱為 **StrokeMouse Dev**（Bundle ID `com.strokemouse.app.dev`），與正式版 **StrokeMouse** 可同時在輔助使用中授權，互不衝突：

```bash
./scripts/build.sh           # Debug → output/StrokeMouse.app（輔助使用中顯示 StrokeMouse Dev）
./scripts/build.sh --open    # 編譯完成後自動開啟
./scripts/build.sh --release # Release（顯示名稱 / Bundle ID 與正式包一致）
```

### 發行打包

依架構產生 ZIP、TAR.GZ 和 DMG，並驗證簽署、entitlements 與產物完整性（預設用鑰匙圈中的 **Developer ID Application** 身分簽署，提供公證憑證時一併公證，下載可通過 Gatekeeper，輔助使用也能跨 Sparkle 更新保留）：

```bash
# 公證：加上 NOTARY_KEYCHAIN_PROFILE=<xcrun notarytool store-credentials 儲存的設定名稱>
SPARKLE_PUBLIC_KEY="..." ARCH=arm64 ./scripts/package-app.sh
SPARKLE_PUBLIC_KEY="..." ARCH=x86_64 ./scripts/package-app.sh
```

發行與 CI secrets 說明見 `RELEASING.md` / `certs/README.md`。

版本發行使用 `./bump.sh -v x.y.z [-p]`；同版本重打 tag 並推送用 `./bump.sh -v x.y.z --force`。

### 測試

```bash
xcodebuild -scheme StrokeMouse -configuration Debug test
```

## 使用說明

1. 啟動應用程式，選單列出現滑鼠圖示  
2. 授予 **輔助使用** 權限，並在選單列選擇「恢復手勢」/ 確認已啟用  
3. 開啟 **設定 → 手勢**，查看預設手勢或新增  
4. 選擇一種輸入方式：按住滑鼠觸發鍵繪製、按住單一修飾鍵進行觸控板繪製，或完成已設定的觸控手勢
5. 比對成功後執行綁定動作  

> **短按 vs 手勢**：觸發鍵的按下與放開由手勢引擎暫時擷取；未達到「最小滑動距離」便放開時會回放為正常點按，右鍵選單仍可用。所有滑鼠移動與拖曳事件都會直接交給系統更新游標，手勢引擎透過定時取樣記錄軌跡；前景 App 收不到配對的觸發鍵按下與放開，因此繪製時不會開啟或選取右鍵選單。未設定為觸發鍵的滑鼠按鈕不受影響；左鍵預設同樣放行，僅當目標應用可用的手勢設定了 **第二動作** 時，按住觸發鍵期間的左鍵點擊會被吞掉，放開後只執行相符手勢的第二動作（該手勢未設定第二動作則不執行，未畫出軌跡則取消）。若目標應用為該按鍵設定了 **滑鼠按鍵對應**，短按改為執行對應動作，不再回放點按。按住右鍵時，**滑鼠組合** 優先接管滾輪或左鍵（先於第二動作），觸發後放開右鍵既不回放點按，也不辨識軌跡。目標應用可用右鍵「拖曳捲動」時，短按閾值改為固定的 10 點，不跟隨「最小滑動距離」；指標移動不足 10 點便放開仍會回放右鍵點按，開始捲動後放開既不回放點按，也不辨識軌跡。

> **觸控板繪製**：修飾鍵監聽為 listen-only，不吞鍵盤事件；短路徑不會執行動作。軌跡來自系統指標位置，因此可以用觸控式軌跡板或滑鼠移動指標。StrokeMouse 不會阻止修飾鍵本身對目前 App 的影響。

> 快捷鍵會先啟動鎖定的應用程式；若鎖定了精確視窗，也會將該視窗提到最前，因此可能切換焦點或桌面空間。Finder 桌面等沒有一般視窗的位置仍可執行快捷鍵和「隱藏應用程式」；關閉、縮到最小、縮放、最大化視窗、全螢幕、置中仍需要精確視窗。短按不會啟動目標。

要搜尋選取的文字，請選擇 **開啟 URL → 使用選取文字**，並輸入 `https://www.baidu.com/s?wd={0}` 這樣的範本。觸發手勢後，StrokeMouse 會從擷取的視窗複製文字並留在剪貼簿，再用預設瀏覽器開啟產生的網址。

預設手勢範例（均預設右鍵觸發；不同手勢可綁定不同按鍵）：

| 手勢 | 動作 |
|------|------|
| ↑ | Mission Control（⌃↑） |
| ↓ | 應用程式視窗（⌃↓） |
| ↓← | 縮到最小視窗 |
| ↓→ | 關閉視窗 |
| ↑→ | 開啟 Safari |
| →← | 播放 / 暫停 |
| ↑← | 開啟 GitHub |

## 設定檔

路徑：

```text
~/Library/Application Support/StrokeMouse/gestures.json
```

日常可用 **設定 → 手勢** 多選後匯出 / 匯入 JSON 包。整庫可複製上述檔案備份或手動編輯（需保持結構合法）。設定頁可「在 Finder 中顯示」。

含螢幕邊緣「右鍵手勢」的手勢庫、匯出和備份使用手勢設定 **v7**；其餘設定中，「使用選取文字」需要 **v6**，最大化視窗需要 **v5**，系統動作和拖曳捲動需要 **v4**，Fn 快捷鍵需要 **v3**，其他設定使用 **v2**。舊格式仍可讀取，舊版本無法讀取較新的格式。

系統動作支援指揮中心、應用程式視窗和上一個 / 下一個空間，預設使用與 macOS 一致的 ⌃↑ ⌃↓ ⌃← ⌃→，可在動作編輯器中錄製其他快速鍵或回復預設，並需與系統設定保持一致；編輯器會讀取「系統設定 › 鍵盤 › 鍵盤快速鍵 › 指揮中心」，對應的系統快速鍵已關閉或與此處不一致時會提示，並可點選「改用系統快速鍵」採用系統設定，StrokeMouse 不會修改系統設定；使用預設快速鍵但系統中已關閉該快速鍵時，執行會提示錯誤而不是靜默無效；應用程式視窗先啟動鎖定的應用程式 / 視窗，指揮中心和空間切換作用於目前桌面，不啟動鎖定的視窗；這些是離散命令，不提供原生四指連續動畫。

開始錄製快捷鍵前請先鬆開所有修飾鍵，再依希望回放的順序依序按鍵；Fn 需實際按下，在系統設定中改為 Fn 的按鍵（如大寫鎖定鍵）也可以，放開大寫鎖定鍵後大寫鎖定可能仍維持開啟。

## 技術棧

- Swift / SwiftUI（macOS 14+）
- 輕量 MVVM + Service
- `CGEventTap` 全域滑鼠 / 修飾鍵事件
- `dlopen` / `dlsym` 動態載入 `MultitouchSupport`（實驗性觸控手勢，不靜態連結）
- JSON 設定持久化
- [LaunchAtLogin-Modern](https://github.com/sindresorhus/LaunchAtLogin-Modern) 登入時啟動
- [Sparkle](https://github.com/sparkle-project/Sparkle) 簽署校驗與應用內更新
- XcodeGen 管理專案

## 授權與免責

本專案採用 [GNU Affero General Public License v3.0 (AGPL-3.0)](./LICENSE) 開源。

本機工具，全域事件與指令碼動作具有系統級能力。請僅新增你信任的 Shell / AppleScript。作者不對誤操作或權限濫用負責。
