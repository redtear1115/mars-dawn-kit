# 研究：以 anthropics/rattle 改寫 mars-dawn-kit 能否增速（kit #321）

日期：2026-12-19。分支：`exp/321-rattle-perf`（基於 `origin/main` `dc9eb23`，0.8.0 之後）。實驗分支，不合併。

## 1. 結論與建議

**不建議用 Rattle 改寫 kit。** 兩個獨立理由，任一個都足以否決。

1. **Rattle 在這台 Mac 上沒有可用的產物。** 它只支援 x86-64 Linux（ELF、musl、需要 AVX2）。Mini 是 arm64 macOS。它編不出 Mach-O，也沒有給 Swift 連結的 `.a` / `.dylib` 路徑。官方沒有預編譯檔，從原始碼自舉要 4 到 6 小時、32 GiB 記憶體、Bazel、Linux。README 自己寫「Research preview. Not maintained」，並警告不可用於部署。
2. **就算能用，也沒有東西可加速。** kit 的匯出時間幾乎都花在 WebKit 與 AppKit 列印，不在 kit 自己的 Swift 程式。純 Swift 的 Markdown → HTML 階段只占一次匯出的 0.04% 到 2.7%。把它變成 0 秒，整體最多快 2.7%。

**PoC：未做，因為前提不成立。** 沒有可編譯、可呼叫的最小原型，不是沒試。證據見第 5 節。

**真正的熱點（實測）和替代增速建議見第 6 節。** 前三項：

1. Mermaid 首次載入／渲染約 350 ms，占含圖文件匯出的約 80%（實測）。先查清楚是載入還是計時，再決定怎麼省。
2. Handbook 版面跑兩次分頁，占 45 頁文件約一半時間（實測）。
3. 支援一次匯出多個檔，省掉每個檔約 220 ms 的冷啟動（實測差距）。這是產品介面變動，要 Ray 決定。

預設下一步：不開改寫票。第 6 節的項目由 Paula／Ray 決定要不要開新票。這份報告不替他們決定。

## 2. 環境與可重現步驟

| 項目 | 值 |
|---|---|
| 機器 | Mac mini，`sysctl -n machdep.cpu.brand_string` = Apple M4 Pro，12 核，48 GiB |
| 系統 | macOS 27.2.1（26B131） |
| 工具鏈 | Apple Swift 6.4.4（swift-driver 1.168.6），target arm64-apple-macosx27.2.0 |
| 組態 | Release（`-c release`）。Debug 不當依據 |
| 負載 | 開始時 `uptime` load average 2.41 / 2.52 / 2.28；CLI 量測期間 2.4 到 2.7。Mini 上同時有 Codync 在跑，不是空機 |
| 程式 | `origin/main` `dc9eb23` + 本分支新增的 `bench/`、`Sources/marsdawn-bench/`、`Package.swift` 多一個 target |

原始輸出：`bench/results/2026-12-19-mini-m4pro.txt`。

```sh
# 在 worktree 根目錄
swift build -c release --product marsdawn --product marsdawn-bench     # 約 35 秒（含依賴）

# A. CLI 端到端（每個文件 1 次暖身丟棄 + 7 次計時）
python3 bench/cli_bench.py --runs 7 --out /tmp/cli.json   # --bin 可指定其他 marsdawn

# B. 同一程序內分階段（render 30 次、匯出 8 次；第 1 次為冷）
.build/release/marsdawn-bench Tests/MarsDawnExportTests/Corpus/manual-long-en/document.md manual 30 8

# C. 階段耗時（kit 已埋的 os_signpost：template / render / push / waitForContent / paginate）
xctrace record --instrument os_signpost --output sp.trace --launch -- \
  .build/release/marsdawn-bench <doc.md> <document|manual|handout> 3 6
xctrace export --input sp.trace --xpath '/trace-toc/run[@number="1"]/data/table[@schema="os-signpost"]' > sp.xml   # 表名以 --toc 為準
python3 -I bench/tools/signposts.py sp.xml

# D. 全機 CPU 取樣（主程序與 WebContent 一起看）
python3 -I bench/tools/run_alltraces.py <doc.md> manual ap.trace 20s   # 先起 xctrace，6 秒後跑 bench（render 5 次、匯出 20 次）
xctrace export --input ap.trace --xpath '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]' > tp.xml   # 表名以 --toc 為準
python3 -I bench/tools/prof.py tp.xml
```

