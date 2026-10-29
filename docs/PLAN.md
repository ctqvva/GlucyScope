You are the Lead macOS Architect building **GlucyScope**, a flagship native macOS 14+ (`Sonoma`/`Sequoia`) menu bar application and CGM telemetry workbench in Swift 5.10+, SwiftUI, and Swift Charts.

Read `AGENTS.md` carefully. Below is the complete architectural, mathematical, and UI specification. Implement every file in full with zero placeholders, `// TODO`s, or omitted logic, and include a `Package.swift` (plus an App bundle build script `build_app.sh`) so the app can be compiled and launched immediately from Terminal or Xcode.

---

## Architecture & File Manifest

```text
GlucyScope/
├── Package.swift
├── build_app.sh                         // Compiles release binary, creates GlucyScope.app bundle + Info.plist
├── Sources/GlucyScope/
│   ├── GlucyScopeApp.swift              // @main, MenuBarExtra(.window), Workbench Window, Settings Scene
│   ├── Models/
│   │   ├── GlucoseEntry.swift           // Codable model, unit conversion, OLS velocity & arrow engine
│   │   ├── GlucoseStats.swift           // 24h/7d/14d/30d eA1C, GMI, SD, CV%, TIR, and AGP percentile buckets
│   │   ├── Downsampler.swift            // LTTB algorithm + guaranteed Min/Max extrema preservation
│   │   └── AppConfiguration.swift       // User preferences, thresholds, Primary + Fallback endpoints
│   ├── Services/
│   │   ├── StorageManager.swift         // Atomic JSON persistence + automatic xbar history migration
│   │   ├── TelemetryClient.swift        // Primary LAN (Juggluco) + Fallback Cloud (Nightscout) fetcher
│   │   ├── AlertEngine.swift            // Native macOS notifications for Urgent Low, High, Rapid Fall
│   │   └── GlucoseStore.swift           // @Observable @MainActor state machine + smart gap-backfill timer
│   └── Views/
│       ├── Theme.swift                  // Adaptive Dark/Light hex palette & typography helpers
│       ├── MenuBarLabelView.swift       // Status bar item: value, arrow, optional 5m delta, stale indicator
│       ├── PopoverRootView.swift        // 720x330 split popover container + minimalist status footer
│       ├── PopoverChartView.swift       // Interactive curve, horizon pills, 20m forecast, range-drag ruler
│       ├── ReadingsStreamView.swift     // 1m/5m toggleable scrollable list, smart `:mm` timestamps, stats footer
│       ├── WorkbenchWindowView.swift    // 32-day pan/zoom timeline, AGP Modal Day ribbon, Daily Comparison
│       └── SettingsWindowView.swift     // Connection failover, thresholds, alerts, and JSON import/export
```

---

## Detailed Module Specifications

### Module 1: `Models/GlucoseEntry.swift` & Velocity Math
1. **JSON Schema Compatibility:**
   Must seamlessly decode both Juggluco (`/sgv.json?brief_mode=Y`) and Nightscout (`/api/v1/entries/sgv.json`) objects:
   ```swift
   public struct GlucoseEntry: Codable, Identifiable, Hashable, Sendable {
       public var id: Int64 { date }
       public let date: Int64          // Epoch milliseconds, e.g. 1791978360000
       public let sgv: Double          // Raw value in mg/dL, e.g. 86.0
       public var delta: Double?       // Often 0.0 in Juggluco
       public var direction: String?   // Often "" in Juggluco
       public var noise: Int?
       public var units_hint: String?
   }
   ```
2. **Computed Properties:**
   - `timestamp: Date` (`Date(timeIntervalSince1970: Double(date) / 1000.0)`)
   - `mmol: Double` (`sgv / 18.0`)
   - `formattedValue(useMmol: Bool) -> String` (`useMmol ? String(format: "%.1f", mmol) : String(format: "%.0f", sgv)`)
