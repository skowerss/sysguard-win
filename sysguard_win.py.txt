#!/usr/bin/env python3
"""
SysGuard Win — визуальный монитор процессов, нагрузки, диска, автозапуска и удаления программ для Windows.

Требования:
    Python 3.9+ (Windows)
    pip install psutil

Запуск:
    python sysguard_win.py   (или двойной клик по run.bat)

Сборка в один .exe:
    build_exe.bat  (или pyinstaller --onefile --windowed --name SysGuardWin sysguard_win.py)
"""

from __future__ import annotations

import ctypes
import datetime
import os
import shutil
import subprocess
import sys
import threading
import time
from collections import deque
from dataclasses import dataclass
from pathlib import Path
from typing import Deque, Dict, List, Optional, Tuple

import tkinter as tk
from tkinter import filedialog, messagebox, ttk

try:
    import psutil
except ImportError:
    psutil = None

IS_WINDOWS = sys.platform == "win32"
if IS_WINDOWS:
    import winreg
else:
    winreg = None


CRITICAL_PROCESSES = {
    "system",
    "system idle process",
    "registry",
    "smss.exe",
    "csrss.exe",
    "wininit.exe",
    "services.exe",
    "lsass.exe",
    "winlogon.exe",
    "fontdrvhost.exe",
    "dwm.exe",
    "memory compression",
}

PROTECTED_DIRS = {
    "c:\\windows",
    "c:\\windows\\system32",
    "c:\\windows\\syswow64",
    "c:\\program files",
    "c:\\program files (x86)",
    "c:\\users",
}

TREEMAP_PALETTE = [
    "#2563EB",
    "#7C3AED",
    "#0891B2",
    "#059669",
    "#D97706",
    "#DC2626",
    "#4F46E5",
    "#0D9488",
    "#EA580C",
    "#DB2777",
    "#475569",
]


def format_bytes(num_bytes: float) -> str:
    if num_bytes < 0:
        return "0 Б"
    units = ["Б", "КБ", "МБ", "ГБ", "ТБ"]
    size = float(num_bytes)
    for unit in units:
        if size < 1024.0 or unit == units[-1]:
            return f"{int(size)} {unit}" if unit == "Б" else f"{size:.1f} {unit}"
        size /= 1024.0
    return f"{size:.1f} ТБ"


def format_duration(seconds: float) -> str:
    sec = max(0, int(seconds))
    days, rem = divmod(sec, 86400)
    hours, rem = divmod(rem, 3600)
    minutes, secs = divmod(rem, 60)
    parts = []
    if days:
        parts.append(f"{days}д")
    if hours:
        parts.append(f"{hours}ч")
    if minutes:
        parts.append(f"{minutes}м")
    if not parts:
        parts.append(f"{secs}с")
    return " ".join(parts)


def make_bar(percent: float, width: int = 12) -> str:
    clamped = max(0.0, min(100.0, percent))
    filled = int(round((clamped / 100.0) * width))
    return f"{'█' * filled}{'░' * (width - filled)} {clamped:4.1f}%"


def is_admin() -> bool:
    if not IS_WINDOWS:
        return os.geteuid() == 0 if hasattr(os, "geteuid") else False
    try:
        return bool(ctypes.windll.shell32.IsUserAnAdmin())
    except Exception:
        return False


def relaunch_as_admin() -> None:
    if not IS_WINDOWS:
        messagebox.showinfo("Права администратора", "Перезапуск с UAC доступен только в Windows.")
        return
    script = os.path.abspath(sys.argv[0])
    params = " ".join([f'"{script}"'] + [f'"{arg}"' for arg in sys.argv[1:]])
    try:
        ret = ctypes.windll.shell32.ShellExecuteW(None, "runas", sys.executable, params, None, 1)
        if ret > 32:
            sys.exit(0)
    except Exception as exc:
        messagebox.showerror("Ошибка UAC", f"Не удалось запросить права администратора:\n{exc}")


def open_in_explorer(target_path: str) -> None:
    if not target_path or not os.path.exists(target_path):
        messagebox.showwarning("Путь не найден", f"Объект не найден на диске:\n{target_path}")
        return
    if IS_WINDOWS:
        norm = os.path.normpath(target_path)
        if os.path.isfile(norm):
            subprocess.Popen(["explorer", "/select,", norm])
        else:
            subprocess.Popen(["explorer", norm])
    else:
        subprocess.Popen(["xdg-open", target_path])


# ----------------------------------------------------------------------
# ВИЗУАЛЬНЫЕ ВИДЖЕТЫ (ГРАФИКИ И TREEMAP НА NATIVE TK.CANVAS)
# ----------------------------------------------------------------------
class LiveChartCard(tk.Frame):
    """Карточка с живым графиком нагрузки (CPU / ОЗУ / Диск) в реальном времени."""

    def __init__(
        self,
        parent,
        title: str,
        line_color: str,
        fill_color: str,
        max_points: int = 60,
        max_value: float = 100.0,
        auto_scale: bool = False,
        bg: str = "#181D27",
    ) -> None:
        super().__init__(parent, bg=bg, highlightbackground="#2A3244", highlightthickness=1)
        self.line_color = line_color
        self.fill_color = fill_color
        self.max_points = max_points
        self.max_value = max_value
        self.auto_scale = auto_scale
        self.history: Deque[float] = deque([0.0] * max_points, maxlen=max_points)

        header = tk.Frame(self, bg=bg)
        header.pack(fill="x", padx=12, pady=(8, 2))

        self.lbl_title = tk.Label(
            header, text=title, bg=bg, fg="#94A3B8", font=("Segoe UI Semibold", 9)
        )
        self.lbl_title.pack(side="left")

        self.lbl_value = tk.Label(
            header, text="—", bg=bg, fg="#F8FAFC", font=("Segoe UI Bold", 12)
        )
        self.lbl_value.pack(side="right")

        self.lbl_sub = tk.Label(
            self, text="", bg=bg, fg="#64748B", font=("Segoe UI", 8), anchor="w"
        )
        self.lbl_sub.pack(fill="x", padx=12, pady=(0, 4))

        self.canvas = tk.Canvas(
            self, height=78, bg="#11151E", highlightthickness=0, bd=0
        )
        self.canvas.pack(fill="both", expand=True, padx=10, pady=(0, 10))
        self.canvas.bind("<Configure>", lambda _e: self._redraw())

    def push(self, value: float, value_text: str, sub_text: str = "") -> None:
        self.history.append(max(0.0, float(value)))
        self.lbl_value.configure(text=value_text)
        if sub_text:
            self.lbl_sub.configure(text=sub_text)
        self._redraw()

    def _redraw(self) -> None:
        c = self.canvas
        c.delete("all")
        w = max(40, c.winfo_width())
        h = max(30, c.winfo_height())

        # Сетка
        for frac in (0.25, 0.5, 0.75):
            y = int(h * frac)
            c.create_line(0, y, w, y, fill="#1E2636", dash=(2, 4))

        scale_max = self.max_value
        if self.auto_scale:
            peak = max(self.history) if self.history else 1.0
            scale_max = max(10.0, peak * 1.25)

        pts = list(self.history)
        n = len(pts)
        if n < 2:
            return

        step_x = w / float(n - 1)
        coords: List[float] = []
        for idx, val in enumerate(pts):
            x = idx * step_x
            ratio = min(1.0, val / max(1e-6, scale_max))
            y = h - 4 - ratio * (h - 10)
            coords.extend([x, y])

        poly = [0, h] + coords + [w, h]
        c.create_polygon(poly, fill=self.fill_color, outline="")
        c.create_line(coords, fill=self.line_color, width=2, smooth=False)