`marsdawn-bench` 只用 kit 的公開 API（`MarkdownRenderer.renderResult`、`DocumentExporter.exportPDF`），不改任何 kit 原始碼。

### 代表性工作負載

直接用 repo 現成的 PDF corpus（`Tests/MarsDawnExportTests/Corpus/`），因為它是 kit 自己的回歸語料，涵蓋各版面。

| 名稱 | 大小 | 版面 | 為何選它 |
|---|---|---|---|
| mixed-real | 655 B | document | 最小的真實文件（含 2 張 Mermaid、CJK、表格、程式碼）：量固定成本 |
| blocks | 9 KB | document | 程式碼、表格、數學、各種區塊 |
| handout-en | 4 KB | handout | 1 張 Mermaid + 數學，handout 版面 |
| manual-en | 24 KB | handbook | 18 頁，封面、目錄、頁碼 |
| manual-long-en | 79 KB | handbook | 45 頁，純文字，最長的語料 |
| doc3 / doc10 | 237 KB / 789 KB | document | 把 manual-long-en 內文重複 3／10 次，看隨大小的變化 |

## 3. Baseline（實測）

### 3.1 CLI 端到端（`marsdawn export`，含程序啟動）

來源：`bench/cli_bench.py --runs 7`。表中是 7 次的中位數與範圍，單位秒。

| 工作負載 | 頁數 | 中位數 | 最小–最大 | 標準差 | CLI 程序 CPU | CLI 峰值記憶體 |
|---|---|---|---|---|---|---|
| mixed-real | 2 | 0.641 | 0.633–0.647 | 0.005 | 0.11 s | 102 MB |
| blocks | 5 | 0.399 | 0.394–0.402 | 0.002 | 0.13 s | 94 MB |
| handout-en | 4 | 0.668 | 0.659–0.678 | 0.006 | 0.13 s | 102 MB |
| manual-en | 18 | 0.401 | 0.399–0.404 | 0.002 | 0.18 s | 100 MB |
| manual-long-en | 45 | 0.616 | 0.602–0.625 | 0.007 | 0.32 s | 112 MB |

CPU 與記憶體只算 CLI 程序（`/usr/bin/time -l`）。WebKit 的 WebContent／GPU／Networking 是別的程序，不在內。

### 3.2 同一程序內：冷與暖

來源：`marsdawn-bench ... 30 8`。第 1 次匯出為冷（含建立 WebContent 程序），後 7 次為暖。單位 ms。

| 工作負載 | Swift render（中位數，30 次） | 匯出 冷 | 匯出 暖（中位數） | 暖 最小–最大 | render 占暖匯出 |
|---|---|---|---|---|---|
| mixed-real | 0.16 | 664.3 | 433.8 | 431.8–437.6 | 0.04% |
| blocks | 3.38 | 354.7 | 204.1 | 198.5–208.3 | 1.7% |
| handout-en | 1.45 | 621.7 | 465.5 | 459.0–474.7 | 0.3% |
| manual-en | 1.08 | 341.0 | 195.7 | 192.9–204.5 | 0.55% |
| manual-long-en | 2.78 | 540.2 | 398.3 | 397.3–404.1 | 0.7% |

隨大小成長（同上，document 版面）：

| 大小 | render | 匯出 暖（中位數） | render 占比 |
|---|---|---|---|
| 79 KB（45 頁，handbook） | 2.78 ms | 398.3 ms | 0.7% |
| 237 KB（99 頁） | 8.49 ms | 347.7 ms | 2.4% |
| 789 KB（330 頁） | 26.46 ms | 970.0 ms | 2.7% |