3. **Kinetic Velocity & Forecast Engine (`VelocityMetrics`):**
   Write a dedicated struct `VelocityMetrics` computed from `[GlucoseEntry]`:
   - Given a target entry at index `idx` in a chronologically sorted `[GlucoseEntry]`:
   - Collect all entries within `[target.date - 360_000, target.date]` (last 6 minutes).
   - Compute Ordinary Least Squares (OLS) slope `slopeMmolPerMin`:
     $$m = \frac{\sum (t_i - \bar{t})(y_i - \bar{y})}{\sum (t_i - \bar{t})^2}$$
     where $t_i = \text{Double}(\text{entry.date} - \text{first.date}) / 60000.0$ and $y_i = \text{entry.mmol}$.
   - Compute `delta5mMmol = slopeMmolPerMin * 5.0` and `tickDeltaMmol = target.mmol - previous.mmol`.
   - Compute `trendArrow`:
     - If `entries` in window $\ge 2$, map `slopeMmolPerMin` using the thresholds in `AGENTS.md` (`> 0.17` $\rightarrow$ `"⇈"`, `> 0.11` $\rightarrow$ `"↑"`, `> 0.055` $\rightarrow$ `"↗"`, `< -0.17` $\rightarrow$ `"⇊"`, `< -0.11` $\rightarrow$ `"↓"`, `< -0.055` $\rightarrow$ `"↘"`, else `"→"`).
     - Fallback: if only 1 point exists in window, check `direction` string or `tickDeltaMmol`.
   - **20-Minute Kinetic Forecast Generator:**
     - Using the 15-minute window prior to the latest entry, compute velocity $v$ ($\text{mmol/L/min}$) over the last 5 minutes and prior velocity $v_{\text{prev}}$ over the 5–15 minute window to estimate damped acceleration $a = \text{clamp}((v - v_{\text{prev}}) / 7.5, -0.015, +0.015)$.
     - Generate 4 forecast points at $+5, +10, +15, +20$ minutes ($\Delta t \in \{5, 10, 15, 20\}$) with exponential velocity damping ($\tau = 18\text{ min}$):
       $$\hat{y}(\Delta t) = y_0 + v \cdot \tau (1 - e^{-\Delta t / \tau}) + \frac{1}{2} a \cdot (\Delta t)^2 \cdot e^{-\Delta t / 12}$$

---

### Module 2: `Models/Downsampler.swift` (LTTB + Extrema Lock)
- Implement `Downsampler.lttb(_ entries: [GlucoseEntry], threshold: Int) -> [GlucoseEntry]`.
- When `entries.count <= threshold || threshold < 3`, return `entries`.
- Standard Largest-Triangle-Three-Buckets algorithm:
  - Always keep `entries.first!` and `entries.last!`.
  - Divide remaining entries into `threshold - 2` buckets.
  - For each bucket, select the point that forms the largest triangle area with the previously selected point and the average $(t, y)$ center of the next bucket:
    $$\text{Area} = \left| (t_A - t_C)(y_B - y_A) - (t_A - t_B)(y_C - y_A) \right|$$
- **Critical Extrema Guarantee:** Before returning, identify the exact `minEntry` and `maxEntry` (by `sgv`) in the original `entries` slice. If their `id`s are not in the downsampled result, insert them in chronological order so chart Min/Max annotations are 100% exact.

---

### Module 3: `Models/GlucoseStats.swift` (Clinical Stats & AGP Engine)
1. **`WindowStats` struct:**
   - Properties: `label: String`, `count: Int`, `meanMmol: Double`, `meanMgdl: Double`, `stdDevMmol: Double`, `eA1C: Double`, `gmi: Double`, `cvPercent: Double`, `tirInPercent: Double`, `tirLowPercent: Double`, `tirHighPercent: Double`.
   - Calculate for `24h` (`1` day), `7d` (`7` days), `14d` (`14` days), and `30d` (`30` days).
2. **`AGPBucket` struct (for the 32-Day Workbench Modal Day View):**
   - Divide the 24-hour day (`00:00` to `23:59`) into **96 buckets of 15 minutes each** (`minuteOfDay = hour * 60 + minute`, bucket index `0..<96`).
   - Group all historical readings from the selected period (`14d` or `30d`) into their corresponding time-of-day bucket.
   - For each bucket with data, compute percentiles: `p10`, `p25`, `p50` (median), `p75`, `p90` in display units.

---

