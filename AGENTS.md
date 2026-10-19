# AGENTS.md — Architecture & Engineering Constitution for GlucyScope

## 1. Mission Statement
**GlucyScope** is a native macOS 14+ (`Sonoma` / `Sequoia`) menu bar utility and telemetry workbench for high-frequency Continuous Glucose Monitoring (CGM) streams—specifically **Juggluco Web (`:17580/sgv.json`)** (1-minute Libre 2/3 streams), **Nightscout REST API v1/v3** (1m/5m streams + treatments), and **xDrip4iOS/Local** endpoints.

It replaces a legacy `xbar` + Python + `matplotlib` script (`glucose_advanced.py`) while preserving its high-signal visual layout and upgrading it to a 120Hz SwiftUI + Swift Charts native architecture with zero external dependencies.

## 2. Hard Technical Constraints
- **Platform:** macOS 14.0+ (`Swift 5.10+`, `@Observable`, `MenuBarExtraStyle.window`, `Charts`).
- **Zero External Dependencies:** Pure Apple frameworks only (`SwiftUI`, `Charts`, `AppKit`, `Foundation`, `CryptoKit`, `ServiceManagement`, `UserNotifications`, `OSLog`).
- **Concurrency:** Strict `@MainActor` isolation on observable UI state; background `actor` or structured async tasks for network polling, JSON disk I/O, and LTTB chart downsampling.
- **App Lifecycle:** Runs as a silent menu bar agent (`LSUIElement = true` / `.accessory` activation policy), automatically elevating to `.regular` or bringing windows to front (`NSApp.activate(ignoringOtherApps: true)`) when opening the **32-Day Workbench** or **Settings** windows.

## 3. Critical CGM Domain Rules & Math Specifications

### 3.1 Data Format & 1-Minute Cadence Awareness
- Raw JSON records from Juggluco and Nightscout ALWAYS store `sgv` in **mg/dL** (e.g., `86`, `181`) and `date` in **epoch milliseconds (`Int64`)** (e.g., `1791978360000`).
- Conversion constant: `MGDL_TO_MMOL = 18.0` (`mmol = sgv / 18.0`).
- **Cadence Detection:** Juggluco Libre streams arrive every **60 seconds (1,440 readings/day)**, whereas standard Dexcom/Nightscout streams arrive every **300 seconds (288 readings/day)**.
  - NEVER assume `count=288` equals 24 hours.
  - Cold-start 24h fetch MUST request `count=1500` (to cover 24 hours of 1-minute data).
  - Deep 32-day fetch MUST request `count=46500` (or paginate via `find[date][$gt]=...` on Nightscout).
  - Regular 15-second incremental poll MUST calculate `missingMinutes = max(30, Int(Date().timeIntervalSince(lastReadingDate) / 60.0) + 10)` and request `count = min(46500, missingMinutes)` so sleep/wake gaps are seamlessly backfilled!

### 3.2 Clinical Trend Velocity (OLS Linear Regression)
- Juggluco's `/sgv.json?brief_mode=Y` sets `"direction": ""` and `"delta": 0.0`.
- Do NOT determine trend arrows from raw 1-minute tick differences (`curr - prev`), which suffer from sensor quantization noise.
- Instead, compute the **Ordinary Least Squares (OLS) linear regression slope** $m$ (in $\text{mmol/L per minute}$) across all readings within `[t_latest - 6 minutes, t_latest]`:
  - If $\ge 2$ readings exist in the last 6 minutes, compute $m = \frac{\sum (t_i - \bar{t})(y_i - \bar{y})}{\sum (t_i - \bar{t})^2}$ where $t_i$ is in minutes and $y_i$ is in $\text{mmol/L}$.
  - Map slope $m$ ($\text{mmol/L/min}$) to standardized arrows:
    - $m > +0.17$ ($> +3.0\text{ mg/dL/min}$): `"⇈"` (DoubleUp)
    - $m > +0.11$ ($> +2.0\text{ mg/dL/min}$): `"↑"` (SingleUp)
    - $m > +0.055$ ($> +1.0\text{ mg/dL/min}$): `"↗"` (FortyFiveUp)
    - $m < -0.17$ ($< -3.0\text{ mg/dL/min}$): `"⇊"` (DoubleDown)
    - $m < -0.11$ ($< -2.0\text{ mg/dL/min}$): `"↓"` (SingleDown)
    - $m < -0.055$ ($< -1.0\text{ mg/dL/min}$): `"↘"` (FortyFiveDown)
    - Otherwise: `"→"` (Flat)
  - If explicit Nightscout `direction` is non-empty (`"FortyFiveUp"`, etc.), use it as a fallback when fewer than 2 recent points exist.

### 3.3 Clinical Statistics Formulas
For any time window (`24h`, `7d`, `14d`, `30d`):
- `meanMmol`: Arithmetic mean of `mmol` values.
- `meanMgdl`: `meanMmol * 18.0`.
- `stdDevMmol`: Population standard deviation $\sigma = \sqrt{\frac{1}{N}\sum (x_i - \mu)^2}$.
- `eA1C` (ADAG Formula): `(meanMgdl + 46.7) / 28.7`.
- `gmi` (Glucose Management Indicator): `3.31 + (0.02392 * meanMgdl)`.
- `cv` (Coefficient of Variation %): `(stdDevMmol / meanMmol) * 100.0`.
- `tirTarget` (Personal Time-in-Range %): Percentage of readings within `[lowThreshold, highThreshold]` (default `3.4 ... 8.9 mmol/L`).
- `tirLow` / `tirHigh`: Percentage `< lowThreshold` and `> highThreshold`.

### 3.4 LTTB Downsampling + Extrema Preservation for Swift Charts
- Before passing an array of `GlucoseEntry` to a `Swift Charts` view, if `entries.count > maxPoints` (e.g. `360` for the Popover chart, `900` for the Workbench chart), downsample using **Largest-Triangle-Three-Buckets (LTTB)**.
- **Extrema Guarantee:** Always force-include the global Minimum and global Maximum `GlucoseEntry` of the visible timeframe into the downsampled array so the Min/Max callout annotations (`4.3`, `10.1`) never shift or disappear.

## 4. Visual & Interaction Design System

### 4.1 Adaptive Color Palette
- **Dark Mode:**
  - In-Range Curve & Fill: `#66D9EF` (Signature Cyan)
  - High Curve & Text (`> 8.8`): `#FFDC9E` (Warm Amber) | Reference High Line (`8.9`): `#FFDA8B`
  - Low Curve & Text (`< 3.6`): `#FF9999` (Soft Coral) | Reference Low Line (`3.4`): `#FF6666`
  - Primary Text: `#FFFFFF` | Secondary Text: `#AAAAAA` | Label Text: `#888888` | Grid: `#333333`
- **Light Mode:**
  - In-Range Curve & Fill: `#0088AA` (Deep Teal)
  - High Curve & Text: `#E69138` | Reference High Line: `#E69138`
  - Low Curve & Text: `#CC0000` | Reference Low Line: `#CC0000`
  - Primary Text: `#000000` | Secondary Text: `#555555` | Label Text: `#666666` | Grid: `#CCCCCC`

### 4.2 Smart Timestamp Compression (Sidebar List)
- Row 0 (most recent reading) is ALWAYS **bold/semibold** and displays full `HH:mm` (e.g., `21:33`).
- Rows `1...N` display `:mm` (e.g., `:32`, `:31`) UNLESS the calendar hour of Row `i` differs from Row `i - 1`, in which case Row `i` prints full `HH:mm` to anchor the hour change.