Swift render 約 33 µs／KB，線性。匯出時間由頁數與 WebKit 主導。

### 3.3 測試套件時間（不是效能基準）

`swift test -c release --no-parallel`（含 build）一次：8 分 59 秒，1581 個測試全過。四個 test run 依序為 0.08 s、270.7 s、132.0 s、23.9 s。開跑時 load average 10.4（測試一起跑其他東西），所以只當「全套要多久」的參考，不可拿來比速度。

## 4. 熱點分析（實測）

### 4.1 一次暖匯出的時間分段（manual-long-en，handbook，398 ms）

來源：`xctrace` os_signpost（C 步驟），6 次匯出，暖中位數。

| 階段 | 時間 | 占比 | 說明 |
|---|---|---|---|
| template（載入預覽頁、建 WebView） | 54 ms | 14% | 第 1 次 80 ms |
| render（Swift Markdown → HTML） | 3.1 ms | 0.8% | 這是 Rattle 唯一碰得到的階段 |
| push（把 HTML 送進頁面） | 2.6 ms | 0.7% | |
| waitForContent（等圖、字型、數學） | 約 4 ms（每次 1.9，共 2 次） | 1% | 無 Mermaid |
| paginate（WebKit 列印分頁） | 約 190 ms（2 次，各約 95） | 約 48% | handbook 先跑一遍求頁碼，再跑一遍成品 |
| 其餘（建 WebContent、規則表、頁面 JS、蓋頁尾、字元對照修復、讀回 PDF 等） | 約 145 ms | 約 36% | 由差值算出（398.3 減上列各項），未再細拆 |

含圖文件（document／handout 版面）的差別在 waitForContent：

| 工作負載 | template | render | push | waitForContent | paginate |
|---|---|---|---|---|---|
| mixed-real（2 張 Mermaid） | 57.0 | 0.3 | 6.0 | **347.4** | 21.5 |
| handout-en（1 張 Mermaid + 數學） | 55.8 | 1.7 | 4.0 | **351.5** | 22.3 |
| blocks（無實際圖） | 54.3 | 3.6 | 15.4 | 66.4 | 44.9 |

1 張圖和 2 張圖都約 350 ms，所以主要是固定成本，不是每張圖的成本。`mermaid.min.js` 有 5.5 MB，首次遇到圖才載入（`preview.js` 的 `mermaidState` 從 `unloaded` 到 `ready`）。350 ms 裡有多少是載入與解析、多少是輪詢的 50 ms 睡眠（`DocumentExporter.waitForContent`），**我沒有拆開**，列為未驗證。

manual-en 的 signpost 那次取樣被其他負載干擾（paginate 166 到 974 ms），不採用。它的總時間仍以 3.2 節為準。

### 4.2 CPU 在誰身上（manual-long-en，20 次匯出，`xctrace` Time Profiler，全機取樣）

來源：D 步驟。取樣窗 11.3 s，包含 5 次 render 與 20 次匯出；全機取樣，另有 WindowServer 等其他程序，表中只列 kit 相關程序。

| 程序 | CPU | 說明 |
|---|---|---|
| marsdawn-bench（Swift 主程序） | 5027 ms，約 251 ms／次 | |
| WebContent（每次匯出一個，共 20 個） | 4236 ms，約 210 ms／次 | 無符號，只能看到總量 |
| WebKit GPU | 約 106 ms | |

每次匯出約 460 ms CPU，牆鐘約 405 ms，平均只用到約 1.1 個核心。兩個程序大多是接力，不是並行。

**主程序 5027 ms 的去向**（inclusive，同一取樣）：