### Module 4: `Services/StorageManager.swift` & `Services/TelemetryClient.swift`
1. **Automatic Legacy Migration (`StorageManager`):**
   - Primary storage path: `~/Library/Application Support/GlucyScope/glucose_history.json`.
   - On initialization, if the primary file does not exist or is empty, check these legacy `xbar` paths in order:
     1. `/Users/ctqwa/Library/Application Support/xbar/plugins/glucose_widget/glucose_history.json`
     2. `/Users/ctqwa/Library/Application Support/xbar/plugins/glucose_history.json`
     3. `~/Library/Application Support/xbar/plugins/glucose_widget/glucose_history.json`
   - If found, copy and merge its entries automatically into `GlucyScope/glucose_history.json` so the user starts with their complete historical data on first launch.
   - Deduplicate by `date` (`Int64`), sort ascending, prune entries older than `retentionDays` (default `32` days, configurable up to `90` days), and write atomically.
2. **Smart Failover & Gap-Backfill Networking (`TelemetryClient`):**
   - Support a **Primary Endpoint** (default `http://192.168.1.142:17580/sgv.json`, mode `.jugglucoWeb`) and an optional **Fallback Endpoint** (e.g., a remote Nightscout URL or Tailscale IP).
   - If the Primary Endpoint is a private LAN IP (`192.168.x.x`, `10.x.x.x`, `172.16-31.x.x`, or `localhost`), use a fast `3.0s` timeout. If it fails or times out and a Fallback Endpoint is configured, automatically query the Fallback Endpoint (`10.0s` timeout) and record `activeSource = .fallback` in the UI status bar.
   - **Dynamic Fetch Count (Fixing the 1-Minute 288 Bug):**
     - When `entries` is empty or holds `< 20` hours of span: fetch `count = 1500` (covers 25 hours of 1-minute readings).
     - On regular 15s timer ticks: compute `minutesSinceLast = Int(Date().timeIntervalSince(latest.timestamp) / 60.0)`. Request `count = clamp(minutesSinceLast + 15, min: 30, max: 1500)`. This guarantees that waking the Mac after an 8-hour sleep immediately backfills all 480 missed 1-minute readings in a single request!
     - When `fetchFullHistory()` is triggered (opening the Workbench window or clicking "Backfill 32d"): request `count = 46500`.

---

### Module 5: Elevated Popover UI (`Views/PopoverRootView.swift`, `PopoverChartView.swift`, `ReadingsStreamView.swift`)
1. **Dimensions & Vibrancy:**
   - Size: `width: 720, height: 330`.
   - Split ratio: Left Chart column `515pt` (`~72%`), subtle vertical divider (`1pt`, opacity `0.12`), Right Telemetry Stream & Stats column `185pt` (`~28%`).
2. **Interactive Left Chart (`PopoverChartView.swift`):**
   - **Top Overlay Bar:**
     - Left: Compact horizon pills `1h · 3h · 6h · 12h · 24h` (default `24h`, subtle translucent capsule, full opacity on hover).
     - Center/Right: Live magnetic hover readout pill (when hovering or dragging) showing:
       - On single hover: `19:38  ·  10.1 mmol/L ↗  ·  +0.4 (5m)`
       - On click-and-drag range selection (`startDate ... endDate`): `18:30 → 19:38 (1h 08m)  ·  Δ +5.8 mmol/L  ·  Min 4.3 / Max 10.1  ·  Mean 7.2`
   - **Curve Rendering (`Swift Charts`):**
     - Downsample visible points via `Downsampler.lttb(visibleEntries, threshold: 360)`.
     - Render `AreaMark` from `yStart: .value("Floor", 2.2)` to `yEnd: .value("Glucose", entry.displayValue)` with `.linearGradient` fill (`0.18` opacity at top tapering to `0.02` at `2.2`).
     - Render `LineMark` with `lineWidth: 1.8` and threshold-aware vertical gradient (`theme.low` below `3.4`, `theme.line` `#66D9EF` / `#0088AA` between `3.4` and `8.9`, and `theme.high` `#FFDA8B` above `8.9`).
     - Render `20-Minute Kinetic Forecast` as a subtle dashed `LineMark` (`dash: [3, 3]`, opacity `0.55`) extending from the latest reading if the latest reading is fresh (`< 10m` old).
     - Render dashed horizontal `RuleMark`s at `lowThreshold` (`3.4`) and `highThreshold` (`8.9`).
     - **Min & Max Callout Pins:** Plot a `PointMark` (`.circle`, size `36`, color `theme.refLow`) at the exact minimum and maximum readings in the active window, with `.annotation(position: .top)` for Max and `.annotation(position: .bottom)` for Min displaying the formatted value (`10.1`, `4.3`) in `10.5pt` medium monospaced font.
