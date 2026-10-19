#!/bin/bash
"exec" "/Users/ctqwa/Library/Application Support/xbar/plugins/glucose_widget/venv/bin/python3" "$0" "$@"
import base64
import io
import json
import os
import sys
import time
import warnings
from datetime import datetime, timedelta

# Check args safely
interactive_mode = False
for arg in sys.argv:
    if "--interactive" in arg:
        interactive_mode = True
        break

import matplotlib

if interactive_mode:
    try:
        matplotlib.use("MacOSX")
    except:
        pass
else:
    matplotlib.use("Agg")

import matplotlib.dates as mdates
import matplotlib.pyplot as plt
import numpy as np
import requests

# Suppress specific warnings
warnings.filterwarnings("ignore", category=UserWarning, module="urllib3")

# Configuration
URL_BASE = "http://192.168.1.142:17580/sgv.json"
DATA_FILE = "glucose_history.json"
MGDL_TO_MMOL = 18.0

def fetch_data(count=50):
    try:
        url = f"{URL_BASE}?count={count}&brief_mode=Y"
        response = requests.get(url, timeout=10)
        response.raise_for_status()
        return response.json()
    except Exception as e:
        return []

def load_history():
    if os.path.exists(DATA_FILE):
        try:
            with open(DATA_FILE, "r") as f:
                return json.load(f)
        except:
            return []
    return []

def save_history(history):
    # Sort by date
    history.sort(key=lambda x: x["date"])
    # Keep only last 32 days
    cutoff = (datetime.now() - timedelta(days=32)).timestamp() * 1000
    history = [x for x in history if x["date"] > cutoff]

    with open(DATA_FILE, "w") as f:
        json.dump(history, f)

def calculate_stats(history_mmol):
    if not history_mmol:
        return {}

    now_ts = time.time() * 1000
    stats = {}

    for period_name, days in [("24h", 1), ("7d", 7)]:
        cutoff = now_ts - (days * 24 * 3600 * 1000)
        values = [x["sgv"] for x in history_mmol if x["date"] > cutoff]

        if values:
            std = np.std(values)
            mean_mmol = np.mean(values)
            mean_mgdl = mean_mmol * MGDL_TO_MMOL
            a1c = (mean_mgdl + 46.7) / 28.7
            stats[period_name] = (std, a1c)
        else:
            stats[period_name] = (None, None)

    return stats

def is_dark_mode():
    """Checks if macOS is in Dark Mode."""
    # 1. Check system defaults (Source of Truth)
    try:
        import subprocess
        result = subprocess.run(
            ["/usr/bin/defaults", "read", "-g", "AppleInterfaceStyle"],
            capture_output=True,
            text=True,
            timeout=2
        )
        if result.returncode == 0 and "Dark" in result.stdout:
            return True
        # Explicitly check for Light Mode (key does not exist)
        if result.returncode == 1:
            return False
    except:
        pass

    # 2. Secondary Check: osascript
    try:
        import subprocess
        result = subprocess.run(
            ["osascript", "-e", 'tell application "System Events" to tell appearance preferences to get dark mode'],
            capture_output=True,
            text=True,
            timeout=3
        )
        if result.returncode == 0:
            return "true" in result.stdout.lower()
    except:
        pass

    # 3. Default to Light if detection fails (Stale Env vars are dangerous)
    return False