| 項目 | 占主程序 CPU | 性質 |
|---|---|---|
| `CGPDFScannerScan`／`PDFPage drawWithBox:toContext:`（38%） | 43% | Apple 框架：解析並重畫 PDF 頁 |
| `NSConcretePrintOperation` 逐頁輸出（`_renderCurrentPageForPrintOperation`） | 32% | AppKit 列印。與上一列的堆疊有重疊，不可相加 |
| `DocumentExporter.runManual` | 47% | handbook 的兩段流程 |
| `ManualLayout.place`（含 `FooterPage.draw`） | 22%（頁尾 12.5%） | kit 自己的程式，但時間花在 CoreGraphics 重畫頁面 |
| `ToUnicodeRepair.repairFile` | 4.5% | kit 自己的程式；英文文件也要掃整份 PDF |
| `PreviewWKWebView.load` | 5.2% | 主執行緒等頁面載入 |
| deflate（libz） | 10% | 重新壓縮 PDF 內容 |
| `MarkdownRenderer` | 1.5% | |

結論：kit 自己寫的 Swift 邏輯裡，沒有一段是計算密集的。時間花在 CoreGraphics／PDFKit／AppKit 列印與 WebKit。換語言不會讓這些變快。

### 4.3 純 Swift render 階段內部（789 KB 文件，render 150 次）

來源：`xctrace` Time Profiler，只看 render 呼叫路徑的取樣。比例是約略值（部分堆疊被內嵌）。

| 項目 | 占比 |
|---|---|
| `HTMLVisitor`（swift-markdown AST → HTML） | 約 66% |
| `SplitSource.init`（腳註與數學預掃描） | 約 16%（其中 `FootnoteExtractor.extract` 約 16%；葉節點可見 `MarkdownRenderer.leaks` 內的 `memmem`） |
| `ContentLanguage.detect`（葉節點為 `isMostlyKana` 內 `unicodeScalars` 迭代） | 約 3% |
| cmark 解析 | 數 %（未細量） |

若有人要動這一段，標的是 `HTMLVisitor` 和 `FootnoteExtractor` 的字串掃描，用純 Swift 改就行（例如用 `utf8` 而不是 `unicodeScalars` 迭代）。但整體收益上限 2.7%。

## 5. Rattle 實查

來源：`gh repo view anthropics/rattle`、clone 到 `/tmp/321-rattle/src`（全新空目錄，不在 kit worktree 內）。外部 repo 當不可信資料：只讀文件與原始碼，**沒有執行它的任何腳本或 build 指令**。

### 5.1 定位與成熟度

| 項目 | 事實 | 來源 |
|---|---|---|
| 是什麼 | 類 Rust、帶依賴型別的語言；目標是端到端驗證到執行檔的位元組。附 AnTT（證明助理）與 x86 模型（Lean） | `README.md` 開頭 |
| 版本 | commit `3237c1496bb7566637d2bacf51c67d8c984d4e56`（2026-12-17），歷史只有 1 個 commit「Initial release」；無 release／tag | `git log`、`gh release list`（空） |
| 建立／更新 | 2026-12-17 建立，同日最後推送 | `gh repo view` |
| 維護狀態 | 「Research preview. Not maintained and not accepting contributions.」 | `README.md` 第 3 行 |
| 安全 | 「not security audited, so it should not be used for deployment」；AnTT 與 Rattle「have known holes」，請勿用於 production | `README.md` 警告框與 Security considerations |
| 語言（GitHub 判定） | Rust（實際編譯器以 Rattle 自身寫成，自舉自 AnTT） | `gh repo view`、`rattle/README.md` Bootstrapping |
| 星數 | 11,428（不代表成熟度） | `gh repo view` |
| 缺的語言／標準函式庫功能 | 無 `static mut`、`union`、`repr(packed)`、`asm!`、`core::arch`、`include_bytes!`、過程巨集、build script、套件管理；`std` 缺罕見方法，「can't start a process」；`os::linux` 只有部分系統呼叫 | `rattle/docs/GUIDE.md` 的 What is missing |

### 5.2 授權