3. **Interactive Right Stream & Clinical Footer (`ReadingsStreamView.swift`):**
   - **Tiny Header Control:** Right-aligned subtle segmented pill `1m | 5m` (plus a hover hint).
     - In `1m` mode: shows consecutive readings from history.
     - In `5m` mode: filters history backward from the newest reading in ~5-minute steps (`>= 4.5` minutes apart) so 10 visible rows span ~45 minutes.
   - **10-Row Scrollable Viewport:**
     - Fits 10 rows at `14pt` monospaced font (`height: ~215pt`), matching the exact visual rhythm of the original plugin, while allowing trackpad scrolling through the last 60 entries.
     - Implements the exact **Smart Timestamp Compression** rule: Row 0 shows `HH:mm` in bold (`21:33`); row `i > 0` shows `:mm` (`:32`, `:31`) unless the calendar hour changed from row `i - 1`, in which case it prints `HH:mm`.
     - Hovering any row highlights that reading on the left chart with a glowing point and temporarily displays the 1m/5m delta badge.
   - **3px TIR Micro-Ribbon & Cycleable 2-Row Stats Footer:**
     - Render a `3pt` high rounded horizontal bar split proportionally into Low (`theme.refLow`), In-Range (`theme.line`), and High (`theme.refHigh`) for the last 24h.
     - Below it, render the two-row aligned tabular footer (`24h` and `7d`):
       - **Page 0 (Default):** `A1C 5.5%   SD 1.57` (and `7d` aligned underneath).
       - **Page 1 (Click to cycle):** `TIR 94%    CV 24%`
       - **Page 2 (Click to cycle):** `GMI 5.6%   Avg 5.4`

---

### Module 6: The 32-Day Telemetry Workbench (`Views/WorkbenchWindowView.swift`)
A standalone, resizable native macOS window (`1320 x 720` default) with a unified toolbar:
1. **Mode 1 — Continuous Pan/Zoom Timeline:**
   - Supports horizontal scrolling (`.chartScrollableAxes(.horizontal)`), quick range presets (`6h`, `12h`, `24h`, `3d`, `7d`, `14d`, `30d`), date picker jump, `Scroll` to pan X, `Shift+Scroll` to pan Y, and `Cmd+Scroll` / trackpad pinch to zoom continuously between 1 hour and 32 days.
   - Uses LTTB downsampling (`threshold: 900`) dynamically scoped to the visible X domain so zooming into a single day smoothly reveals every individual 1-minute reading dot.
   - Top KPI Ribbon showing live stats for the currently visible window (`Count`, `Mean`, `eA1C`, `GMI`, `SD`, `CV%`, `TIR 3.4–8.9%`, `TIR 3.9–10.0%`).
2. **Mode 2 — AGP (Ambulatory Glucose Profile) Modal Day:**
   - Plots the 96 15-minute time-of-day buckets (`00:00` to `24:00`) using `AreaMark` for the `10th–90th` percentile outer band (`opacity: 0.12`), `AreaMark` for the `25th–75th` interquartile band (`opacity: 0.28`), and `LineMark` for the `50th` percentile median curve.
3. **Mode 3 — Daily Overlay Comparison:**
   - Plots Today's curve (`00:00–24:00`) in bright Cyan alongside Yesterday's curve and the 7-day rolling average curve so the user can compare daily patterns directly.

---

### Module 7: `build_app.sh` (Zero-Xcode-GUI One-Step Builder)
Include an executable `build_app.sh` script that:
1. Runs `swift build -c release`.
2. Creates `GlucyScope.app/Contents/MacOS` and `GlucyScope.app/Contents/Resources`.
3. Generates a complete `Info.plist` with `LSUIElement = true`, `NSAppTransportSecurity` -> `NSAllowsLocalNetworking = true` and `NSAllowsArbitraryLoads = true` (so local HTTP Juggluco `http://192.168.1.142:17580` works out of the box without ATS blocks).
4. Ad-hoc codesigns the bundle (`codesign --force --deep --sign - GlucyScope.app`) so macOS Notification Center and Launch at Login permissions work cleanly.

Generate all files now in complete, compilable detail.