def generate_graph(history_mmol, stats=None, interactive=False):
    # Ensure we start clean
    plt.close('all')

    if not history_mmol:
        return None

    # --- THEME COLORS ---
    dark_mode = is_dark_mode()
    
    if dark_mode:
        c = {
            "bg": "#1e1e1e",
            "text_main": "#ffffff",
            "text_dim": "#aaaaaa",
            "text_label": "#888888",
            "grid": "#333333",
            "line": "#66d9ef",
            "fill": "#66d9ef",
            "high": "#ffdc9e",
            "low": "#ff9999",
            "ref_high": "#ffda8b",
            "ref_low": "#ff6666",
            "cursor": "white",
        }
    else:
        c = {
            "bg": "#ffffff",
            "text_main": "#000000",
            "text_dim": "#555555",
            "text_label": "#666666",
            "grid": "#cccccc",
            "line": "#0088aa",
            "fill": "#0088aa",
            "high": "#e69138",
            "low": "#cc0000",
            "ref_high": "#e69138",
            "ref_low": "#cc0000",
            "cursor": "black",
        }

    # Determine timeframe
    hours_to_show = 720 if interactive else 24
    now_ts = time.time() * 1000
    cutoff_ts = now_ts - (hours_to_show * 3600 * 1000)
    plot_data = [x for x in history_mmol if x["date"] > cutoff_ts]

    if not plot_data:
        return None

    dates = [datetime.fromtimestamp(x["date"] / 1000) for x in plot_data]
    values = [x["sgv"] for x in plot_data]

    # Primary font
    plt.rcParams["font.family"] = "sans-serif"
    plt.rcParams["font.sans-serif"] = ["SF Pro Text", "SF Pro", ".AppleSystemUIFont", "Helvetica Neue", "Helvetica", "Arial", "sans-serif"]
    
    # Apply Colors
    plt.rcParams["figure.facecolor"] = c["bg"] if interactive else "none"
    plt.rcParams["axes.facecolor"] = c["bg"] if interactive else "none"
    plt.rcParams["savefig.facecolor"] = "none"
    plt.rcParams["text.color"] = c["text_main"]
    plt.rcParams["axes.labelcolor"] = c["text_dim"]
    plt.rcParams["xtick.color"] = c["text_dim"]
    plt.rcParams["ytick.color"] = c["text_dim"]

    # --- LAYOUT ---
    if interactive:
        fig = plt.figure(figsize=(16, 7), dpi=100)
        fig.subplots_adjust(left=0.01, right=0.99, top=0.99, bottom=0.08)
        ax = fig.add_subplot(111)
        ax_text = None
    else:
        fig = plt.figure(figsize=(13, 4.9), dpi=100)
        gs = fig.add_gridspec(1, 2, width_ratios=[3.2, 1.2], wspace=-0.15)
        ax = fig.add_subplot(gs[0])
        ax_text = fig.add_subplot(gs[1])
        ax_text.axis("off")

    # --- DRAW GRAPH ---
    line, = ax.plot(dates, values, color=c["line"], linewidth=1.5, marker="o", markersize=3 if interactive else 0, markerfacecolor=c["line"], markeredgecolor="none")
    ax.fill_between(dates, values, alpha=0.15, color=c["fill"])

    date_fmt = "%b %d %H:%M" if interactive else "%H:%M"
    ax.xaxis.set_major_formatter(mdates.DateFormatter(date_fmt))
    ax.grid(True, which="both", linestyle=":", linewidth=0.5, alpha=0.5, color=c["grid"])
    
    for spine in ax.spines.values():
        spine.set_visible(False)

    ax.axhline(y=3.4, color=c["ref_low"], linestyle="--", alpha=0.4, linewidth=1)
    ax.axhline(y=8.9, color=c["ref_high"], linestyle="--", alpha=0.4, linewidth=1)
    ax.set_ylim(bottom=2.2)

    if dates:
        if interactive:
            last_date = dates[-1]
            start_view = last_date - timedelta(hours=24)
            ax.set_xlim(start_view, last_date)
            ax.set_title("Glucose History (Scroll to Pan, Shift+Scroll Y-Pan, Cmd+Scroll Zoom)", color=c["text_dim"])
        else:
            ax.set_xlim(min(dates), max(dates))

    # High/Low Indicators
    if values:
        min_val = min(values)
        max_val = max(values)
        min_idx = values.index(min_val)
        max_idx = values.index(max_val)

        ax.plot(dates[min_idx], min_val, "o", color=c["ref_low"], markersize=4, zorder=10)
        ax.plot(dates[max_idx], max_val, "o", color=c["ref_low"], markersize=4, zorder=10)

        ax.annotate(f"{max_val:.1f}", (dates[max_idx], max_val), xytext=(0, 6), textcoords="offset points", ha="center", va="bottom", color=c["text_dim"], fontsize=10, fontweight="medium")
        ax.annotate(f"{min_val:.1f}", (dates[min_idx], min_val), xytext=(0, -12), textcoords="offset points", ha="center", va="bottom", color=c["text_dim"], fontsize=10, fontweight="medium")

    # --- STATIC LIST ---
    if not interactive and ax_text is not None:
        num_items = 10
        start_idx = max(0, len(history_mmol) - num_items)
        list_items = []
        for i in range(len(history_mmol) - 1, start_idx - 1, -1):
            if i < 0: break
            curr = history_mmol[i]
            trend = r"$\rightarrow$"
            if i > 0:
                prev_val = history_mmol[i - 1]["sgv"]
                diff = curr["sgv"] - prev_val
                if diff > 0.1: trend = r"$\nearrow$"
                elif diff < -0.1: trend = r"$\searrow$"
            
            dt = datetime.fromtimestamp(curr["date"] / 1000)
            time_str = dt.strftime(":%M")
            is_most_recent = i == len(history_mmol) - 1
            if is_most_recent: time_str = dt.strftime("%H:%M")
            elif i > 0:
                prev_dt = datetime.fromtimestamp(history_mmol[i + 1]["date"] / 1000)
                if dt.hour != prev_dt.hour: time_str = dt.strftime("%H:%M")
            
            val_color = c["text_main"]
            if curr["sgv"] < 3.6: val_color = c["low"]
            elif curr["sgv"] > 8.8: val_color = c["high"]
            
            list_items.append({"val": f"{curr['sgv']:.1f}", "trend": trend, "time": time_str, "color": val_color, "bold": is_most_recent})

        y_start_list = 0.965
        line_height = (0.99 - 0.15) / num_items

        for idx, item in enumerate(list_items):
            y_pos = y_start_list - (idx * line_height)
            fw = "bold" if item["bold"] else "normal"
            ax_text.text(0.4, y_pos, item["val"], color=item["color"], ha="left", va="top", fontsize=14, fontweight=fw, transform=ax_text.transAxes)
            ax_text.text(0.65, y_pos, item["trend"], color=c["text_dim"], ha="left", va="top", fontsize=14, fontweight=fw, transform=ax_text.transAxes)
            ax_text.text(1, y_pos, item["time"], color=c["text_dim"], ha="right", va="top", fontsize=13, fontweight=fw, transform=ax_text.transAxes)

        if stats:
            row_1_y, row_2_y = 0.08, 0.01
            ax_text.text(0.4, row_1_y, "24h", color=c["text_label"], ha="left", va="bottom", fontsize=10, transform=ax_text.transAxes)
            ax_text.text(0.4, row_2_y, "7d", color=c["text_label"], ha="left", va="bottom", fontsize=10, transform=ax_text.transAxes)
            if stats.get("24h", (None, None))[0] is not None:
                std, a1c = stats["24h"]
                ax_text.text(1, row_1_y, f"A1C {a1c:>4.1f}%    SD {std:>4.2f}", color=c["text_label"], ha="right", va="bottom", fontsize=10, transform=ax_text.transAxes)
            if stats.get("7d", (None, None))[0] is not None:
                std, a1c = stats["7d"]
                ax_text.text(1, row_2_y, f"    {a1c:>4.1f}%          {std:>4.2f}", color=c["text_label"], ha="right", va="bottom", fontsize=10, transform=ax_text.transAxes)

    # --- INTERACTIVE EVENTS ---
    if interactive:
        annot = ax.annotate("", xy=(0, 0), xytext=(10, 10), textcoords="offset points", bbox=dict(boxstyle="round", fc=c["bg"], ec=c["line"], alpha=0.9), color=c["text_main"], arrowprops=dict(arrowstyle="->", color=c["line"]))
        annot.set_visible(False)
        cursor_line = ax.axvline(x=dates[-1], color=c["line"], linestyle=":", alpha=0.5)
        cursor_line.set_visible(False)

        def update_annot(x_val, y_val):
            annot.xy = (x_val, y_val)
            dt_val = mdates.num2date(x_val)
            annot.set_text(f"{dt_val.strftime('%H:%M')}\n{y_val:.1f} mmol/L")
            if x_val > ax.get_xlim()[0] + (ax.get_xlim()[1] - ax.get_xlim()[0]) * 0.8:
                annot.set_position((-60, 10))
            else:
                annot.set_position((10, 10))

        def on_mouse_move(event):
            if not event.inaxes: annot.set_visible(False); cursor_line.set_visible(False); fig.canvas.draw_idle(); return
            x_dates = mdates.date2num(dates)
            idx = (np.abs(x_dates - event.xdata)).argmin()
            x_val, y_val = x_dates[idx], values[idx]
            if abs(event.xdata - x_val) < 0.02:
                update_annot(x_val, y_val); annot.set_visible(True); cursor_line.set_xdata([x_val]); cursor_line.set_visible(True)
            else:
                annot.set_visible(False); cursor_line.set_visible(False)
            fig.canvas.draw_idle()

        def on_scroll(event):
            if not event.inaxes: return
            is_zoom = event.key in ["control", "super"]
            is_pan_y = event.key == "shift"
            cur_xlim = ax.get_xlim()
            cur_ylim = ax.get_ylim()

            if is_zoom:
                scale_factor = 1/1.3 if event.button == "up" else 1.3
                cur_xrange = cur_xlim[1] - cur_xlim[0]
                new_xrange = cur_xrange * scale_factor
                cur_yrange = cur_ylim[1] - cur_ylim[0]
                new_yrange = cur_yrange * scale_factor
                if new_xrange > 60: new_xrange = 60
                if new_xrange < 1/24.0: new_xrange = 1/24.0
                rel_x = (event.xdata - cur_xlim[0]) / cur_xrange
                rel_y = (event.ydata - cur_ylim[0]) / cur_yrange
                ax.set_xlim([event.xdata - new_xrange * rel_x, event.xdata + new_xrange * (1 - rel_x)])
                ax.set_ylim([event.ydata - new_yrange * rel_y, event.ydata + new_yrange * (1 - rel_y)])
            elif is_pan_y:
                pan = (cur_ylim[1] - cur_ylim[0]) * 0.05
                d = 1 if event.button == "up" else -1
                ax.set_ylim([cur_ylim[0] + pan*d, cur_ylim[1] + pan*d])
            else:
                pan = (cur_xlim[1] - cur_xlim[0]) * 0.05
                d = -1 if event.button == "up" else 1
                ax.set_xlim([cur_xlim[0] + pan*d, cur_xlim[1] + pan*d])
            fig.canvas.draw_idle()

        try:
            fig.canvas.mpl_connect("motion_notify_event", on_mouse_move)
            fig.canvas.mpl_connect("scroll_event", on_scroll)
            try: fig.canvas.toolbar.pan()
            except: pass
            window_title = "Glucose History"
            try: fig.canvas.manager.set_window_title(window_title)
            except: pass
            
            # Window Positioning
            try:
                import ctypes
                import ctypes.util
                def get_mouse_location():
                    try:
                        lib_path = ctypes.util.find_library('CoreGraphics') or '/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics'
                        core_graphics = ctypes.CDLL(lib_path)
                        cg_event_create = core_graphics.CGEventCreate
                        cg_event_create.restype = ctypes.c_void_p
                        cg_event_create.argtypes = [ctypes.c_void_p]
                        class CGPoint(ctypes.Structure): _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]
                        cg_event_get_location = core_graphics.CGEventGetLocation
                        cg_event_get_location.restype = CGPoint
                        cg_event_get_location.argtypes = [ctypes.c_void_p]
                        event = cg_event_create(None)
                        loc = cg_event_get_location(event)
                        return int(loc.x), int(loc.y)
                    except: return 100, 100
                
                mx, my = get_mouse_location()
                win_width, win_height = 1600, 700
                win_x = mx - win_width + 100
                win_y = my + 30
                
                import subprocess
                script = f'''tell application "System Events"
                    set procName to name of first process whose unix id is {os.getpid()}
                    tell process procName
                        set frontmost to true
                    end tell
                    repeat 20 times
                        if exists window "{window_title}" of process procName then
                            tell process procName
                                set position of window "{window_title}" to {{{win_x}, {win_y}}}
                            end tell
                            exit repeat
                        end if
                        delay 0.1
                    end repeat
                end tell'''
                subprocess.Popen(['osascript', '-e', script], stderr=subprocess.DEVNULL, stdout=subprocess.DEVNULL)
            except: pass
            
            plt.show()
        except: pass
        return None

    else:
        buf = io.BytesIO()
        try:
            plt.savefig(buf, format="png", transparent=True, bbox_inches="tight", pad_inches=0.05)
        except: return None
        plt.close(fig)
        import gc
        gc.collect()
        buf.seek(0)
        img_base64 = base64.b64encode(buf.read()).decode("utf-8")
        return img_base64