- Rattle：Apache License 2.0，Copyright 2026 Anthropic PBC（`LICENSE`、`gh repo view` 的 `licenseInfo.key = apache-2.0`）。
- kit：同樣 Apache-2.0（kit `LICENSE`、`NOTICE`）。授權本身相容，專有或商用散佈沒有授權面的障礙。
- 但「`The code is under the Apache License 2.0, except where a folder's NOTICE or license file says otherwise`」（`README.md` License 節）。第三方移植碼（memchr、Unicode 資料、lean-zip 等）各有授權，見 `rattle/NOTICE`、`antt/NOTICE.md`。若真要散佈產物，要逐項核。
- 授權不是這張票的卡點。

### 5.3 arm64 macOS 工具鏈

| 需求（來源） | Mini 現況 | 結果 |
|---|---|---|
| 產出：x86-64 Linux 執行檔，無 glibc（`README.md`「lowers MIR into an x86 Linux executable」、Open questions「currently only support x86-64 Linux with no glibc」） | arm64 macOS，Mach-O | **無法產出可在 macOS 載入的檔案** |
| 「Rattle only supports x86-64 Linux」（`rattle/README.md` Limitations） | | 同上 |
| 處理器假設 x86-64-v3、Linux 6.18（`rattle/docs/THREAT_MODEL.md` 第 33 行） | M4 Pro | 不符 |
| 建置：Linux x86-64 + AVX2、16 GiB、約 10 GB 碟、gcc、Bazelisk（`rattle/README.md` Getting started） | 無 `bazel`；`which` 找不到 | 缺 |
| 從原始碼自舉：4 到 6 小時（12 核、32 GiB）、rustup、Bash 4.4+、GNU coreutils、`x86-model`（`rattle/README.md` Building from source） | 有 rustup；48 GiB 夠；Bash 與 coreutils 版本未查 | 缺 Linux 與 Bazel；要 4 到 6 小時 |
| Rust 工具鏈 `nightly-2026-08-15` + `x86_64-unknown-linux-musl` target（`antt/rust-toolchain.toml`、`rattle/README.md`） | 只有 Homebrew 的 rustc 1.99.1 stable，target 僅 `aarch64-apple-darwin` | 缺 |
| 測試：90 與 45 分鐘、100 GB 碟（`rattle/README.md` Testing） | 可用空間 112 GB | 勉強 |
| 預編譯 `rattle` 執行檔 | 無 release，`gh release list` 空 | 無 |
| 即使 `rattle build --unproved`（跳過證明）也要先有編譯器 | | 一樣需要先自舉 |
| 能跑 x86 Linux 的環境 | `docker` CLI 有，但 daemon 沒開（`docker info` 連不到 socket）；沒有 qemu／lima／orbstack | 缺 |

要在這台 Mini 上試，得先裝 Linux x86-64 環境（VM 或遠端機）加 Bazelisk 加 nightly Rust。這違反派工限制（不裝全域工具鏈），我沒有裝。Rosetta 是否能在 Linux VM 內跑 AVX2，我**沒有驗證**。就算能跑，產物仍是 ELF，下一小節說明為何到不了 Swift。

### 5.4 Swift／C ABI 整合

Rattle 有 C ABI：`unsafe extern "C"` 匯入、`#[unsafe(no_mangle)] pub extern "C" fn` 匯出，簽章限數值、指標、`#[repr(C)]` 結構（`rattle/compiler/backend/abi/ffi/README.md`）。語言層面可做。卡在下面幾點：