class DiskTreemapCanvas(tk.Canvas):
    """Интерактивная карта диска (блоки пропорциональны размеру папок/файлов)."""

    def __init__(self, parent, on_select, on_drilldown, bg: str = "#11151E") -> None:
        super().__init__(parent, height=175, bg=bg, highlightthickness=1, highlightbackground="#2A3244")
        self.on_select = on_select
        self.on_drilldown = on_drilldown
        self.items: List[Tuple[str, str, int, int, str]] = []
        self.rects: List[Tuple[int, int, int, int, Tuple[str, str, int, int, str]]] = []

        self.bind("<Configure>", lambda _e: self.redraw())
        self.bind("<Button-1>", self._handle_click)
        self.bind("<Double-1>", self._handle_double_click)

    def set_items(self, items: List[Tuple[str, str, int, int, str]]) -> None:
        self.items = items[:18]
        self.redraw()

    def redraw(self) -> None:
        self.delete("all")
        self.rects.clear()
        w = max(100, self.winfo_width())
        h = max(80, self.winfo_height())

        if not self.items:
            self.create_text(
                w // 2,
                h // 2,
                text="Запустите сканирование — здесь появится визуальная карта самых тяжёлых папок",
                fill="#64748B",
                font=("Segoe UI", 10),
            )
            return

        total = sum(x[2] for x in self.items)
        if total <= 0:
            return

        # Простой рекурсивный бинарный сплит (slice-and-dice) для аккуратных пропорциональных блоков
        self._layout_blocks(self.items, 4, 4, w - 8, h - 8, total, 0)

    def _layout_blocks(
        self,
        items: List[Tuple[str, str, int, int, str]],
        x: float,
        y: float,
        w: float,
        h: float,
        total: int,
        color_offset: int,
    ) -> None:
        if not items or w < 4 or h < 4 or total <= 0:
            return
        if len(items) == 1:
            item = items[0]
            color = TREEMAP_PALETTE[color_offset % len(TREEMAP_PALETTE)]
            x1, y1, x2, y2 = int(x), int(y), int(x + w), int(y + h)
            self.create_rectangle(x1, y1, x2, y2, fill=color, outline="#0F172A", width=2)
            self.rects.append((x1, y1, x2, y2, item))

            bw, bh = x2 - x1, y2 - y1
            if bw >= 58 and bh >= 28:
                label = item[0]
                max_chars = max(4, (bw - 12) // 7)
                if len(label) > max_chars:
                    label = label[: max_chars - 1] + "…"
                size_txt = format_bytes(item[2])
                text = f"{label}\n{size_txt}" if bh >= 42 else f"{label} ({size_txt})"
                self.create_text(
                    x1 + 8,
                    y1 + 8,
                    text=text,
                    anchor="nw",
                    fill="#F8FAFC",
                    font=("Segoe UI Semibold", 8),
                )
            return

        # Делим список на две примерно равные по весу половины
        half = total / 2.0
        acc = 0
        split_idx = 1
        for i, it in enumerate(items):
            acc += it[2]
            if acc >= half:
                split_idx = max(1, min(len(items) - 1, i + 1))
                break

        left = items[:split_idx]
        right = items[split_idx:]
        left_sum = sum(it[2] for it in left)
        right_sum = max(1, total - left_sum)
        ratio = left_sum / float(total)

        if w >= h:
            lw = w * ratio
            self._layout_blocks(left, x, y, lw, h, left_sum, color_offset)
            self._layout_blocks(right, x + lw, y, w - lw, h, right_sum, color_offset + len(left))
        else:
            lh = h * ratio
            self._layout_blocks(left, x, y, w, lh, left_sum, color_offset)
            self._layout_blocks(right, x, y + lh, w, h - lh, right_sum, color_offset + len(left))

    def _hit_test(self, x: int, y: int) -> Optional[Tuple[str, str, int, int, str]]:
        for x1, y1, x2, y2, item in self.rects:
            if x1 <= x <= x2 and y1 <= y <= y2:
                return item
        return None

    def _handle_click(self, event) -> None:
        item = self._hit_test(event.x, event.y)
        if item:
            self.on_select(item)

    def _handle_double_click(self, event) -> None:
        item = self._hit_test(event.x, event.y)
        if item and item[1] == "Папка":
            self.on_drilldown(item[4])


# ----------------------------------------------------------------------
# РЕЕСТР WINDOWS: ПРОГРАММЫ И АВТОЗАПУСК
# ----------------------------------------------------------------------
@dataclass
class InstalledApp:
    name: str
    publisher: str
    install_location: str
    uninstall_string: str
    display_icon: str
    reg_source: str


@dataclass
class StartupEntry:
    name: str
    command: str
    location: str
    root_name: str
    subkey: str
    is_folder: bool = False
    file_path: str = ""


class WindowsRegistryHelper:
    UNINSTALL_PATHS = [
        ("HKLM", r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall"),
        ("HKLM (32-bit)", r"SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"),
        ("HKCU", r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall"),
    ]

    RUN_PATHS = [
        ("HKCU", r"SOFTWARE\Microsoft\Windows\CurrentVersion\Run"),
        ("HKCU", r"SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce"),
        ("HKLM", r"SOFTWARE\Microsoft\Windows\CurrentVersion\Run"),
        ("HKLM", r"SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce"),
        ("HKLM (32-bit)", r"SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run"),
    ]

    @staticmethod
    def _hive(root_name: str):
        if not IS_WINDOWS or winreg is None:
            return None
        return winreg.HKEY_CURRENT_USER if root_name.startswith("HKCU") else winreg.HKEY_LOCAL_MACHINE

    @classmethod
    def get_installed_apps(cls) -> List[InstalledApp]:
        if not IS_WINDOWS or winreg is None:
            return []
        apps: List[InstalledApp] = []
        seen = set()

        for root_name, subkey in cls.UNINSTALL_PATHS:
            hive = cls._hive(root_name)
            try:
                with winreg.OpenKey(hive, subkey) as key:
                    count = winreg.QueryInfoKey(key)[0]
                    for i in range(count):
                        try:
                            app_key_name = winreg.EnumKey(key, i)
                            with winreg.OpenKey(key, app_key_name) as app_key:
                                name = cls._read_val(app_key, "DisplayName")
                                uninstall = cls._read_val(app_key, "UninstallString")
                                if not name or not uninstall:
                                    continue
                                dedup_key = (name.lower(), uninstall.lower())
                                if dedup_key in seen:
                                    continue
                                seen.add(dedup_key)
                                apps.append(
                                    InstalledApp(
                                        name=name.strip(),
                                        publisher=cls._read_val(app_key, "Publisher").strip(),
                                        install_location=cls._read_val(app_key, "InstallLocation").strip().strip('"'),
                                        uninstall_string=uninstall.strip(),
                                        display_icon=cls._read_val(app_key, "DisplayIcon").strip().strip('"'),
                                        reg_source=root_name,
                                    )
                                )
                        except OSError:
                            continue
            except OSError:
                continue

        apps.sort(key=lambda a: a.name.lower())
        return apps

    @classmethod
    def get_startup_entries(cls) -> List[StartupEntry]:
        if not IS_WINDOWS or winreg is None:
            return []
        entries: List[StartupEntry] = []

        for root_name, subkey in cls.RUN_PATHS:
            hive = cls._hive(root_name)
            try:
                with winreg.OpenKey(hive, subkey) as key:
                    val_count = winreg.QueryInfoKey(key)[1]
                    for i in range(val_count):
                        try:
                            val_name, val_data, _ = winreg.EnumValue(key, i)
                            entries.append(
                                StartupEntry(
                                    name=str(val_name),
                                    command=str(val_data),
                                    location=f"{root_name}\\{subkey}",
                                    root_name=root_name,
                                    subkey=subkey,
                                    is_folder=False,
                                )
                            )
                        except OSError:
                            continue
            except OSError:
                continue

        startup_dirs = [
            ("Папка автозагрузки (Пользователь)", Path(os.environ.get("APPDATA", "")) / r"Microsoft\Windows\Start Menu\Programs\Startup"),
            ("Папка автозагрузки (Общая)", Path(os.environ.get("PROGRAMDATA", "")) / r"Microsoft\Windows\Start Menu\Programs\Startup"),
        ]
        for label, folder in startup_dirs:
            if folder.exists() and folder.is_dir():
                for item in folder.iterdir():
                    if item.name.lower() == "desktop.ini":
                        continue
                    entries.append(
                        StartupEntry(
                            name=item.name,
                            command=str(item),
                            location=label,
                            root_name="",
                            subkey="",
                            is_folder=True,
                            file_path=str(item),
                        )
                    )

        entries.sort(key=lambda e: e.name.lower())
        return entries

    @classmethod
    def remove_startup_entry(cls, entry: StartupEntry) -> Tuple[bool, str]:
        if not IS_WINDOWS:
            return False, "Доступно только в Windows."
        if entry.is_folder:
            try:
                if os.path.isfile(entry.file_path):
                    os.remove(entry.file_path)
                elif os.path.isdir(entry.file_path):
                    shutil.rmtree(entry.file_path)
                return True, f"Файл удалён из автозагрузки:\n{entry.file_path}"
            except Exception as exc:
                return False, f"Не удалось удалить файл:\n{exc}"

        hive = cls._hive(entry.root_name)
        try:
            with winreg.OpenKey(hive, entry.subkey, 0, winreg.KEY_SET_VALUE) as key:
                winreg.DeleteValue(key, entry.name)
            return True, f"Запись '{entry.name}' удалена из {entry.location}."
        except PermissionError:
            return False, "Недостаточно прав. Перезапустите SysGuard от имени администратора."
        except Exception as exc:
            return False, f"Ошибка удаления из реестра:\n{exc}"

    @staticmethod
    def _read_val(key, value_name: str) -> str:
        try:
            val, _ = winreg.QueryValueEx(key, value_name)
            return str(val) if val is not None else ""
        except OSError:
            return ""

    @staticmethod
    def match_app_for_exe(exe_path: str, proc_name: str, apps: List[InstalledApp]) -> Optional[InstalledApp]:
        if not apps:
            return None
        exe_low = (exe_path or "").lower()
        exe_dir = os.path.dirname(exe_low) if exe_low else ""
        stem = Path(proc_name or "").stem.lower()

        best_match: Optional[InstalledApp] = None
        best_score = 0

        for app in apps:
            score = 0
            loc = app.install_location.lower().rstrip("\\")
            icon = app.display_icon.lower().split(",")[0].strip('"')
            uninst = app.uninstall_string.lower()

            if loc and exe_low and exe_low.startswith(loc + "\\"):
                score = max(score, 100)
            if icon and exe_low and icon == exe_low:
                score = max(score, 95)
            if exe_dir and uninst and exe_dir in uninst:
                score = max(score, 85)
            if stem and len(stem) >= 3:
                app_name_low = app.name.lower()
                if stem == app_name_low:
                    score = max(score, 75)
                elif stem in app_name_low:
                    score = max(score, 55)

            if score > best_score:
                best_score = score
                best_match = app

        return best_match if best_score >= 55 else None


# ----------------------------------------------------------------------
# ГЛАВНОЕ ОКНО ПРИЛОЖЕНИЯ
# ----------------------------------------------------------------------
class SysGuardApp(tk.Tk):
    BG_DARK = "#0F131A"
    BG_PANEL = "#181D27"
    BG_INPUT = "#222938"
    FG_TEXT = "#E6ECF5"
    FG_MUTED = "#8E9BB0"
    ACCENT = "#3B82F6"
    DANGER = "#EF4444"
    SUCCESS = "#10B981"

    def __init__(self) -> None:
        super().__init__()
        self.title("SysGuard Win — Визуальный монитор процессов, диска и автозапуска")
        self.geometry("1280x820")
        self.minsize(1040, 680)
        self.configure(bg=self.BG_DARK)

        self.refresh_paused = False
        self.refresh_interval_ms = 1500
        self.sort_column = "cpu"
        self.sort_reverse = True
        self.prev_io: Dict[int, Tuple[int, float]] = {}
        self.prev_sys_disk_io: Optional[Tuple[int, float]] = None
        self.proc_cache: Dict[int, dict] = {}
        self.installed_apps: List[InstalledApp] = []
        self.startup_entries: List[StartupEntry] = []

        self.disk_scan_stop = threading.Event()
        self.disk_scanning = False
        self.current_disk_path = "C:\\" if IS_WINDOWS else "/"
        self.last_disk_results: List[Tuple[str, str, int, int, str]] = []

        self._setup_styles()
        self._build_topbar()
        self._build_live_charts_row()
        self._build_tabs()

        threading.Thread(target=self._load_registry_data_async, daemon=True).start()

        if psutil:
            psutil.cpu_percent(interval=None)
            for p in psutil.process_iter(["pid"]):
                try:
                    p.cpu_percent(interval=None)
                except Exception:
                    pass
            self.after(600, self._refresh_loop)
        else:
            messagebox.showerror(
                "Не установлен psutil",
                "Для работы установите библиотеку psutil:\n\npip install psutil",
            )

    def _setup_styles(self) -> None:
        style = ttk.Style(self)
        try:
            style.theme_use("clam")
        except tk.TclError:
            pass

        style.configure(".", background=self.BG_DARK, foreground=self.FG_TEXT, font=("Segoe UI", 10))
        style.configure("TFrame", background=self.BG_DARK)
        style.configure("Panel.TFrame", background=self.BG_PANEL)
        style.configure("TLabel", background=self.BG_DARK, foreground=self.FG_TEXT)
        style.configure("Panel.TLabel", background=self.BG_PANEL, foreground=self.FG_TEXT)
        style.configure("Muted.TLabel", background=self.BG_PANEL, foreground=self.FG_MUTED)

        style.configure("TNotebook", background=self.BG_DARK, borderwidth=0, tabmargins=[4, 4, 4, 0])
        style.configure(
            "TNotebook.Tab",
            background=self.BG_PANEL,
            foreground=self.FG_MUTED,
            padding=[16, 8],
            font=("Segoe UI Semibold", 10),
        )
        style.map(
            "TNotebook.Tab",
            background=[("selected", self.ACCENT)],
            foreground=[("selected", "#FFFFFF")],
        )

        style.configure(
            "Treeview",
            background=self.BG_PANEL,
            foreground=self.FG_TEXT,
            fieldbackground=self.BG_PANEL,
            rowheight=26,
            borderwidth=0,
            font=("Segoe UI", 9),
        )
        style.configure(
            "Treeview.Heading",
            background=self.BG_INPUT,
            foreground=self.FG_TEXT,
            relief="flat",
            font=("Segoe UI Semibold", 9),
            padding=[6, 6],
        )
        style.map("Treeview", background=[("selected", "#26436F")], foreground=[("selected", "#FFFFFF")])

        style.configure("Accent.TButton", background=self.ACCENT, foreground="#FFFFFF", padding=[10, 5], font=("Segoe UI Semibold", 9), borderwidth=0)
        style.map("Accent.TButton", background=[("active", "#2563EB")])

        style.configure("Danger.TButton", background=self.DANGER, foreground="#FFFFFF", padding=[10, 5], font=("Segoe UI Semibold", 9), borderwidth=0)
        style.map("Danger.TButton", background=[("active", "#DC2626")])

        style.configure("Secondary.TButton", background=self.BG_INPUT, foreground=self.FG_TEXT, padding=[10, 5], font=("Segoe UI", 9), borderwidth=0)
        style.map("Secondary.TButton", background=[("active", "#323B4F")])

    def _build_topbar(self) -> None:
        bar = ttk.Frame(self, style="Panel.TFrame", padding=(14, 8))
        bar.pack(fill="x", padx=10, pady=(10, 6))

        ttk.Label(bar, text="SysGuard Win", style="Panel.TLabel", font=("Segoe UI Bold", 13)).pack(side="left", padx=(0, 14))
        self.lbl_procs = ttk.Label(bar, text="Процессов: —", style="Muted.TLabel")
        self.lbl_procs.pack(side="left", padx=8)
        self.lbl_disk_free = ttk.Label(bar, text="Диск C: —", style="Muted.TLabel")
        self.lbl_disk_free.pack(side="left", padx=12)

        if is_admin():
            ttk.Label(
                bar,
                text="● Администратор",
                background=self.BG_PANEL,
                foreground=self.SUCCESS,
                font=("Segoe UI Semibold", 9),
            ).pack(side="right", padx=6)
        else:
            ttk.Button(
                bar,
                text="Запустить от имени Админа (UAC)",
                style="Secondary.TButton",
                command=relaunch_as_admin,
            ).pack(side="right", padx=4)

    def _build_live_charts_row(self) -> None:
        charts_row = tk.Frame(self, bg=self.BG_DARK)
        charts_row.pack(fill="x", padx=10, pady=(0, 6))
        charts_row.columnconfigure(0, weight=1)
        charts_row.columnconfigure(1, weight=1)
        charts_row.columnconfigure(2, weight=1)

        self.chart_cpu = LiveChartCard(
            charts_row, title="ПРОЦЕССОР (CPU)", line_color="#38BDF8", fill_color="#16344A", max_value=100.0
        )
        self.chart_cpu.grid(row=0, column=0, sticky="nsew", padx=(0, 6))

        self.chart_ram = LiveChartCard(
            charts_row, title="ОПЕРАТИВНАЯ ПАМЯТЬ (ОЗУ)", line_color="#A78BFA", fill_color="#2B214A", max_value=100.0
        )
        self.chart_ram.grid(row=0, column=1, sticky="nsew", padx=3)

        self.chart_disk = LiveChartCard(
            charts_row, title="АКТИВНОСТЬ ДИСКА (МБ/с)", line_color="#34D399", fill_color="#153B30", max_value=50.0, auto_scale=True
        )
        self.chart_disk.grid(row=0, column=2, sticky="nsew", padx=(6, 0))

    def _build_tabs(self) -> None:
        self.notebook = ttk.Notebook(self)
        self.notebook.pack(fill="both", expand=True, padx=10, pady=(2, 10))

        self.tab_procs = ttk.Frame(self.notebook)
        self.tab_disk = ttk.Frame(self.notebook)
        self.tab_startup = ttk.Frame(self.notebook)

        self.notebook.add(self.tab_procs, text="  Процессы и нагрузка  ")
        self.notebook.add(self.tab_disk, text="  Карта диска (что ест место)  ")
        self.notebook.add(self.tab_startup, text="  Автозапуск и программы  ")

        self._build_processes_tab()
        self._build_disk_tab()
        self._build_startup_tab()

    # ------------------------------------------------------------------
    # ВКЛАДКА 1: ПРОЦЕССЫ
    # ------------------------------------------------------------------
    def _build_processes_tab(self) -> None:
        controls = ttk.Frame(self.tab_procs, style="Panel.TFrame", padding=(10, 8))
        controls.pack(fill="x", pady=(6, 6))

        ttk.Label(controls, text="Поиск:", style="Panel.TLabel").pack(side="left", padx=(0, 6))
        self.proc_search_var = tk.StringVar()
        self.proc_search_var.trace_add("write", lambda *_: self._render_process_table())
        tk.Entry(
            controls,
            textvariable=self.proc_search_var,
            bg=self.BG_INPUT,
            fg=self.FG_TEXT,
            insertbackground=self.FG_TEXT,
            relief="flat",
            width=26,
            font=("Segoe UI", 10),
        ).pack(side="left", padx=(0, 10), ipady=3)

        self.btn_pause = ttk.Button(controls, text="Пауза", style="Secondary.TButton", command=self._toggle_pause)
        self.btn_pause.pack(side="left", padx=3)

        ttk.Button(controls, text="Топ CPU", style="Secondary.TButton", command=lambda: self._quick_sort("cpu")).pack(side="left", padx=3)
        ttk.Button(controls, text="Топ ОЗУ", style="Secondary.TButton", command=lambda: self._quick_sort("ram")).pack(side="left", padx=3)
        ttk.Button(controls, text="Топ Диск", style="Secondary.TButton", command=lambda: self._quick_sort("disk")).pack(side="left", padx=3)

        ttk.Button(controls, text="Удалить приложение", style="Danger.TButton", command=self._uninstall_selected_process_app).pack(side="right", padx=3)
        ttk.Button(controls, text="Убить дерево", style="Danger.TButton", command=lambda: self._kill_selected(tree=True)).pack(side="right", padx=3)
        ttk.Button(controls, text="Завершить", style="Secondary.TButton", command=lambda: self._kill_selected(tree=False)).pack(side="right", padx=3)
        ttk.Button(controls, text="Открыть папку", style="Accent.TButton", command=self._open_selected_process_folder).pack(side="right", padx=3)

        paned = ttk.PanedWindow(self.tab_procs, orient="vertical")
        paned.pack(fill="both", expand=True)

        table_frame = ttk.Frame(paned)
        columns = ("pid", "name", "cpu", "ram", "disk", "started", "parent", "exe")
        self.proc_tree = ttk.Treeview(table_frame, columns=columns, show="headings", selectmode="browse")

        headers = {
            "pid": ("PID", 70, "e"),
            "name": ("Процесс", 180, "w"),
            "cpu": ("CPU %", 80, "e"),
            "ram": ("ОЗУ (МБ)", 95, "e"),
            "disk": ("Диск (КБ/с)", 100, "e"),
            "started": ("Запущен", 140, "center"),
            "parent": ("Родитель (кто вызвал)", 175, "w"),
            "exe": ("Путь к файлу", 360, "w"),
        }
        for col, (title, width, anchor) in headers.items():
            self.proc_tree.heading(col, text=title, command=lambda c=col: self._sort_processes(c))
            self.proc_tree.column(col, width=width, anchor=anchor)

        self.proc_tree.tag_configure("high_load", foreground="#FCA5A5")
        self.proc_tree.tag_configure("med_load", foreground="#FCD34D")

        vsb = ttk.Scrollbar(table_frame, orient="vertical", command=self.proc_tree.yview)
        self.proc_tree.configure(yscrollcommand=vsb.set)
        self.proc_tree.pack(side="left", fill="both", expand=True)
        vsb.pack(side="right", fill="y")
        self.proc_tree.bind("<<TreeviewSelect>>", self._on_process_select)

        self.proc_menu = tk.Menu(self, tearoff=0, bg=self.BG_INPUT, fg=self.FG_TEXT)
        self.proc_menu.add_command(label="Завершить процесс", command=lambda: self._kill_selected(tree=False))
        self.proc_menu.add_command(label="Убить всё дерево процессов", command=lambda: self._kill_selected(tree=True))
        self.proc_menu.add_separator()
        self.proc_menu.add_command(label="Открыть папку с файлом", command=self._open_selected_process_folder)
        self.proc_menu.add_command(label="Найти и удалить приложение", command=self._uninstall_selected_process_app)
        self.proc_tree.bind("<Button-3>", self._show_proc_context_menu)

        paned.add(table_frame, weight=3)

        inspector = ttk.Frame(paned, style="Panel.TFrame", padding=10)
        ttk.Label(
            inspector,
            text="Инспектор процесса — когда, кем и почему запущен",
            style="Panel.TLabel",
            font=("Segoe UI Semibold", 10),
        ).pack(anchor="w", pady=(0, 6))

        self.inspector_text = tk.Text(
            inspector,
            height=8,
            bg=self.BG_DARK,
            fg=self.FG_TEXT,
            relief="flat",
            font=("Consolas", 9),
            wrap="word",
            padx=10,
            pady=8,
        )
        self.inspector_text.pack(fill="both", expand=True)
        self.inspector_text.insert("1.0", "Выберите любой процесс в списке выше, чтобы увидеть время запуска, цепочку родителей, командную строку, автозапуск и связанную программу.")
        self.inspector_text.configure(state="disabled")

        paned.add(inspector, weight=1)

    def _toggle_pause(self) -> None:
        self.refresh_paused = not self.refresh_paused
        self.btn_pause.configure(text="Продолжить" if self.refresh_paused else "Пауза")

    def _quick_sort(self, col: str) -> None:
        self.sort_column = col
        self.sort_reverse = True
        self._render_process_table()

    def _show_proc_context_menu(self, event) -> None:
        row = self.proc_tree.identify_row(event.y)
        if row:
            self.proc_tree.selection_set(row)
            self._on_process_select()
            self.proc_menu.tk_popup(event.x_root, event.y_root)

    def _refresh_loop(self) -> None:
        if not self.refresh_paused:
            self._refresh_processes()
        self.after(self.refresh_interval_ms, self._refresh_loop)

    def _refresh_processes(self) -> None:
        if not psutil:
            return

        now = time.time()
        cpu_total = psutil.cpu_percent(interval=None)
        cpu_count = psutil.cpu_count(logical=True) or 1
        vm = psutil.virtual_memory()

        # Обновление 3 живых графиков
        freq = psutil.cpu_freq()
        freq_txt = f"{freq.current / 1000:.2f} ГГц · {cpu_count} потоков" if freq else f"{cpu_count} потоков"
        self.chart_cpu.push(cpu_total, f"{cpu_total:.1f}%", freq_txt)
        self.chart_ram.push(vm.percent, f"{vm.percent:.0f}%", f"{format_bytes(vm.used)} из {format_bytes(vm.total)}")

        disk_mbps = 0.0
        try:
            dio = psutil.disk_io_counters()
            if dio:
                total_dio = dio.read_bytes + dio.write_bytes
                if self.prev_sys_disk_io:
                    prev_b, prev_t = self.prev_sys_disk_io
                    dt = max(0.1, now - prev_t)
                    disk_mbps = max(0.0, (total_dio - prev_b) / dt / (1024 * 1024))
                self.prev_sys_disk_io = (total_dio, now)
        except Exception:
            pass
        self.chart_disk.push(disk_mbps, f"{disk_mbps:.1f} МБ/с", "Чтение + запись в реальном времени")

        try:
            disk_root = "C:\\" if IS_WINDOWS else "/"
            du = psutil.disk_usage(disk_root)
            self.lbl_disk_free.configure(
                text=f"Диск {disk_root}: свободно {format_bytes(du.free)} из {format_bytes(du.total)} ({100 - du.percent:.0f}%)"
            )
        except Exception:
            pass

        pid_to_name: Dict[int, str] = {}
        new_cache: Dict[int, dict] = {}

        for proc in psutil.process_iter(["pid", "ppid", "name", "memory_info", "create_time", "exe"]):
            try:
                info = proc.info
                pid = info["pid"]
                name = info["name"] or "—"
                pid_to_name[pid] = name

                raw_cpu = proc.cpu_percent(interval=None)
                cpu_pct = min(100.0, raw_cpu / cpu_count)
                ram_mb = (info["memory_info"].rss / (1024 * 1024)) if info.get("memory_info") else 0.0

                disk_kbps = 0.0
                try:
                    io = proc.io_counters()
                    total_io = io.read_bytes + io.write_bytes
                    if pid in self.prev_io:
                        prev_bytes, prev_t = self.prev_io[pid]
                        dt = max(0.1, now - prev_t)
                        disk_kbps = max(0.0, (total_io - prev_bytes) / dt / 1024.0)
                    self.prev_io[pid] = (total_io, now)
                except (psutil.AccessDenied, psutil.NoSuchProcess, AttributeError):
                    pass

                ctime = info.get("create_time") or 0.0
                started_str = (
                    datetime.datetime.fromtimestamp(ctime).strftime("%d.%m %H:%M:%S")
                    if ctime > 0
                    else "—"
                )

                new_cache[pid] = {
                    "pid": pid,
                    "ppid": info.get("ppid") or 0,
                    "name": name,
                    "cpu": cpu_pct,
                    "ram": ram_mb,
                    "disk": disk_kbps,
                    "ctime": ctime,
                    "started": started_str,
                    "exe": info.get("exe") or "",
                }
            except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess):
                continue

        for item in new_cache.values():
            ppid = item["ppid"]
            if ppid and ppid in pid_to_name:
                item["parent"] = f"{pid_to_name[ppid]} ({ppid})"
            elif ppid:
                item["parent"] = f"PID {ppid} (завершён)"
            else:
                item["parent"] = "Система"

        self.proc_cache = new_cache
        self.lbl_procs.configure(text=f"Процессов: {len(self.proc_cache)}")
        self._render_process_table()

    def _sort_processes(self, col: str) -> None:
        if self.sort_column == col:
            self.sort_reverse = not self.sort_reverse
        else:
            self.sort_column = col
            self.sort_reverse = col in ("cpu", "ram", "disk", "started", "pid")
        self._render_process_table()

    def _render_process_table(self) -> None:
        selected_pid = self._get_selected_pid()
        query = self.proc_search_var.get().strip().lower()

        rows = list(self.proc_cache.values())
        if query:
            rows = [
                r
                for r in rows
                if query in r["name"].lower()
                or query in r["exe"].lower()
                or query in str(r["pid"])
                or query in r["parent"].lower()
            ]

        key_map = {
            "pid": lambda r: r["pid"],
            "name": lambda r: r["name"].lower(),
            "cpu": lambda r: r["cpu"],
            "ram": lambda r: r["ram"],
            "disk": lambda r: r["disk"],
            "started": lambda r: r["ctime"],
            "parent": lambda r: r["parent"].lower(),
            "exe": lambda r: r["exe"].lower(),
        }
        rows.sort(key=key_map.get(self.sort_column, key_map["cpu"]), reverse=self.sort_reverse)

        yview = self.proc_tree.yview()
        self.proc_tree.delete(*self.proc_tree.get_children())

        for r in rows[:350]:
            tags = ()
            if r["cpu"] >= 25.0 or r["ram"] >= 1500.0:
                tags = ("high_load",)
            elif r["cpu"] >= 10.0 or r["ram"] >= 600.0:
                tags = ("med_load",)

            self.proc_tree.insert(
                "",
                "end",
                iid=str(r["pid"]),
                values=(
                    r["pid"],
                    r["name"],
                    f"{r['cpu']:.1f}%",
                    f"{r['ram']:.1f}",
                    f"{r['disk']:.0f}",
                    r["started"],
                    r["parent"],
                    r["exe"] or "(нет доступа / системный)",
                ),
                tags=tags,
            )

        if selected_pid is not None and self.proc_tree.exists(str(selected_pid)):
            self.proc_tree.selection_set(str(selected_pid))
        self.proc_tree.yview_moveto(yview[0])

    def _get_selected_pid(self) -> Optional[int]:
        sel = self.proc_tree.selection()
        if not sel:
            return None
        try:
            return int(sel[0])
        except ValueError:
            return None

    def _on_process_select(self, _event=None) -> None:
        pid = self._get_selected_pid()
        if pid is None or not psutil:
            return

        lines: List[str] = []
        try:
            proc = psutil.Process(pid)
            name = proc.name()
            ctime = proc.create_time()
            dt_str = datetime.datetime.fromtimestamp(ctime).strftime("%Y-%m-%d %H:%M:%S")
            uptime = format_duration(time.time() - ctime)

            try:
                exe = proc.exe()
            except (psutil.AccessDenied, psutil.NoSuchProcess):
                exe = "(нет доступа — запустите от имени администратора)"

            try:
                cmdline = " ".join(proc.cmdline()) or "(пусто)"
            except (psutil.AccessDenied, psutil.NoSuchProcess):
                cmdline = "(нет доступа)"

            try:
                user = proc.username()
            except (psutil.AccessDenied, psutil.NoSuchProcess):
                user = "—"

            chain = [f"{name} ({pid})"]
            cur = proc
            for _ in range(6):
                try:
                    parent = cur.parent()
                    if not parent or parent.pid == cur.pid:
                        break
                    chain.append(f"{parent.name()} ({parent.pid})")
                    cur = parent
                except (psutil.NoSuchProcess, psutil.AccessDenied):
                    break
            chain_str = "  ←  ".join(chain)

            autostart_hits = []
            exe_low = exe.lower()
            for entry in self.startup_entries:
                if exe_low and not exe_low.startswith("(") and (exe_low in entry.command.lower() or name.lower() in entry.command.lower()):
                    autostart_hits.append(f"{entry.name} [{entry.location}]")

            matched_app = WindowsRegistryHelper.match_app_for_exe(exe, name, self.installed_apps)

            lines.append(f"Процесс:         {name} (PID: {pid}) | Пользователь: {user} | Статус: {proc.status()}")
            lines.append(f"Когда запущен:   {dt_str}  (работает {uptime})")
            lines.append(f"Кто запустил:    {chain_str}")
            lines.append(f"Файл на диске:   {exe}")
            lines.append(f"Командная стр.:  {cmdline}")
            lines.append(
                f"Автозапуск:      ДА — {'; '.join(autostart_hits[:2])}"
                if autostart_hits
                else "Автозапуск:      Не найден в стандартных ключах Run / Startup"
            )
            lines.append(
                f"Приложение:      {matched_app.name} ({matched_app.publisher or 'издатель не указан'}) — можно удалить кнопкой «Удалить приложение»"
                if matched_app
                else "Приложение:      Не сопоставлено с реестром Uninstall (системный компонент или portable-программа)"
            )
        except psutil.NoSuchProcess:
            lines.append(f"Процесс PID {pid} уже завершился.")
        except Exception as exc:
            lines.append(f"Ошибка чтения информации о процессе: {exc}")

        self.inspector_text.configure(state="normal")
        self.inspector_text.delete("1.0", "end")
        self.inspector_text.insert("1.0", "\n".join(lines))
        self.inspector_text.configure(state="disabled")

    def _kill_selected(self, tree: bool = False) -> None:
        pid = self._get_selected_pid()
        if pid is None or not psutil:
            messagebox.showinfo("Выбор процесса", "Сначала выберите процесс в таблице.")
            return

        info = self.proc_cache.get(pid, {})
        name = info.get("name", f"PID {pid}")

        if name.lower() in CRITICAL_PROCESSES:
            if not messagebox.askyesno(
                "Опасно: системный процесс!",
                f"Процесс «{name}» критически важен для Windows. Его завершение может вызвать синий экран (BSOD).\n\nПродолжить?",
                icon="warning",
            ):
                return
        else:
            action_txt = "всё дерево процесса" if tree else "процесс"
            if not messagebox.askyesno("Подтверждение", f"Завершить {action_txt} «{name}» (PID {pid})?"):
                return

        try:
            proc = psutil.Process(pid)
            targets = proc.children(recursive=True) + [proc] if tree else [proc]
            for t in targets:
                try:
                    t.terminate()
                except (psutil.NoSuchProcess, psutil.AccessDenied):
                    pass
            _, alive = psutil.wait_procs(targets, timeout=2.5)
            for t in alive:
                try:
                    t.kill()
                except (psutil.NoSuchProcess, psutil.AccessDenied):
                    pass
            self._refresh_processes()
        except psutil.AccessDenied:
            messagebox.showerror("Нет прав", f"Недостаточно прав для завершения «{name}».\nЗапустите SysGuard от имени администратора.")
        except psutil.NoSuchProcess:
            self._refresh_processes()
        except Exception as exc:
            messagebox.showerror("Ошибка", f"Не удалось завершить процесс:\n{exc}")

    def _open_selected_process_folder(self) -> None:
        pid = self._get_selected_pid()
        if pid is None:
            messagebox.showinfo("Выбор процесса", "Сначала выберите процесс в таблице.")
            return
        exe = self.proc_cache.get(pid, {}).get("exe", "")
        if not exe:
            messagebox.showwarning("Нет пути", "Путь к файлу недоступен (возможно, нужны права администратора).")
            return
        open_in_explorer(exe)

    def _uninstall_selected_process_app(self) -> None:
        pid = self._get_selected_pid()
        if pid is None:
            messagebox.showinfo("Выбор процесса", "Сначала выберите процесс в таблице.")
            return
        info = self.proc_cache.get(pid, {})
        exe = info.get("exe", "")
        name = info.get("name", "")
        matched = WindowsRegistryHelper.match_app_for_exe(exe, name, self.installed_apps)

        if matched:
            msg = (
                f"Найдено приложение для процесса «{name}»:\n\n"
                f"Название: {matched.name}\n"
                f"Издатель: {matched.publisher or '—'}\n"
                f"Команда удаления:\n{matched.uninstall_string}\n\n"
                f"Запустить деинсталлятор сейчас?"
            )
            if messagebox.askyesno("Удаление приложения", msg):
                self._run_uninstaller(matched)
        elif IS_WINDOWS:
            if messagebox.askyesno(
                "Приложение не найдено в реестре",
                f"Точный деинсталлятор для «{name}» не найден в реестре.\n\nОткрыть окно «Приложения и возможности» Windows?",
            ):
                os.startfile("ms-settings:appsfeatures")
        else:
            messagebox.showinfo("Информация", "Удаление приложений через реестр работает только в Windows.")

    def _run_uninstaller(self, app: InstalledApp) -> None:
        if IS_WINDOWS:
            try:
                subprocess.Popen(app.uninstall_string, shell=True)
            except Exception as exc:
                messagebox.showerror("Ошибка запуска деинсталлятора", f"Не удалось запустить удаление:\n{exc}")

    # ------------------------------------------------------------------
    # ВКЛАДКА 2: ВИЗУАЛЬНАЯ КАРТА ДИСКА
    # ------------------------------------------------------------------
    def _build_disk_tab(self) -> None:
        top = ttk.Frame(self.tab_disk, style="Panel.TFrame", padding=(10, 8))
        top.pack(fill="x", pady=(6, 6))

        ttk.Label(top, text="Путь:", style="Panel.TLabel").pack(side="left", padx=(0, 6))
        self.disk_path_var = tk.StringVar(value=self.current_disk_path)
        tk.Entry(
            top,
            textvariable=self.disk_path_var,
            bg=self.BG_INPUT,
            fg=self.FG_TEXT,
            insertbackground=self.FG_TEXT,
            relief="flat",
            width=42,
            font=("Segoe UI", 10),
        ).pack(side="left", padx=(0, 6), ipady=3)

        ttk.Button(top, text="Выбрать папку", style="Secondary.TButton", command=self._choose_disk_folder).pack(side="left", padx=3)
        ttk.Button(top, text="Сканировать", style="Accent.TButton", command=self._start_disk_scan).pack(side="left", padx=3)
        ttk.Button(top, text="Стоп", style="Secondary.TButton", command=self._stop_disk_scan).pack(side="left", padx=3)
        ttk.Button(top, text="↑ Вверх", style="Secondary.TButton", command=self._disk_go_up).pack(side="left", padx=(10, 3))

        ttk.Button(top, text="Удалить выбранное", style="Danger.TButton", command=self._delete_selected_disk_item).pack(side="right", padx=3)
        ttk.Button(top, text="Открыть в Проводнике", style="Secondary.TButton", command=self._open_selected_disk_item).pack(side="right", padx=3)

        status_bar = ttk.Frame(self.tab_disk, style="Panel.TFrame", padding=(10, 6))
        status_bar.pack(fill="x", pady=(0, 6))
        self.disk_status_var = tk.StringVar(value="Нажмите «Сканировать» — двойной клик по блоку на карте или по папке в таблице открывает её содержимое.")
        ttk.Label(status_bar, textvariable=self.disk_status_var, style="Muted.TLabel").pack(side="left")

        # Интерактивный Treemap сверху + таблица снизу
        self.treemap = DiskTreemapCanvas(
            self.tab_disk,
            on_select=self._on_treemap_select,
            on_drilldown=self._drilldown_disk_path,
        )
        self.treemap.pack(fill="x", pady=(0, 6))

        table_wrap = ttk.Frame(self.tab_disk)
        table_wrap.pack(fill="both", expand=True)

        cols = ("name", "type", "size", "share", "files", "path")
        self.disk_tree = ttk.Treeview(table_wrap, columns=cols, show="headings", selectmode="browse")
        disk_headers = {
            "name": ("Имя папки / файла", 240, "w"),
            "type": ("Тип", 80, "center"),
            "size": ("Размер", 110, "e"),
            "share": ("Доля места", 180, "w"),
            "files": ("Файлов", 95, "e"),
            "path": ("Полный путь", 420, "w"),
        }
        for col, (title, width, anchor) in disk_headers.items():
            self.disk_tree.heading(col, text=title)
            self.disk_tree.column(col, width=width, anchor=anchor)

        vsb = ttk.Scrollbar(table_wrap, orient="vertical", command=self.disk_tree.yview)
        self.disk_tree.configure(yscrollcommand=vsb.set)
        self.disk_tree.pack(side="left", fill="both", expand=True)
        vsb.pack(side="right", fill="y")
        self.disk_tree.bind("<Double-1>", self._on_disk_double_click)

    def _on_treemap_select(self, item: Tuple[str, str, int, int, str]) -> None:
        target_path = item[4]
        for iid in self.disk_tree.get_children():
            vals = self.disk_tree.item(iid, "values")
            if vals and vals[5] == target_path:
                self.disk_tree.selection_set(iid)
                self.disk_tree.see(iid)
                break

    def _drilldown_disk_path(self, path: str) -> None:
        self.disk_path_var.set(path)
        self._start_disk_scan()

    def _choose_disk_folder(self) -> None:
        chosen = filedialog.askdirectory(initialdir=self.disk_path_var.get() or None)
        if chosen:
            self.disk_path_var.set(os.path.normpath(chosen))
            self._start_disk_scan()

    def _stop_disk_scan(self) -> None:
        self.disk_scan_stop.set()
        self.disk_status_var.set("Остановка сканирования...")

    def _disk_go_up(self) -> None:
        cur = Path(self.disk_path_var.get().strip())
        if cur.parent != cur:
            self.disk_path_var.set(str(cur.parent))
            self._start_disk_scan()

    def _on_disk_double_click(self, _event=None) -> None:
        sel = self.disk_tree.selection()
        if not sel:
            return
        vals = self.disk_tree.item(sel[0], "values")
        if vals and vals[1] == "Папка":
            self._drilldown_disk_path(vals[5])

    def _start_disk_scan(self) -> None:
        target = self.disk_path_var.get().strip()
        if not target or not os.path.exists(target):
            messagebox.showwarning("Путь не найден", f"Папка не существует:\n{target}")
            return
        if self.disk_scanning:
            self.disk_scan_stop.set()
            return

        self.disk_scan_stop.clear()
        self.disk_scanning = True
        self.disk_tree.delete(*self.disk_tree.get_children())
        self.treemap.set_items([])
        self.disk_status_var.set(f"Сканирование {target} ...")
        threading.Thread(target=self._disk_scan_worker, args=(target,), daemon=True).start()

    def _calc_dir_size(self, folder_path: str) -> Tuple[int, int]:
        total_size = 0
        file_count = 0
        stack = [folder_path]
        while stack and not self.disk_scan_stop.is_set():
            current = stack.pop()
            try:
                with os.scandir(current) as it:
                    for entry in it:
                        if self.disk_scan_stop.is_set():
                            break
                        try:
                            if entry.is_symlink():
                                continue
                            if entry.is_file(follow_symlinks=False):
                                total_size += entry.stat(follow_symlinks=False).st_size
                                file_count += 1
                            elif entry.is_dir(follow_symlinks=False):
                                stack.append(entry.path)
                        except OSError:
                            continue
            except OSError:
                continue
        return total_size, file_count

    def _disk_scan_worker(self, target: str) -> None:
        results: List[Tuple[str, str, int, int, str]] = []
        total_bytes = 0
        t0 = time.time()

        try:
            with os.scandir(target) as it:
                top_entries = list(it)
        except OSError as exc:
            self.after(0, lambda: self._finish_disk_scan([], 0, f"Ошибка доступа: {exc}"))
            return

        for idx, entry in enumerate(top_entries, start=1):
            if self.disk_scan_stop.is_set():
                break
            try:
                if entry.is_symlink():
                    continue
                if entry.is_file(follow_symlinks=False):
                    sz = entry.stat(follow_symlinks=False).st_size
                    results.append((entry.name, "Файл", sz, 1, entry.path))
                    total_bytes += sz
                elif entry.is_dir(follow_symlinks=False):
                    self.after(
                        0,
                        lambda n=entry.name, i=idx, tot=len(top_entries): self.disk_status_var.set(
                            f"Сканирование ({i}/{tot}): {n} ..."
                        ),
                    )
                    sz, fcnt = self._calc_dir_size(entry.path)
                    results.append((entry.name, "Папка", sz, fcnt, entry.path))
                    total_bytes += sz
            except OSError:
                continue

        results.sort(key=lambda x: x[2], reverse=True)
        elapsed = time.time() - t0
        status = (
            f"Готово за {elapsed:.1f} сек | Всего в «{target}»: {format_bytes(total_bytes)} | Объектов: {len(results)}"
            if not self.disk_scan_stop.is_set()
            else f"Сканирование остановлено | Найдено: {format_bytes(total_bytes)}"
        )
        self.after(0, lambda: self._finish_disk_scan(results, total_bytes, status))

    def _finish_disk_scan(self, results: List[Tuple[str, str, int, int, str]], total_bytes: int, status: str) -> None:
        self.disk_scanning = False
        self.last_disk_results = results
        self.treemap.set_items(results)
        self.disk_tree.delete(*self.disk_tree.get_children())
        denom = max(1, total_bytes)

        for name, kind, sz, fcnt, full_path in results:
            pct = (sz / denom) * 100.0
            self.disk_tree.insert(
                "",
                "end",
                values=(name, kind, format_bytes(sz), make_bar(pct), f"{fcnt:,}".replace(",", " "), full_path),
            )
        self.disk_status_var.set(status)

    def _open_selected_disk_item(self) -> None:
        sel = self.disk_tree.selection()
        if not sel:
            return
        vals = self.disk_tree.item(sel[0], "values")
        if vals:
            open_in_explorer(vals[5])

    def _delete_selected_disk_item(self) -> None:
        sel = self.disk_tree.selection()
        if not sel:
            return
        vals = self.disk_tree.item(sel[0], "values")
        if not vals:
            return
        name, kind, size_str, _, _, full_path = vals
        if os.path.normpath(full_path).lower() in PROTECTED_DIRS:
            messagebox.showerror("Защищённая папка", f"Удаление «{full_path}» заблокировано ради безопасности Windows.")
            return
        if not messagebox.askyesno(
            "Подтверждение удаления",
            f"Безвозвратно удалить {kind.lower()}:\n\n{full_path}\nРазмер: {size_str}\n\nПродолжить?",
            icon="warning",
        ):
            return
        try:
            if os.path.isdir(full_path):
                shutil.rmtree(full_path)
            else:
                os.remove(full_path)
            self.disk_tree.delete(sel[0])
            self.last_disk_results = [r for r in self.last_disk_results if r[4] != full_path]
            self.treemap.set_items(self.last_disk_results)
            self.disk_status_var.set(f"Удалено: {name} ({size_str})")
        except Exception as exc:
            messagebox.showerror("Ошибка удаления", f"Не удалось удалить «{name}»:\n{exc}")

    # ------------------------------------------------------------------
    # ВКЛАДКА 3: АВТОЗАПУСК И ПРОГРАММЫ
    # ------------------------------------------------------------------
    def _build_startup_tab(self) -> None:
        paned = ttk.PanedWindow(self.tab_startup, orient="vertical")
        paned.pack(fill="both", expand=True, pady=(6, 0))

        startup_frame = ttk.Frame(paned, style="Panel.TFrame", padding=8)
        s_bar = ttk.Frame(startup_frame, style="Panel.TFrame")
        s_bar.pack(fill="x", pady=(0, 6))
        ttk.Label(s_bar, text="Автозапуск Windows (почему программы стартуют сами)", style="Panel.TLabel", font=("Segoe UI Semibold", 10)).pack(side="left")
        ttk.Button(s_bar, text="Убрать из автозапуска", style="Danger.TButton", command=self._remove_selected_startup).pack(side="right", padx=3)
        ttk.Button(s_bar, text="Обновить списки", style="Secondary.TButton", command=self._reload_registry_ui).pack(side="right", padx=3)

        self.startup_tree = ttk.Treeview(startup_frame, columns=("name", "location", "command"), show="headings", selectmode="browse")
        self.startup_tree.heading("name", text="Имя")
        self.startup_tree.heading("location", text="Откуда запускается")
        self.startup_tree.heading("command", text="Команда / файл")
        self.startup_tree.column("name", width=210, anchor="w")
        self.startup_tree.column("location", width=330, anchor="w")
        self.startup_tree.column("command", width=560, anchor="w")

        s_vsb = ttk.Scrollbar(startup_frame, orient="vertical", command=self.startup_tree.yview)
        self.startup_tree.configure(yscrollcommand=s_vsb.set)
        self.startup_tree.pack(side="left", fill="both", expand=True)
        s_vsb.pack(side="right", fill="y")
        paned.add(startup_frame, weight=1)

        apps_frame = ttk.Frame(paned, style="Panel.TFrame", padding=8)
        a_bar = ttk.Frame(apps_frame, style="Panel.TFrame")
        a_bar.pack(fill="x", pady=(0, 6))
        ttk.Label(a_bar, text="Установленные приложения", style="Panel.TLabel", font=("Segoe UI Semibold", 10)).pack(side="left", padx=(0, 12))

        self.app_search_var = tk.StringVar()
        self.app_search_var.trace_add("write", lambda *_: self._render_apps_table())
        tk.Entry(
            a_bar,
            textvariable=self.app_search_var,
            bg=self.BG_INPUT,
            fg=self.FG_TEXT,
            insertbackground=self.FG_TEXT,
            relief="flat",
            width=30,
            font=("Segoe UI", 9),
        ).pack(side="left", ipady=2)

        ttk.Button(a_bar, text="Удалить приложение", style="Danger.TButton", command=self._uninstall_selected_app_row).pack(side="right", padx=3)
        ttk.Button(a_bar, text="Открыть папку установки", style="Secondary.TButton", command=self._open_selected_app_folder).pack(side="right", padx=3)

        self.apps_tree = ttk.Treeview(apps_frame, columns=("name", "publisher", "location", "source"), show="headings", selectmode="browse")
        self.apps_tree.heading("name", text="Приложение")
        self.apps_tree.heading("publisher", text="Издатель")
        self.apps_tree.heading("location", text="Папка установки")
        self.apps_tree.heading("source", text="Ветка")
        self.apps_tree.column("name", width=290, anchor="w")
        self.apps_tree.column("publisher", width=210, anchor="w")
        self.apps_tree.column("location", width=480, anchor="w")
        self.apps_tree.column("source", width=110, anchor="center")

        a_vsb = ttk.Scrollbar(apps_frame, orient="vertical", command=self.apps_tree.yview)
        self.apps_tree.configure(yscrollcommand=a_vsb.set)
        self.apps_tree.pack(side="left", fill="both", expand=True)
        a_vsb.pack(side="right", fill="y")
        paned.add(apps_frame, weight=1)

    def _load_registry_data_async(self) -> None:
        apps = WindowsRegistryHelper.get_installed_apps()
        startups = WindowsRegistryHelper.get_startup_entries()
        self.installed_apps = apps
        self.startup_entries = startups
        self.after(0, self._render_startup_table)
        self.after(0, self._render_apps_table)

    def _reload_registry_ui(self) -> None:
        threading.Thread(target=self._load_registry_data_async, daemon=True).start()

    def _render_startup_table(self) -> None:
        self.startup_tree.delete(*self.startup_tree.get_children())
        for idx, entry in enumerate(self.startup_entries):
            self.startup_tree.insert("", "end", iid=str(idx), values=(entry.name, entry.location, entry.command))

    def _render_apps_table(self) -> None:
        self.apps_tree.delete(*self.apps_tree.get_children())
        q = self.app_search_var.get().strip().lower()
        for idx, app in enumerate(self.installed_apps):
            if q and q not in app.name.lower() and q not in app.publisher.lower() and q not in app.install_location.lower():
                continue
            self.apps_tree.insert("", "end", iid=str(idx), values=(app.name, app.publisher or "—", app.install_location or "—", app.reg_source))

    def _remove_selected_startup(self) -> None:
        sel = self.startup_tree.selection()
        if not sel:
            return
        entry = self.startup_entries[int(sel[0])]
        if not messagebox.askyesno(
            "Удалить из автозапуска",
            f"Убрать «{entry.name}» из автозапуска?\n\nИсточник: {entry.location}\nКоманда: {entry.command}",
        ):
            return
        ok, msg = WindowsRegistryHelper.remove_startup_entry(entry)
        if ok:
            messagebox.showinfo("Готово", msg)
            self._reload_registry_ui()
        else:
            messagebox.showerror("Ошибка", msg)

    def _uninstall_selected_app_row(self) -> None:
        sel = self.apps_tree.selection()
        if not sel:
            return
        app = self.installed_apps[int(sel[0])]
        if messagebox.askyesno("Удаление приложения", f"Запустить удаление «{app.name}»?"):
            self._run_uninstaller(app)

    def _open_selected_app_folder(self) -> None:
        sel = self.apps_tree.selection()
        if not sel:
            return
        app = self.installed_apps[int(sel[0])]
        if not app.install_location:
            messagebox.showinfo("Папка не указана", "У этого приложения в реестре не указана папка установки.")
            return
        open_in_explorer(app.install_location)


def main() -> None:
    app = SysGuardApp()
    app.mainloop()


if __name__ == "__main__":
    main()