def main():
    # 0. Check for Interactive Mode
    interactive_mode = False
    for arg in sys.argv:
        if "--interactive" in arg:
            interactive_mode = True
            break

    # 1. Load existing history
    history = load_history()

    # 2. Fetch new data
    default_fetch = 9000 if interactive_mode else 288
    fetch_count = 50 if history else default_fetch
    if interactive_mode: fetch_count = 9000

    new_data = fetch_data(count=fetch_count)
    if new_data:
        existing_dates = {x["date"] for x in history}
        for item in new_data:
            if item["date"] not in existing_dates: history.append(item)
        save_history(history)

    if not history:
        if not interactive_mode:
            print("No Data")
            print("---")
            print("Could not fetch glucose data.")
        return

    history_mmol = []
    for item in history:
        history_mmol.append({"date": item["date"], "sgv": item["sgv"] / MGDL_TO_MMOL})
    history_mmol.sort(key=lambda x: x["date"])

    latest = history_mmol[-1]
    trend_symbol = ""
    if len(history_mmol) > 1:
        prev = history_mmol[-2]
        diff = latest["sgv"] - prev["sgv"]
        if diff > 0.1: trend_symbol = "↗"
        elif diff < -0.1: trend_symbol = "↘"
        else: trend_symbol = "→"

    stats = calculate_stats(history_mmol)

    # Ensure stdout is encoding-safe
    try: sys.stdout.reconfigure(encoding='utf-8')
    except: pass

    if interactive_mode:
        generate_graph(history_mmol, stats, interactive=True)
    else:
        # Static Mode (Menu Bar)
        is_dark = is_dark_mode()
        menu_text_color = "white"
        try:
            print(f"{latest['sgv']:.1f} {trend_symbol} | color={menu_text_color}", flush=True)
            print("---", flush=True)
        except: pass
        
        try:
            graph_b64 = generate_graph(history_mmol, stats, interactive=False)
            if graph_b64:
                script_path = os.path.abspath(__file__)
                print(f'| image={graph_b64} shell="{sys.executable}" param1="{script_path}" param2="--interactive" terminal=false', flush=True)
        except: pass

if __name__ == "__main__":
    try: main()
    except SystemExit: pass
    except Exception as e:
        try:
            print("Error running plugin")
            print("---")
            print(f"Details: {str(e)} | color=red")
        except: pass