1. **連結模型是 ELF 專用。** 「Library」節要求沒有 `main` 的 crate 經 `rattle_exports` 與 `rattle_join` 接到一個「image」（可執行檔或「any shared object that stays loaded」），用 `-z nodelete` 連結，建構子放在 `.init_array`。這些是 Linux 動態連結器的語意，不存在於 Mach-O。
2. **不是一個給 Swift 連結的靜態庫。** 產物是把 Rattle 程式併進外部 image 的整個執行檔，「An executable that isn't joined dies before its `main`」。SwiftPM 無從把它當 `systemLibrary` 或 binary target 引入。
3. **有 FFI 就沒有證明。** 「A program that foreign code calls into needs `proved = False`」、「Calls to C take their declared contract as an axiom, and no theorem covers the resulting executable」（`rattle/docs/REFERENCE.md` 第 523 行、`GUIDE.md` 第 280 行）。也就是用在 kit 這種「被 Swift 呼叫」的位置，Rattle 的核心賣點（驗證）就用不上，剩下一個不維護的研究型編譯器。
4. **每個共享物件各有一個堆。** 跨邊界要由配置方釋放，「Nothing catches a free through another」。Swift 與 Rattle 之間搬 `String`／HTML 要自己處理所有權。
5. **資料搬運。** 邊界只收數值、指標、切片（兩個參數）、`repr(C)` 結構。Markdown 輸入可以用指標加長度傳；輸出 HTML 要回傳緩衝區所有權。可做，但被 1、2 擋住，沒有意義去量。
6. **函式庫成熟度。** `std` 缺 `String` 以外的許多東西、沒有套件管理。swift-markdown／cmark-gfm（kit 現用）要自己重寫或移植，不是換語言改幾個函式。

### 5.5 PoC 狀態

**未做。** 理由：沒有任何能在這台機器上產出可呼叫成品的路徑（5.3 與 5.4 的 1、2）。我沒有編譯 Rattle，也沒有試著繞（例如交叉編譯或 VM），因為繞過去的成品仍是 Linux ELF，kit 要的是 macOS 上由 Swift 呼叫的函式。

## 6. 替代增速建議（依預估收益排序）

「實測」是這份報告量到的數字。「推估」是我用這些數字算的上限，**沒有做過實驗驗證**。

| 序 | 項目 | 依據 | 預估收益 | 風險 | 備註 |
|---|---|---|---|---|---|
| 1 | **查清 Mermaid 的 350 ms**：先用 Safari Web Inspector 或 JS 計時分出載入、解析、渲染；再考慮頁面載入時就預先載入 `mermaid.min.js`（只在文件有 `mermaid` 區塊時），並把 `waitForContent` 的 50 ms 輪詢縮短 | 實測：含圖文件 waitForContent 約 350 ms，占暖匯出約 75% 到 80%，且 1 張與 2 張圖幾乎一樣 | 推估：預載可與 template（約 55 ms）重疊，省數十 ms；縮短輪詢平均省約 25 ms。若 350 ms 是固定計時而非載入，收益可能大很多。先量再說 | 低到中；要保持匯出頁的 CSP／硬化測試（`ExportWebHardeningTests`）不變 | 純 kit 內小改動 |
| 2 | **Handbook 兩次分頁**：第 1 次只為算頁碼與目錄。研究能否用較便宜的量測取代第 1 次完整列印 | 實測：manual-long-en 的 paginate 2 次共約 190 ms，占 48% | 推估：最多省約 90 ms（約 23%） | 高：頁碼、目錄、PDF 書籤與 golden PDF 都會牽動 | 只影響 handbook／handout 版面 |
| 3 | **一次匯出多個檔**（`marsdawn export a.md b.md`，或常駐程序）共用 WebContent 與已載入的 Mermaid | 實測：manual-long-en CLI 0.616 s、程序內冷 0.540 s、暖 0.398 s，所以程序啟動約 76 ms，第 1 次匯出的一次性成本約 142 ms，合計約 218 ms（35%） | 實測差距：第 2 個檔起每個省約 220 ms | 中：CLI 的 `--json` 結構有外部讀者（`additionalProperties: false`），多檔輸出要設計 | **介面變動，要 Ray 決定** |
| 4 | **頁尾用附加內容串流，不重畫整頁**（`ManualLayout.place`／`FooterPage.draw`） | 實測：主程序 CPU 的 22%（頁尾 12.5%）、整體 CGPDFScanner 43% | 推估：每次約 30 到 50 ms | 中到高：字型、ToUnicode、golden PDF | 只影響 handbook／handout |
| 5 | `ToUnicodeRepair` 先快速判斷「PDF 有沒有部首目的地」，沒有就不展開所有串流 | 實測：英文文件也占主程序 CPU 4.5%（約 11 ms／次） | 推估：約 10 ms | 低，但 `repair` 的 `keep` 集合為空時仍會改寫，不能單看原文是否含 CJK | |
| 6 | Swift render 階段的字串掃描（`FootnoteExtractor`、`leaks`／`memmem`、`ContentLanguage` 的 `unicodeScalars` 迭代） | 實測：render 只占 0.04% 到 2.7% | 推估：render 階段快 20% 也只換回整體不到 1% | 低 | 只有大量處理 700 KB 以上文件才有感；不建議為此動手 |

若 Ray 仍想要「原生語言重寫熱點」：第 4 節的數字說明，值得原生化的程式碼不存在（時間都在 Apple 框架與 WebKit）。要試也該用現成的 Rust（Mini 已有 rustc 1.99.1，`aarch64-apple-darwin`）加 C ABI 靜態庫，而不是 Rattle。這同樣只能影響第 6 項，所以也不建議。

## 7. 未知與限制

- 沒有編譯或執行 Rattle 的任何部分。5.3 的「缺」都是檢查現有工具（`which`、`rustup target list --installed`、`docker info`）與讀文件的結果，沒有真的去裝再失敗。
- Rosetta 在 Linux VM 中對 AVX2 的支援：未驗證。
- Mermaid 350 ms 的組成（載入、解析、渲染、輪詢睡眠各占多少）：未量。
- WebContent 的 CPU 取樣沒有符號，只能看總量，不能說 WebKit 內部哪個函式最熱。
- 「其餘約 145 ms」（4.1 節）由差值算出，沒有再細拆。
- 只量了 Mini（M4 Pro、macOS 27.2.1）一台，單日單次。沒有量 Intel、也沒有量 MBA。
- 負載不是空機。CLI 量測期間 load average 約 2.4 到 2.7。標準差都小於 7 ms，但絕對值仍可能隨機器忙碌程度偏高。
- 測試套件那次 load average 10.4，只當參考。
- CPU 取樣（Time Profiler）本身會讓程序變慢，比例可信，絕對時間以 3.2 節為準。
- 沒跑 `.github/scripts/swiftlint-strict.sh`：Mini 沒有 `swiftlint`。這個分支不合併，`Sources/marsdawn-bench` 只用於實驗，不會進 `main`。若有人要把它帶進 `main`，要先過 lint。
- 沒量 PNG 匯出（`--format png`）、主題預覽、資料文件預覽等其他路徑。

## 8. 引用來源

- anthropics/rattle：https://github.com/anthropics/rattle ，commit `3237c1496bb7566637d2bacf51c67d8c984d4e56`（2026-12-17）。檔案路徑相對於 clone 根目錄：`README.md`、`LICENSE`、`NOTICE`、`rattle/README.md`、`rattle/docs/GUIDE.md`、`rattle/docs/REFERENCE.md`、`rattle/docs/THREAT_MODEL.md`、`rattle/compiler/backend/abi/ffi/README.md`、`rattle/MODULE.bazel`、`antt/rust-toolchain.toml`。
- kit 原始碼（本分支）：`Sources/MarsDawnExport/DocumentExporter.swift`（`prepare`、`waitForContent`、`run`、signpost）、`Sources/MarsDawnExport/ToUnicodeRepair.swift`、`Sources/MarsDawnExport/ManualLayout.swift`、`Sources/MarsDawnKit/MarkdownRenderer.swift`、`Sources/MarsDawnKit/Resources/Preview/vendor/mermaid.min.js`（5,575,485 bytes）。
- 本分支的量測工具與原始數據：`bench/cli_bench.py`、`bench/tools/`、`bench/results/2026-12-19-mini-m4pro.txt`、`Sources/marsdawn-bench/main.swift`。
