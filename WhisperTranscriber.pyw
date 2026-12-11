"""
Whisper Transcriber - a small drag & drop front-end for whisper.cpp (whisper-cli.exe).

Self-contained: needs only the Python that is already installed (tkinter + stdlib).
Keep this file in the whisper folder, next to the Release, models and To Transcribe folders.
Run it by double-clicking Transcribe.bat (or this .pyw file).
"""
import array
import base64
import ctypes
import glob
import hashlib
import json
import math
import os
import posixpath
import queue
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import tkinter as tk
import tkinter.font as tkfont
import urllib.request
import wave
import webbrowser
import zipfile
import zlib
from ctypes import wintypes
from tkinter import filedialog, messagebox, ttk

APP_DIR = os.path.dirname(os.path.abspath(__file__))
RELEASE_DIR = os.path.join(APP_DIR, "Release")
CLI = os.path.join(RELEASE_DIR, "whisper-cli.exe")
MODELS_DIR = os.path.join(APP_DIR, "models")
SETTINGS_FILE = os.path.join(APP_DIR, "WhisperTranscriber.settings.json")
NATIVE_EXTS = {".wav", ".mp3", ".flac", ".ogg"}  # what whisper-cli can read itself
AUDIO_EXTS = NATIVE_EXTS | {".m4a", ".aac", ".mp4", ".wma", ".opus", ".webm", ".mkv"}  # the rest go through ffmpeg
# Stereo call labels. In 3CX recordings the left channel (speaker 0) is whoever placed the call.
SPK_DEFAULTS = {"spk0": "Caller", "spk1": "Call Recipient"}
OLD_SPK0_DEFAULT = "Ryan (Me)"  # pre-1.2 default, migrated to the role labels on load


def default_latest_dir():
    """The 3CX softphone's recordings folder on this PC (the one holding the newest recording), else blank.

    3CX keeps one folder per extension/account under Downloads\\3CX Softphone, so pick by newest audio file.
    """
    pattern = os.path.join(os.path.expanduser("~"), "Downloads", "3CX Softphone", "*", "Recordings")
    best, best_time = "", -1.0
    for folder in sorted(glob.glob(pattern)):
        try:
            newest = max((os.path.getmtime(os.path.join(folder, n)) for n in os.listdir(folder)
                          if os.path.splitext(n)[1].lower() in AUDIO_EXTS), default=0.0)
        except OSError:
            continue
        if os.path.isdir(folder) and newest > best_time:
            best, best_time = folder, newest
    return best


DEFAULT_LATEST_DIR = default_latest_dir()
AUDIO_TYPES = [("Audio / video", "*.wav *.mp3 *.flac *.ogg *.m4a *.aac *.wma *.mp4 *.mkv *.webm *.opus"),
               ("All files", "*.*")]

LANGUAGES = ["en", "auto", "es", "fr", "de", "it", "pt", "nl", "pl", "ru", "uk", "tr", "ar", "hi",
             "zh", "ja", "ko", "vi", "id", "sv", "da", "fi", "no", "cs", "el", "he", "ro", "hu"]

TS_CHOICES = {
    "None (clean text)": "none",
    "Start time   [00:01:23]": "start",
    "Start & end   [00:01:23 --> 00:01:27]": "range",
    "Milliseconds   [00:01:23.450 --> 00:01:27.120]": "ms",
}

PRESETS = {
    "Call recording - accurate (large-v3 + VAD)": dict(model="ggml-large-v3.bin", vad=True, mc0=True, beam=5, best=5),
    "Call recording - fast (turbo + VAD)":        dict(model="ggml-large-v3-turbo.bin", vad=True, mc0=True, beam=5, best=5),
    "Clean audio / meeting (turbo)":              dict(model="ggml-large-v3-turbo.bin", vad=False, mc0=False, beam=5, best=5),
    "Fast draft (turbo, greedy)":                 dict(model="ggml-large-v3-turbo.bin", vad=False, mc0=False, beam=1, best=1),
}

# ---------------------------------------------------------------- Windows drag & drop (no extra packages)
WM_DROPFILES = 0x0233
GWL_WNDPROC = -4
LRESULT = ctypes.c_ssize_t
WNDPROC = ctypes.WINFUNCTYPE(LRESULT, wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM)
ENUMPROC = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
_user32 = ctypes.windll.user32
_shell32 = ctypes.windll.shell32
_user32.SetWindowLongPtrW.restype = ctypes.c_void_p
_user32.SetWindowLongPtrW.argtypes = [wintypes.HWND, ctypes.c_int, ctypes.c_void_p]
_user32.CallWindowProcW.restype = LRESULT
_user32.CallWindowProcW.argtypes = [ctypes.c_void_p, wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM]
_user32.GetParent.restype = wintypes.HWND
_user32.GetParent.argtypes = [wintypes.HWND]
_user32.EnumChildWindows.argtypes = [wintypes.HWND, ENUMPROC, wintypes.LPARAM]
_shell32.DragAcceptFiles.argtypes = [wintypes.HWND, wintypes.BOOL]
_shell32.DragQueryFileW.restype = wintypes.UINT
_shell32.DragQueryFileW.argtypes = [wintypes.HANDLE, wintypes.UINT, wintypes.LPWSTR, wintypes.UINT]
_shell32.DragFinish.argtypes = [wintypes.HANDLE]


class DropTarget:
    """Makes a Tk window (and every child control) accept files dragged from Explorer."""

    def __init__(self, root, callback):
        self.root, self.callback = root, callback
        self._orig = {}
        self._pending = []  # file lists received by the window procedure, handed to Tk by _poll
        self._proc = WNDPROC(self._wndproc)  # keep a reference or it gets garbage collected
        self._enum = ENUMPROC(self._enum_child)
        root.update_idletasks()
        inner = root.winfo_id()
        for hwnd in (inner, _user32.GetParent(inner)):
            if hwnd:
                self._hook(hwnd)
        _user32.EnumChildWindows(inner, self._enum, 0)
        self._poll()

    def _poll(self):
        # Runs as an ordinary Tk timer, so it is safe to call into Tk from here.
        self.root.after(100, self._poll)  # reschedule first so an error in the callback can't stop polling
        while self._pending:
            self.callback(self._pending.pop(0))

    def _hook(self, hwnd):
        if hwnd in self._orig:
            return
        _shell32.DragAcceptFiles(hwnd, True)
        self._orig[hwnd] = _user32.SetWindowLongPtrW(hwnd, GWL_WNDPROC, ctypes.cast(self._proc, ctypes.c_void_p))

    def _enum_child(self, hwnd, _lparam):
        self._hook(hwnd)
        return True

    def _wndproc(self, hwnd, msg, wparam, lparam):
        if msg == WM_DROPFILES:
            files = []
            count = _shell32.DragQueryFileW(wparam, 0xFFFFFFFF, None, 0)
            for i in range(count):
                n = _shell32.DragQueryFileW(wparam, i, None, 0)
                buf = ctypes.create_unicode_buffer(n + 1)
                _shell32.DragQueryFileW(wparam, i, buf, n + 1)
                files.append(buf.value)
            _shell32.DragFinish(wparam)
            # Never call into Tk/Tcl from here: this runs nested inside Tk's own event processing
            # (the shell can deliver WM_DROPFILES as a sent message), and a nested tkinter call
            # clears _tkinter's saved thread state, so the next Tk->Python callback aborts the
            # process ("PyEval_RestoreThread ... thread state is NULL"). Just queue the files.
            self._pending.append(files)
            return 0
        return _user32.CallWindowProcW(self._orig.get(hwnd), hwnd, msg, wparam, lparam)


# ---------------------------------------------------------------- helpers
def ps_quote(s):
    return f'"{s}"' if (" " in s or not s) else s


def fmt_ts(sec, ms=False):
    total_ms = int(round(sec * 1000))
    h, rem = divmod(total_ms, 3600_000)
    m, rem = divmod(rem, 60_000)
    s, milli = divmod(rem, 1000)
    base = f"{h:02d}:{m:02d}:{s:02d}"
    return f"{base}.{milli:03d}" if ms else base


_SRT_TIME = re.compile(r"(\d+):(\d+):(\d+)[,.](\d+)\s*-->\s*(\d+):(\d+):(\d+)[,.](\d+)")


def parse_srt(path):
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        data = f.read().replace("\r\n", "\n")
    segs = []
    for block in re.split(r"\n\s*\n", data.strip()):
        lines = block.split("\n")
        for i, line in enumerate(lines):
            m = _SRT_TIME.search(line)
            if m:
                g = [int(x) for x in m.groups()]
                start = g[0] * 3600 + g[1] * 60 + g[2] + g[3] / 1000
                end = g[4] * 3600 + g[5] * 60 + g[6] + g[7] / 1000
                text = " ".join(l.strip() for l in lines[i + 1:] if l.strip())
                if text:
                    segs.append((start, end, text))
                break
    return segs


def render_text(segs, ts_mode, paragraphs):
    out = []
    if ts_mode == "none":
        prev_end = None
        for start, end, text in segs:
            if paragraphs and prev_end is not None and start - prev_end >= 2.0:
                out.append("")
            out.append(text)
            prev_end = end
    else:
        for start, end, text in segs:
            if ts_mode == "start":
                tag = f"[{fmt_ts(start)}]"
            elif ts_mode == "range":
                tag = f"[{fmt_ts(start)} --> {fmt_ts(end)}]"
            else:
                tag = f"[{fmt_ts(start, True)} --> {fmt_ts(end, True)}]"
            out.append(f"{tag}  {text}")
    return "\n".join(out) + "\n"


def name_speakers(kind, text, names):
    """Swap whisper's generic -di channel labels for real names.

    whisper-cli labels differ per format: srt/txt "(speaker 0) ...", vtt "<v Speaker0>", csv a speaker
    column, json a "speaker" field. names maps "0"/"1" to a name; a blank name keeps the original label.
    """
    names = {k: v.strip() for k, v in names.items() if v.strip()}
    if not names:
        return text
    if kind in ("txt", "srt"):
        return re.sub(r"\(speaker ([01])\) ?", lambda m: names[m.group(1)] + ": " if m.group(1) in names else m.group(0), text)
    if kind == "vtt":
        return re.sub(r"<v Speaker([01])>", lambda m: "<v " + re.sub(r"[<>&]", "", names[m.group(1)]) + ">"
                      if m.group(1) in names else m.group(0), text)
    if kind == "csv":
        return re.sub(r'(?m)^(\d+,\d+,)([01]),', lambda m: m.group(1) + '"' + names[m.group(2)].replace('"', '""') + '",'
                      if m.group(2) in names else m.group(0), text)
    if kind == "json":
        return re.sub(r'("speaker": )"([01])"', lambda m: m.group(1) + json.dumps(names[m.group(2)], ensure_ascii=False)
                      if m.group(2) in names else m.group(0), text)
    return text


# ---- per-channel (stereo call) transcription helpers
GATE_FRAME_S = 0.05   # crosstalk gate works on 50 ms frames
GATE_RATIO = 3.0      # mute a channel's frame when the other channel is >3x louder (about 10 dB)
GATE_FLOOR = 150      # ...and clearly above the noise floor (an idle 3CX leg reads ~0-25 RMS)


def split_stereo_wav(src, dst0, dst1, gate=False, stats=None):
    """Split a stereo 16-bit PCM wav into two mono wavs (left, right), streaming so long calls stay small in RAM.

    gate=True also mutes echo/crosstalk: where one channel is much louder than the other, the quieter channel's
    frame is zeroed so whisper doesn't transcribe the other party's voice leaking into it. stats (optional dict)
    receives the fraction of frames muted per channel.
    Returns True when split, False when the file is not stereo PCM16, None when it cannot be parsed as wav.
    """
    try:
        with wave.open(src, "rb") as w:
            if w.getnchannels() != 2 or w.getsampwidth() != 2 or w.getcomptype() != "NONE":
                return False
            frame = max(int(w.getframerate() * GATE_FRAME_S), 1)
            muted, total = [0, 0], 0
            with wave.open(dst0, "wb") as o0, wave.open(dst1, "wb") as o1:
                for o in (o0, o1):
                    o.setnchannels(1)
                    o.setsampwidth(2)
                    o.setframerate(w.getframerate())
                while True:
                    data = w.readframes(frame * 20000)  # whole frames per chunk
                    if not data:
                        break
                    a = array.array("h")
                    a.frombytes(data)  # wav is little-endian, as is Windows
                    chans = [a[0::2], a[1::2]]
                    if gate:
                        n = len(chans[0]) // frame
                        for i in range(n):
                            sl = slice(i * frame, (i + 1) * frame)
                            rms = [math.sqrt(math.sumprod(c[sl], c[sl]) / frame) for c in chans]
                            for c in (0, 1):
                                if rms[1 - c] > GATE_FLOOR and rms[1 - c] > GATE_RATIO * rms[c]:
                                    chans[c][sl] = array.array("h", bytes(2 * frame))
                                    if rms[c] > 25:  # only count frames that actually had audio removed
                                        muted[c] += 1
                        total += n
                    o0.writeframes(chans[0].tobytes())
                    o1.writeframes(chans[1].tobytes())
        if stats is not None and total:
            stats["muted"] = [m / total for m in muted]
        return True
    except (wave.Error, EOFError):
        return None


def to_stereo_wav(ffmpeg, src, dst):
    """Decode any audio (mp3, flac, m4a...) to 16-bit PCM wav, keeping its channels."""
    r = subprocess.run([ffmpeg, "-y", "-i", src, "-c:a", "pcm_s16le", dst], capture_output=True, creationflags=NO_WINDOW)
    return r.returncode == 0


def srt_ts(sec, sep=","):
    ms = int(round(sec * 1000))
    h, rem = divmod(ms, 3600_000)
    m, rem = divmod(rem, 60_000)
    s, milli = divmod(rem, 1000)
    return f"{h:02d}:{m:02d}:{s:02d}{sep}{milli:03d}"


def labeled(text, ch, names):
    """Prefix a line with the speaker's name (or whisper's own '(speaker N)' label when no name is set)."""
    name = names.get(ch, "").strip()
    return f"{name}: {text}" if name else f"(speaker {ch}) {text}"


def merged_srt(segs, names):
    return "\n".join(f"{i}\n{srt_ts(s)} --> {srt_ts(e)}\n{labeled(t, ch, names)}\n"
                     for i, (s, e, t, ch) in enumerate(segs, 1))


def merged_vtt(segs, names):
    blocks = []
    for s, e, t, ch in segs:
        voice = re.sub(r"[<>&]", "", names.get(ch, "").strip()) or f"Speaker{ch}"
        blocks.append(f"{srt_ts(s, '.')} --> {srt_ts(e, '.')}\n<v {voice}> {t}\n")
    return "WEBVTT\n\n" + "\n".join(blocks)


def merged_csv(segs, names):
    rows = ["start,end,speaker,text"]
    for s, e, t, ch in segs:
        who = names.get(ch, "").strip() or ch
        rows.append('%d,%d,"%s","%s"' % (round(s * 1000), round(e * 1000), who.replace('"', '""'), t.replace('"', '""')))
    return "\n".join(rows) + "\n"


def merged_json(segs, names):
    items = [{"timestamps": {"from": srt_ts(s), "to": srt_ts(e)},
              "offsets": {"from": round(s * 1000), "to": round(e * 1000)},
              "text": t, "speaker": names.get(ch, "").strip() or ch} for s, e, t, ch in segs]
    return json.dumps({"transcription": items}, indent="\t", ensure_ascii=False) + "\n"


def unique_path(path):
    if not os.path.exists(path):
        return path
    root, ext = os.path.splitext(path)
    n = 2
    while os.path.exists(f"{root} ({n}){ext}"):
        n += 1
    return f"{root} ({n}){ext}"


def find_ffmpeg():
    return shutil.which("ffmpeg")


def list_models():
    if not os.path.isdir(MODELS_DIR):
        return [], []
    names = sorted(f for f in os.listdir(MODELS_DIR) if f.lower().endswith(".bin"))
    vad = [n for n in names if "silero" in n.lower() or "vad" in n.lower()]
    whisper = [n for n in names if n not in vad]
    # accuracy-first ordering: large-v3 on top
    whisper.sort(key=lambda n: (0 if n == "ggml-large-v3.bin" else 1 if "turbo" in n else 2, n))
    vad.sort(reverse=True)  # newest silero version first
    return whisper, vad


NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)


# ---------------------------------------------------------------- modern look (pure ttk 'clam' + generated images)
# Two palettes. set_palette() copies the chosen one into module globals, so every colour used elsewhere is just a name.
PALETTES = {
    "light": dict(
        BG="#f2f5fa", CARD="#ffffff", BORDER="#dde3ef", TEXT="#1d2433", MUTED="#657084", DISABLED="#a6aebd",
        FIELD_BG="#ffffff", FIELD_BORDER="#c3cbdd", FIELD_HOVER="#8fa6d6", DIS_BG="#f1f3f8",
        BTN_BG="#ffffff", BTN_DOWN="#dbe6ff",
        ACCENT="#2f6df6", ACCENT_HOVER="#2259d6", ACCENT_DOWN="#1a49b3", ACCENT_SOFT="#eaf1ff", ACCENT_TEXT="#1f4f9a",
        ACCENT_DIS="#9db8f6", GOOD="#1f6f43", SELECT="#d6e4ff",
        TROUGH="#e4e9f3", PROG_TROUGH="#e1e7f2", THUMB="#c4ccdd", THUMB_HOVER="#a9b6d0", THUMB_DOWN="#8fa6d6",
        TAB_BG="#e6ebf5", TAB_HOVER="#eef2fa", HEAD_BG="#edf1f9", HEAD_HOVER="#e1e8f6",
        CHK_BORDER="#8f9ab1", CHK_DIS_BG="#f1f3f8", CHK_DIS_BORDER="#d3d9e6", CHK_ON_DIS="#a9bff2",
        BUBBLE_BG="#ffffff", BUBBLE_BORDER="#9fb4e6"),
    "dark": dict(
        BG="#0f1218", CARD="#181d27", BORDER="#2a3142", TEXT="#e6e9f0", MUTED="#9aa4ba", DISABLED="#5f687c",
        FIELD_BG="#10141c", FIELD_BORDER="#394257", FIELD_HOVER="#5c6b8e", DIS_BG="#141821",
        BTN_BG="#222937", BTN_DOWN="#2a3f6b",
        ACCENT="#4c8dff", ACCENT_HOVER="#6aa0ff", ACCENT_DOWN="#3a78e6", ACCENT_SOFT="#1b2640", ACCENT_TEXT="#8db6ff",
        ACCENT_DIS="#36518a", GOOD="#5fd39a", SELECT="#2a3f6b",
        TROUGH="#222937", PROG_TROUGH="#262d3d", THUMB="#475169", THUMB_HOVER="#5d6a8a", THUMB_DOWN="#7d8db3",
        TAB_BG="#1f2532", TAB_HOVER="#262d3d", HEAD_BG="#202737", HEAD_HOVER="#2a3347",
        CHK_BORDER="#6b7794", CHK_DIS_BG="#141821", CHK_DIS_BORDER="#2e3547", CHK_ON_DIS="#2f4a85",
        BUBBLE_BG="#222937", BUBBLE_BORDER="#4a5a85"),
}
DARK = False


def set_palette(dark):
    global DARK
    DARK = bool(dark)
    globals().update(PALETTES["dark" if dark else "light"])


set_palette(False)


def system_prefers_dark():
    """Windows 'app mode' setting (Settings > Personalisation > Colours), used the first time the app runs."""
    try:
        import winreg
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize") as k:
            return winreg.QueryValueEx(k, "AppsUseLightTheme")[0] == 0
    except Exception:
        return False


def set_titlebar_dark(window, dark):
    """Ask Windows to draw this window's title bar dark/light (Windows 10 20H1+ / 11)."""
    try:
        window.update_idletasks()
        hwnd = _user32.GetParent(window.winfo_id()) or window.winfo_id()
        value = ctypes.c_int(1 if dark else 0)
        dwm = ctypes.windll.dwmapi
        dwm.DwmSetWindowAttribute.argtypes = [wintypes.HWND, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD]
        for attr in (20, 19):  # 20 = DWMWA_USE_IMMERSIVE_DARK_MODE; 19 on pre-20H1 builds
            if dwm.DwmSetWindowAttribute(hwnd, attr, ctypes.byref(value), ctypes.sizeof(value)) == 0:
                break
    except Exception:
        pass


def _hex_rgb(h):
    return tuple(int(h[i:i + 2], 16) for i in (1, 3, 5))


def _png_b64(w, h, rgba):
    raw = b"".join(b"\x00" + bytes(rgba[y * w * 4:(y + 1) * w * 4]) for y in range(h))

    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
    png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b""))
    return base64.b64encode(png)


def _seg_dist(px, py, ax, ay, bx, by):
    dx, dy = bx - ax, by - ay
    t = max(0.0, min(1.0, ((px - ax) * dx + (py - ay) * dy) / (dx * dx + dy * dy)))
    return math.hypot(px - (ax + t * dx), py - (ay + t * dy))


def draw_checkbox(px, fill, border, tick=False, bw=1.6):
    """Anti-aliased rounded checkbox as RGBA (transparent corners); drawn at 4x and averaged."""
    ss, rad, inset = 4, px * 0.24, 0.6
    lo, hi = inset, px - inset
    fr, br, white = _hex_rgb(fill), _hex_rgb(border), (255, 255, 255)
    segs = [(px * 0.27, px * 0.53, px * 0.44, px * 0.70), (px * 0.44, px * 0.70, px * 0.76, px * 0.31)]
    half = px * 0.07
    out = bytearray(px * px * 4)

    def inside(x, y, a, b, c, d, r):
        if x < a or x > c or y < b or y > d:
            return False
        cx, cy = min(max(x, a + r), c - r), min(max(y, b + r), d - r)
        return (x - cx) ** 2 + (y - cy) ** 2 <= r * r
    for y in range(px):
        for x in range(px):
            r_sum = g_sum = b_sum = n = 0
            for sy in range(ss):
                for sx in range(ss):
                    fx, fy = x + (sx + 0.5) / ss, y + (sy + 0.5) / ss
                    if not inside(fx, fy, lo, lo, hi, hi, rad):
                        continue
                    if tick and any(_seg_dist(fx, fy, *s) <= half for s in segs):
                        col = white
                    elif inside(fx, fy, lo + bw, lo + bw, hi - bw, hi - bw, max(rad - bw, 0)):
                        col = fr
                    else:
                        col = br
                    r_sum += col[0]; g_sum += col[1]; b_sum += col[2]; n += 1
            if n:
                i = (y * px + x) * 4
                out[i], out[i + 1], out[i + 2], out[i + 3] = r_sum // n, g_sum // n, b_sum // n, round(255 * n / (ss * ss))
    return bytes(out)


_theme_state = {}  # checkbox PhotoImages (created once, repainted in place when the palette changes)


def apply_theme(root):
    """(Re)style the whole app from the current palette. Styling only - no widget or behaviour changes.

    Safe to call again after set_palette(): ttk styles update live, and the checkbox images are repainted in place.
    """
    style = ttk.Style(root)
    style.theme_use("clam")  # the one built-in theme that can be restyled freely
    for name, size in (("TkDefaultFont", 10), ("TkTextFont", 10), ("TkMenuFont", 10), ("TkHeadingFont", 10),
                       ("TkCaptionFont", 10), ("TkTooltipFont", 9)):
        tkfont.nametofont(name).configure(family="Segoe UI", size=size)
    tkfont.nametofont("TkFixedFont").configure(family="Consolas", size=10)
    base = tkfont.nametofont("TkDefaultFont")
    root.configure(background=BG)
    scale = max(root.winfo_fpixels("1i") / 96.0, 1.0)

    # --- checkbox images (rounded, accent when ticked)
    px = max(round(18 * scale), 14)
    gap = max(round(7 * scale), 5)  # transparent strip on the right keeps the label text off the box
    specs = {
        "off": (FIELD_BG, CHK_BORDER, False), "off_hover": (ACCENT_SOFT, ACCENT, False),
        "on": (ACCENT, ACCENT, True), "on_hover": (ACCENT_HOVER, ACCENT_HOVER, True),
        "off_dis": (CHK_DIS_BG, CHK_DIS_BORDER, False), "on_dis": (CHK_ON_DIS, CHK_ON_DIS, True)}
    imgs = _theme_state.setdefault("imgs", {})
    for key, (fill, border, tick) in specs.items():
        square = draw_checkbox(px, fill, border, tick)
        wide = b"".join(square[y * px * 4:(y + 1) * px * 4] + bytes(gap * 4) for y in range(px))
        data = _png_b64(px + gap, px, wide)
        if key in imgs:
            imgs[key].configure(data=data)  # same image object: every checkbox repaints itself
        else:
            imgs[key] = tk.PhotoImage(master=root, data=data)
    if not _theme_state.get("element"):
        style.element_create("Modern.indicator", "image", imgs["off"],
                             ("disabled", "selected", imgs["on_dis"]), ("disabled", imgs["off_dis"]),
                             ("selected", "active", imgs["on_hover"]), ("selected", imgs["on"]),
                             ("active", imgs["off_hover"]), sticky="w")
        style.layout("TCheckbutton", [("Checkbutton.padding", {"sticky": "nswe", "children": [
            ("Modern.indicator", {"side": "left", "sticky": ""}),
            ("Checkbutton.focus", {"side": "left", "sticky": "w", "children": [("Checkbutton.label", {"sticky": "nswe"})]})]})])
        for orient, sticky in (("Vertical", "ns"), ("Horizontal", "ew")):   # slim scrollbars without arrow buttons
            style.layout(f"{orient}.TScrollbar", [(f"{orient}.Scrollbar.trough", {"sticky": sticky, "children": [
                (f"{orient}.Scrollbar.thumb", {"expand": "1", "sticky": "nswe"})]})])
        _theme_state["element"] = True

    # --- base
    style.configure(".", background=CARD, foreground=TEXT, bordercolor=BORDER, lightcolor=CARD, darkcolor=CARD,
                    troughcolor=TROUGH, focuscolor=CARD, selectbackground=SELECT, selectforeground=TEXT,
                    insertcolor=TEXT, font=base)
    style.map(".", foreground=[("disabled", DISABLED)])
    style.configure("TFrame", background=CARD)
    style.configure("TLabel", background=CARD, foreground=TEXT)
    style.configure("Title.TLabel", font=("Segoe UI", 17, "bold"), foreground=TEXT)
    style.configure("Muted.TLabel", foreground=MUTED)
    style.configure("Good.TLabel", foreground=GOOD)
    for cls in ("TFrame", "TLabel", "TCheckbutton", "Title.TLabel", "Muted.TLabel", "Good.TLabel"):
        style.configure("Bg." + cls, background=BG, focuscolor=BG)   # widgets sitting directly on the window
    style.map("Bg.TCheckbutton", background=[("active", BG)])
    style.configure("TCheckbutton", padding=(0, 3), background=CARD)
    style.map("TCheckbutton", background=[("active", CARD)])

    # --- cards
    style.configure("TLabelframe", background=CARD, bordercolor=BORDER, lightcolor=BORDER, darkcolor=BORDER,
                    relief="solid", borderwidth=1)
    style.configure("TLabelframe.Label", background=CARD, foreground=ACCENT, font=("Segoe UI", 10, "bold"))

    # --- buttons (relief="flat" would hide the border in clam)
    style.configure("TButton", background=BTN_BG, foreground=TEXT, bordercolor=FIELD_BORDER, lightcolor=BTN_BG, darkcolor=BTN_BG,
                    padding=(12, 6), anchor="center", focuscolor=BTN_BG)
    style.map("TButton", background=[("disabled", DIS_BG), ("pressed", BTN_DOWN), ("active", ACCENT_SOFT)],
              bordercolor=[("pressed", ACCENT), ("active", ACCENT)],
              lightcolor=[("pressed", BTN_DOWN), ("active", ACCENT_SOFT)], darkcolor=[("pressed", BTN_DOWN), ("active", ACCENT_SOFT)],
              foreground=[("disabled", DISABLED)])
    style.configure("Big.TButton", background=ACCENT, foreground="#ffffff", bordercolor=ACCENT, lightcolor=ACCENT,
                    darkcolor=ACCENT, padding=(26, 11), font=("Segoe UI", 12, "bold"))
    style.map("Big.TButton", background=[("disabled", ACCENT_DIS), ("pressed", ACCENT_DOWN), ("active", ACCENT_HOVER)],
              bordercolor=[("pressed", ACCENT_DOWN), ("active", ACCENT_HOVER)],
              lightcolor=[("pressed", ACCENT_DOWN), ("active", ACCENT_HOVER)], darkcolor=[("pressed", ACCENT_DOWN), ("active", ACCENT_HOVER)],
              foreground=[("disabled", "#ffffff")])
    style.configure("TMenubutton", background=BTN_BG, foreground=TEXT, bordercolor=FIELD_BORDER, lightcolor=BTN_BG, darkcolor=BTN_BG,
                    padding=(12, 6), arrowcolor=MUTED, focuscolor=BTN_BG)
    style.map("TMenubutton", background=[("active", ACCENT_SOFT)], bordercolor=[("active", ACCENT)],
              lightcolor=[("active", ACCENT_SOFT)], darkcolor=[("active", ACCENT_SOFT)])

    # --- text fields
    for cls in ("TEntry", "TCombobox", "TSpinbox"):
        style.configure(cls, fieldbackground=FIELD_BG, background=FIELD_BG, foreground=TEXT, bordercolor=FIELD_BORDER,
                        lightcolor=FIELD_BORDER, darkcolor=FIELD_BORDER, arrowcolor=MUTED, padding=(6, 4), insertcolor=TEXT)
        style.map(cls, bordercolor=[("focus", ACCENT), ("hover", FIELD_HOVER)], lightcolor=[("focus", ACCENT)],
                  darkcolor=[("focus", ACCENT)], fieldbackground=[("disabled", DIS_BG)],
                  foreground=[("disabled", DISABLED)])
    for cls in ("TCombobox", "TSpinbox"):
        style.configure(cls, arrowsize=round(15 * scale))
    style.map("TCombobox", fieldbackground=[("readonly", FIELD_BG), ("disabled", DIS_BG)],
              selectbackground=[("readonly", FIELD_BG)], selectforeground=[("readonly", TEXT)],
              background=[("active", ACCENT_SOFT), ("readonly", FIELD_BG)], arrowcolor=[("active", ACCENT)])
    root.option_add("*TCombobox*Listbox.background", FIELD_BG)
    root.option_add("*TCombobox*Listbox.foreground", TEXT)
    root.option_add("*TCombobox*Listbox.selectBackground", SELECT)
    root.option_add("*TCombobox*Listbox.selectForeground", TEXT)
    root.option_add("*TCombobox*Listbox.relief", "flat")
    for cls in ("Listbox", "Text"):                        # classic tk widgets created from now on
        root.option_add(f"*{cls}.background", FIELD_BG)
        root.option_add(f"*{cls}.foreground", TEXT)
        root.option_add(f"*{cls}.selectBackground", SELECT)
        root.option_add(f"*{cls}.selectForeground", TEXT)
        root.option_add(f"*{cls}.relief", "flat")
        root.option_add(f"*{cls}.borderWidth", "0")
        root.option_add(f"*{cls}.highlightThickness", "1")
        root.option_add(f"*{cls}.highlightBackground", FIELD_BORDER)
        root.option_add(f"*{cls}.highlightColor", ACCENT)
    root.option_add("*Text.insertBackground", TEXT)
    root.option_add("*Menu.background", CARD)
    root.option_add("*Menu.foreground", TEXT)
    root.option_add("*Menu.activeBackground", SELECT)
    root.option_add("*Menu.activeForeground", TEXT)
    root.option_add("*Menu.relief", "flat")

    # --- progress, scrollbars, tabs, tables
    style.configure("Horizontal.TProgressbar", troughcolor=PROG_TROUGH, background=ACCENT, bordercolor=PROG_TROUGH,
                    lightcolor=ACCENT, darkcolor=ACCENT, thickness=10)
    for orient in ("Vertical", "Horizontal"):
        style.configure(f"{orient}.TScrollbar", background=THUMB, troughcolor=TROUGH, bordercolor=TROUGH,
                        lightcolor=THUMB, darkcolor=THUMB, arrowsize=round(12 * scale), relief="flat")
        style.map(f"{orient}.TScrollbar", background=[("pressed", THUMB_DOWN), ("active", THUMB_HOVER)],
                  lightcolor=[("pressed", THUMB_DOWN), ("active", THUMB_HOVER)], darkcolor=[("pressed", THUMB_DOWN), ("active", THUMB_HOVER)])
    style.configure("TNotebook", background=BG, bordercolor=BORDER, lightcolor=BORDER, darkcolor=BORDER, tabmargins=(0, 6, 0, 0))
    style.configure("TNotebook.Tab", background=TAB_BG, foreground=MUTED, padding=(18, 8), bordercolor=BORDER,
                    lightcolor=TAB_BG, darkcolor=TAB_BG)
    style.map("TNotebook.Tab", background=[("selected", CARD), ("active", TAB_HOVER)], foreground=[("selected", ACCENT_TEXT)],
              lightcolor=[("selected", CARD)], darkcolor=[("selected", CARD)], expand=[("selected", (0, 0, 0, 2))])
    style.configure("Treeview", background=FIELD_BG, fieldbackground=FIELD_BG, foreground=TEXT, bordercolor=BORDER,
                    lightcolor=FIELD_BG, darkcolor=FIELD_BG, rowheight=base.metrics("linespace") + 10)
    style.map("Treeview", background=[("selected", SELECT)], foreground=[("selected", TEXT)])
    style.configure("Treeview.Heading", background=HEAD_BG, foreground=TEXT, relief="flat", padding=(8, 7),
                    font=("Segoe UI", 10, "bold"), bordercolor=BORDER, lightcolor=HEAD_BG, darkcolor=HEAD_BG)
    style.map("Treeview.Heading", background=[("active", HEAD_HOVER)])
    return _theme_state["imgs"]


def rounded_polygon(canvas, x1, y1, x2, y2, r, **kw):
    pts = [x1 + r, y1, x2 - r, y1, x2, y1, x2, y1 + r, x2, y2 - r, x2, y2, x2 - r, y2, x1 + r, y2, x1, y2, x1, y2 - r, x1, y1 + r, x1, y1]
    return canvas.create_polygon(pts, smooth=True, **kw)


# ---------------------------------------------------------------- (i) help bubbles
# key -> (title, [(label, text), ...]).  Shown when the (i) next to a setting is clicked.
INFO = {
    "preset": ("Preset", [
        ("What it does", "Fills in the model, VAD, context and beam-size settings for a common situation in one click. "
                         "Everything is still editable afterwards."),
        ("The presets", "Call recording - accurate: large-v3 + VAD + no context. Call recording - fast: the same with turbo. "
                        "Clean audio / meeting: turbo, no VAD, context on. Fast draft: turbo, beam size 1."),
        ("Default", "Call recording - accurate."),
        ("Not changed by presets", "Language, VAD threshold, speaker names, stereo options and everything under Export.")]),
    "model": ("Model", [
        ("What it does", "The Whisper speech model that does the transcribing. Bigger means more accurate but slower and hungrier for GPU memory."),
        ("Quick guide", "large-v3: most accurate. turbo: about twice as fast, very close in accuracy. q5_0 / q8_0 files: the same "
                        "model compressed to need less memory, slightly less accurate."),
        ("Default", "large-v3 (call presets) or turbo (the other presets)."),
        ("Tip", "Only models in the models folder are listed. 'Check for model updates...' downloads more and explains the differences.")]),
    "lang": ("Language", [
        ("What it does", "The language spoken in the recording. en = English."),
        ("auto", "Whisper listens to the start and guesses. Handy for mixed batches, but a wrong guess (for example from a short "
                 "voicemail greeting) can ruin the whole transcript - set the language yourself when you know it."),
        ("Default", "en.")]),
    "translate": ("Translate to English", [
        ("What it does", "Writes the transcript in English even if the speech is in another language."),
        ("Off", "A normal transcript in the language that was spoken."),
        ("On", "Works best with large-v3. The turbo models were not trained for translation and do it poorly."),
        ("Default", "Off.")]),
    "prompt": ("Names / jargon hint", [
        ("What it does", "Primes Whisper with words it should spell correctly: people, companies, products, technical terms. "
                         "A short sentence works best, e.g. 'Alex Morgan from Acme Technologies is calling Sam Rivera.'"),
        ("With 'Don't carry context' ticked", "Whisper would normally drop the hint together with the context (tested: with -mc 0 "
                                              "misspelled names stayed misspelled). So when a hint is entered the app keeps a small "
                                              "context window just big enough for the hint (shown under the box) instead of none. "
                                              "A few words of the previous sentence can come along with it, so loop protection is "
                                              "slightly weaker than with a hint-free run."),
        ("Tip", "It is a nudge, not a guarantee, and a long or unrelated hint can make results worse. Keep it to one line."),
        ("Default", "Empty.")]),
    "vad": ("Skip silence with VAD", [
        ("What it does", "Before Whisper sees the audio, a small voice-activity-detection model finds where people are actually "
                         "speaking and cuts out the silence, ringing, hold music and noise."),
        ("On", "Stops Whisper inventing text in quiet parts (the classic 'Thank you. Thank you...' loops), and is faster on calls with long pauses."),
        ("Off", "Whisper hears everything. Fine for clean recordings with continuous speech, but silent stretches can produce junk text."),
        ("Default", "On in the call presets.")]),
    "vad_model": ("VAD model", [
        ("What it does", "The file the VAD step uses to recognise speech (silero, under 1 MB)."),
        ("Which", "v6.2.0 is the newest. v5.1.2 is the older, well-tested version."),
        ("Default", "The newest one found in the models folder."),
        ("Tip", "Switch to the other version only if one clips words on your recordings. Add more with 'Check for model updates...'.")]),
    "vad_thold": ("VAD threshold", [
        ("What it does", "How sure the VAD model must be that a stretch of audio is speech before it is kept (range 0.10 - 0.95)."),
        ("Lower (e.g. 0.30)", "More sensitive: quiet voices, soft word endings and mumbling are kept - but more noise, breathing and "
                              "hold music slip through to Whisper, which can produce invented text."),
        ("Higher (e.g. 0.70)", "Stricter: noise and music are removed, but quiet speakers and the first syllable of words can be clipped."),
        ("Default", "0.50 - a good balance for phone calls."),
        ("Tip", "A soft-spoken person missing? Try 0.35-0.40. Text appearing for hold music or static? Try 0.60-0.70.")]),
    "mc0": ("Don't carry context between segments (-mc 0)", [
        ("What it does", "Normally Whisper feeds the text it just wrote back in as 'context' for the next ~30-second chunk. That keeps "
                         "spelling, capitalisation and sentence flow consistent across the whole call."),
        ("Ticked (no context)", "Every chunk is decoded on its own. A mistake can no longer snowball: if Whisper ever repeats a phrase or "
                                "invents text over silence or hold music, it is not fed back in and looped for minutes. Best for long, "
                                "messy phone recordings. Cost: slightly less consistent spelling and punctuation. (If you enter a Names hint, "
                                "the app keeps a window just big enough for the hint rather than none.)"),
        ("Unticked (context on)", "Smoother, more consistent text and names spelled the same way throughout. "
                                  "Risk: repetition loops on recordings with long silences or noise."),
        ("Default", "Ticked in the call presets; unticked in 'Clean audio / meeting' and 'Fast draft'."),
        ("Tip", "Calls: leave it ticked. Clean meetings or dictation: untick it (keep VAD on to limit the loop risk).")]),
    "sns": ("Suppress non-speech tokens (-sns)", [
        ("What it does", "Stops Whisper writing sound descriptions and symbols such as [MUSIC], (coughs), [BLANK_AUDIO] or music notes."),
        ("On", "Cleaner text."),
        ("Off", "Keeps those markers - useful if you want to see where hold music, ringing or silence happened."),
        ("Default", "Off.")]),
    "diarize": ("Stereo call: label the two channels (-di)", [
        ("What it does", "The older, quick method: one pass over the stereo file, then each line is labelled by whichever channel was louder."),
        ("Limitation", "A line that spans a change of speaker gets one label, so some lines are attributed to the wrong person. "
                       "The per-channel option below is more accurate."),
        ("Default", "Off. Ignored when 'transcribe each channel separately' is on, and for mono recordings.")]),
    "split": ("Transcribe each channel separately", [
        ("What it does", "Stereo call recordings usually have one person per channel. This transcribes the left and right channels on their "
                         "own and merges the lines by time, so every line is attributed to the right person."),
        ("Better", "Accurate speakers even when you talk over each other, and Whisper is not confused by the other voice."),
        ("Cost", "About twice the processing time. Mono recordings are transcribed once as normal."),
        ("Default", "On.")]),
    "gate": ("Mute echo / crosstalk between channels", [
        ("What it does", "On some recordings one person's voice leaks faintly into the other person's channel (speakerphone echo), "
                         "which creates ghost lines on the wrong side. This silences a channel in the moments when the other channel "
                         "is clearly much louder (about 3x)."),
        ("Trade-off", "If both people really talk at once, the quieter one can be muted for that moment."),
        ("Default", "On."),
        ("Tip", "Untick it if short interjections from the quieter speaker are missing. The Log tab reports how much was muted.")]),
    "spk0": ("Caller (speaker 0)", [
        ("What it does", "The name written in front of each line from the first (left) channel, instead of '(speaker 0)'. "
                         "In 3CX recordings that channel is whoever placed the call - you on outbound calls, the other "
                         "person on inbound ones."),
        ("Default", "Caller."),
        ("Tip", "Leave the role labels and they are right on every call, whichever way it went. Or type real names per call "
                "(e.g. Sam Rivera) - just put the person who dialled here. Blank keeps the generic label.")]),
    "spk1": ("Call recipient (speaker 1)", [
        ("What it does", "The name written in front of each line from the second (right) channel, instead of '(speaker 1)'. "
                         "In 3CX recordings that channel is whoever answered the call."),
        ("Default", "Call Recipient."),
        ("Tip", "If a transcript comes out with the names swapped, your phone system records the channels the other way "
                "round - swap the two names.")]),
    "ts": ("Timestamps inside the .txt file", [
        ("What it does", "Chooses whether each line of the .txt starts with a time: none, start only [00:01:23], start and end, "
                         "or milliseconds."),
        ("Note", "Only affects the .txt. The .srt, .vtt, .csv and .json files always carry full timestamps. Greyed out when no .txt is being written."),
        ("Default", "None (clean text).")]),
    "paras": ("Paragraph breaks at pauses", [
        ("What it does", "Adds a blank line wherever there was a pause of 2 seconds or more, so the clean text reads in paragraphs."),
        ("Note", "Only for the clean text (no timestamps)."),
        ("Default", "Off.")]),
    "formats": ("Export formats", [
        ("What they are", ".txt: plain text. .srt and .vtt: subtitle files (text with times). .csv: a spreadsheet of start, end, speaker, text. "
                          ".json: the same data for programs."),
        ("Tip", "Tick as many as you like - they are all produced from the same run. Existing files are never overwritten; ' (2)' is added."),
        ("Default", ".txt only.")]),
    "outdir": ("Save to", [
        ("What it does", "The folder the transcripts are written to."),
        ("Blank", "Next to each recording."),
        ("Tip", "Existing files are never overwritten.")]),
    "merge": ("Merge all recordings into one transcript", [
        ("What it does", "Puts every recording's text into a single file, in list order, instead of one .txt per recording."),
        ("Where", "Into a new file named after the first recording, or into the file you choose with 'Append to file...'."),
        ("Note", "Not remembered between sessions, so you never append by accident. Reorder the list first if the order matters.")]),
    "append": ("Append to file", [
        ("What it does", "Adds the transcript(s) to the end of a file you choose - an existing one or a new name - and ticks the merge box."),
        ("Tip", "The existing file must be UTF-8 text. A blank line and (optionally) a heading separate each recording.")]),
    "headings": ("Heading before each recording", [
        ("What it does", "In a merged transcript, writes '=== file name ===' above each recording's text so you can tell them apart."),
        ("Default", "On.")]),
    "open_when_done": ("Open folder when finished", [
        ("What it does", "Opens Explorer with the first finished file selected once everything is done."),
        ("Default", "On.")]),
    "threads": ("Threads", [
        ("What it does", "How many CPU threads whisper.cpp uses."),
        ("Lower / higher", "With a GPU it barely matters. For CPU-only runs set it to about your number of physical cores; "
                           "going far beyond that can make it slower."),
        ("Default", "4.")]),
    "beam": ("Beam size", [
        ("What it does", "How many alternative wordings Whisper weighs at each step before choosing."),
        ("Lower", "1 = greedy: fastest, slightly less accurate."),
        ("Higher", "Slightly more accurate but slower; beyond 5 there is rarely any gain."),
        ("Default", "5.")]),
    "best": ("Best of", [
        ("What it does", "When Whisper has to retry a doubtful segment with some randomness, this is how many tries it compares."),
        ("Lower / higher", "Lower is a little faster, higher is a little more robust on difficult audio. Rarely matters."),
        ("Default", "5.")]),
    "nogpu": ("CPU only", [
        ("What it does", "Runs without the graphics card."),
        ("Use it", "If the GPU gives errors or runs out of memory, or on a PC with no NVIDIA card."),
        ("Cost", "Much slower - consider a turbo or q5_0 model."),
        ("Default", "Off.")]),
    "extra": ("Extra flags", [
        ("What it does", "Raw command-line options added to whisper-cli.exe, separated by spaces. See the Command tab for what is already set."),
        ("Examples", "-nth 0.3 (stricter silence skipping), -et 3.5 (tolerate more uncertain text), -wt 0.01 (word timestamp threshold)."),
        ("Default", "Empty.")]),
    "latest": ("Recordings folder", [
        ("What it does", "A folder you keep recordings in (by default your 3CX Softphone Recordings folder). "
                         "'Populate most recent file' adds the newest audio file in it to the list."),
        ("Do this on startup", "Does it automatically every time the app opens. Transcript files in the folder are ignored."),
        ("Tip", "Choose another folder with the ... button.")]),
}


PROMPT_HINT_TEXT = "e.g. Acme Technologies, Smith & Jones LLP, Dana"


def hint_context_tokens(hint):
    """Smallest context window (in tokens) that still holds the Names hint, with a little headroom.

    whisper.cpp keeps the hint only if -mc is at least its token length (measured: a 67-character sentence needs
    about 16, a 52-character list about 14), so estimate from the character count and cap at the hint limit (224).
    """
    return min(224, max(16, -(-len(hint.strip()) // 3) + 4))


class InfoBubble:
    """One floating help bubble at a time; closes on any click, Escape, or when the window moves."""

    def __init__(self, root):
        self.root, self.win, self.anchor = root, None, None
        root.bind_all("<Button-1>", self._click, add="+")
        root.bind_all("<Escape>", lambda e: self.close(), add="+")
        root.bind("<Configure>", lambda e: self.close() if e.widget is root else None, add="+")

    def close(self):
        if self.win is not None:
            try:
                self.win.destroy()
            except tk.TclError:
                pass
        self.win = self.anchor = None

    def _click(self, event):
        if self.win is not None and not getattr(event.widget, "is_info_icon", False):
            self.close()  # a click anywhere else (including on the bubble) dismisses it

    def toggle(self, key, anchor):
        if self.win is not None and self.anchor is anchor:
            self.close()
        else:
            self.show(key, anchor)

    def show(self, key, anchor):
        self.close()
        title, parts = INFO[key]
        bg, border = BUBBLE_BG, BUBBLE_BORDER
        win = tk.Toplevel(self.root)
        win.overrideredirect(True)
        win.attributes("-topmost", True, "-alpha", 0.0)  # invisible until measured and positioned
        frame = tk.Frame(win, background=bg, highlightbackground=border, highlightthickness=1)
        frame.pack()
        base = tkfont.nametofont("TkDefaultFont")
        bold = base.copy()
        bold.configure(weight="bold")
        text = tk.Text(frame, width=62, wrap="word", relief="flat", background=bg, font=base, cursor="arrow",
                       padx=10, pady=8, borderwidth=0, highlightthickness=0, spacing3=3)
        text.configure(foreground=TEXT, selectbackground=SELECT)
        text.tag_configure("title", font=bold, foreground=ACCENT_TEXT, spacing3=6)
        text.tag_configure("lbl", font=bold)
        text.insert("end", title + "\n", "title")
        for label, body in parts:
            text.insert("end", label + ": ", "lbl")
            text.insert("end", body + "\n")
        text.insert("end", "(click anywhere to close)", "lbl")
        text.pack()
        win.update()  # real layout, so the wrapped line count is right
        text.configure(height=text.count("1.0", "end", "displaylines")[0], state="disabled")
        win.update_idletasks()
        w, h = win.winfo_reqwidth(), win.winfo_reqheight()
        sw, sh = win.winfo_screenwidth(), win.winfo_screenheight()
        x = min(max(anchor.winfo_rootx() - 10, 0), sw - w - 10)
        y = anchor.winfo_rooty() + anchor.winfo_height() + 4
        if y + h > sh - 60:  # not enough room below: show above the icon
            y = max(anchor.winfo_rooty() - h - 4, 0)
        win.geometry(f"+{x}+{y}")
        win.attributes("-alpha", 1.0)
        self.win, self.anchor = win, anchor


# ---------------------------------------------------------------- the app
class App:
    def __init__(self, root):
        self.root = root
        root.title("Whisper Transcriber")
        try:  # window / taskbar icon (the same .ico the launcher .exe uses)
            root.iconbitmap(os.path.join(APP_DIR, "WhisperTranscriber.ico"))
        except Exception:
            pass
        self.q = queue.Queue()
        self.files = []
        self.proc = None
        self.cancel_flag = False
        self.running = False
        try:
            os.makedirs(MODELS_DIR, exist_ok=True)
        except OSError:
            pass
        self.whisper_models, self.vad_models = list_models()
        self.v = {}
        # dark mode: the saved choice, else whatever Windows is set to
        set_palette(self._peek_setting("dark", system_prefers_dark()))
        self.theme_imgs = apply_theme(root)  # keep a reference: Tk drops images that are garbage collected
        self.dialogs = []
        self.bubble = InfoBubble(root)
        self._icon_px = max(tkfont.nametofont("TkDefaultFont").metrics("linespace") - 2, 12)
        self._icon_font = tkfont.Font(family="Segoe UI", size=-int(self._icon_px * 0.72), weight="bold")
        self._build()
        self._restyle_outside_cards(root)
        set_titlebar_dark(root, DARK)
        self._fit_window()
        self._load_settings()
        self.apply_preset(initial=True)  # only sets fields that settings did not restore
        self.update_command()
        self.drop_target = DropTarget(root, self.add_files)  # must stay referenced: owns the WNDPROC thunk
        if self.v["latest_auto"].get():
            self.populate_latest(auto=True)
        root.protocol("WM_DELETE_WINDOW", self.on_close)
        root.after(100, self.poll)
        root.after(400, self.first_run_checks)

    def first_run_checks(self):
        """A fresh install has no whisper.cpp and no models yet: open the installer/downloader straight away."""
        if not os.path.exists(CLI) or not self.whisper_models:
            UpdateDialog(self)

    # ---- UI construction
    def _icon(self, parent, key):
        """A small round (i) that opens the help bubble for the setting `key` when clicked."""
        s = self._icon_px
        c = tk.Canvas(parent, width=s, height=s, highlightthickness=0, cursor="hand2")
        c.create_oval(1, 1, s - 1, s - 1, width=1.5, tags="ring")
        c.create_text(s // 2, s // 2, text="i", font=self._icon_font, tags="glyph")
        c.is_info_icon = True
        c.outside = False  # set True by _restyle_outside_cards for icons that sit on the grey window
        self._paint_icon(c)
        c.bind("<Button-1>", lambda e: self.bubble.toggle(key, c))
        c.bind("<Enter>", lambda e: c.itemconfigure("ring", fill=ACCENT_SOFT))
        c.bind("<Leave>", lambda e: c.itemconfigure("ring", fill=CARD))
        return c

    @staticmethod
    def _paint_icon(c):
        c.configure(background=BG if c.outside else CARD)
        c.itemconfigure("ring", outline=ACCENT, fill=CARD)
        c.itemconfigure("glyph", fill=ACCENT)

    def _info(self, parent, row, key):
        self._icon(parent, key).grid(row=row, column=2, sticky="e", padx=(6, 0))

    def _info_pack(self, parent, key, padx=(0, 10)):
        self._icon(parent, key).pack(side="left", padx=padx)

    def var(self, name, kind, default):
        cls = {"s": tk.StringVar, "b": tk.BooleanVar, "i": tk.IntVar, "d": tk.DoubleVar}[kind]
        self.v[name] = cls(value=default)
        self.v[name].trace_add("write", lambda *_: self.update_command())
        return self.v[name]

    def _build(self):
        header = ttk.Frame(self.root, padding=(16, 12, 16, 0))
        header.pack(side="top", fill="x")
        ttk.Label(header, text="Whisper Transcriber", style="Title.TLabel").pack(side="left")
        ttk.Label(header, text="   Local speech-to-text for call recordings - nothing leaves this PC", style="Muted.TLabel"
                  ).pack(side="left", pady=(6, 0))
        ttk.Checkbutton(header, text="Dark mode", variable=self.var("dark", "b", DARK),
                        command=lambda: self.set_dark(self.v["dark"].get())).pack(side="right", pady=(6, 0))

        main = ttk.Frame(self.root, padding=(16, 10, 16, 10))
        main.pack(fill="both", expand=True)
        main.columnconfigure(0, weight=1)
        main.rowconfigure(5, weight=1)

        # drop zone + queue
        top = ttk.Frame(main)
        top.grid(row=0, column=0, sticky="ew")
        top.columnconfigure(0, weight=1)
        self.drop = tk.Canvas(top, height=100, background=ACCENT_SOFT, highlightthickness=0, cursor="hand2")
        self.drop.grid(row=0, column=0, sticky="nsew", padx=(0, 12))
        self.drop.bind("<Configure>", self._draw_drop)
        self.drop.bind("<Button-1>", lambda e: self.browse())
        btns = ttk.Frame(top)
        btns.grid(row=0, column=1, sticky="ns")
        ttk.Button(btns, text="Add files...", command=self.browse).pack(fill="x")
        ttk.Button(btns, text="Remove selected", command=self.remove_selected).pack(fill="x", pady=4)
        ttk.Button(btns, text="Clear list", command=self.clear_files).pack(fill="x")
        order = ttk.Frame(btns)
        order.pack(fill="x", pady=(4, 0))
        ttk.Button(order, text="▲ Up", width=7, command=lambda: self.move_selected(-1)).pack(side="left", expand=True, fill="x")
        ttk.Button(order, text="▼ Down", width=7, command=lambda: self.move_selected(1)).pack(side="left", expand=True, fill="x")
        self.sort_desc = tk.BooleanVar(value=False)
        sort_btn = ttk.Menubutton(btns, text="Sort list")  # the theme draws its own drop-down arrow
        sort_menu = tk.Menu(sort_btn, tearoff=0)
        for label, how in (("File name", "name"), ("Date created", "created"), ("Date modified", "modified")):
            sort_menu.add_command(label=label, command=lambda h=how: self.sort_files(h))
        sort_menu.add_separator()
        sort_menu.add_checkbutton(label="Descending (newest / Z-A first)", variable=self.sort_desc)
        sort_btn["menu"] = sort_menu
        sort_btn.pack(fill="x", pady=(4, 0))

        lf = ttk.Frame(main)
        lf.grid(row=1, column=0, sticky="ew", pady=(6, 8))
        lbf = ttk.Frame(lf)
        lbf.pack(fill="x")
        self.listbox = tk.Listbox(lbf, height=4, selectmode="extended", activestyle="none")
        lsb = ttk.Scrollbar(lbf, command=self.listbox.yview)
        self.listbox.configure(yscrollcommand=lsb.set)
        self.listbox.pack(side="left", fill="x", expand=True)
        lsb.pack(side="right", fill="y")
        lat = ttk.Frame(lf)
        lat.pack(fill="x", pady=(6, 0))
        ttk.Label(lat, text="Recordings folder").pack(side="left")
        ttk.Entry(lat, textvariable=self.var("latest_dir", "s", DEFAULT_LATEST_DIR)).pack(side="left", fill="x", expand=True, padx=6)
        ttk.Button(lat, text="...", width=3, command=self.pick_latest_dir).pack(side="left")
        ttk.Button(lat, text="Populate most recent file", command=self.populate_latest).pack(side="left", padx=6)
        ttk.Checkbutton(lat, text="Do this on startup", variable=self.var("latest_auto", "b", True)).pack(side="left")
        self._info_pack(lat, "latest", (8, 0))

        # options
        opts = ttk.Frame(main)
        opts.grid(row=2, column=0, sticky="ew")
        for c in range(3):
            opts.columnconfigure(c, weight=1, uniform="col")

        # --- column 1: quality
        f1 = ttk.LabelFrame(opts, text=" Quality ", padding=8)
        f1.grid(row=0, column=0, sticky="nsew", padx=(0, 6))
        f1.columnconfigure(1, weight=1)
        ttk.Label(f1, text="Preset").grid(row=0, column=0, sticky="w")
        self.preset_cb = ttk.Combobox(f1, textvariable=self.var("preset", "s", list(PRESETS)[0]),
                                      values=list(PRESETS), state="readonly")
        self.preset_cb.grid(row=0, column=1, sticky="ew", pady=2)
        self.preset_cb.bind("<<ComboboxSelected>>", lambda e: self.apply_preset())
        ttk.Label(f1, text="Model").grid(row=1, column=0, sticky="w")
        self.model_cb = ttk.Combobox(f1, textvariable=self.var("model", "s", ""), values=self.whisper_models,
                                     state="readonly")
        self.model_cb.grid(row=1, column=1, sticky="ew", pady=2)
        ttk.Label(f1, text="Language").grid(row=2, column=0, sticky="w")
        ttk.Combobox(f1, textvariable=self.var("lang", "s", "en"), values=LANGUAGES,
                     width=8).grid(row=2, column=1, sticky="w", pady=2)
        ttk.Checkbutton(f1, text="Translate to English", variable=self.var("translate", "b", False)
                        ).grid(row=3, column=0, columnspan=2, sticky="w")
        ttk.Label(f1, text="Names / jargon hint").grid(row=4, column=0, columnspan=2, sticky="w", pady=(6, 0))
        ttk.Entry(f1, textvariable=self.var("prompt", "s", "")).grid(row=5, column=0, columnspan=2, sticky="ew")
        self.prompt_hint = ttk.Label(f1, text=PROMPT_HINT_TEXT, style="Muted.TLabel")
        self.prompt_hint.grid(row=6, column=0, columnspan=2, sticky="w")
        for row, key in enumerate(("preset", "model", "lang", "translate", "prompt")):
            self._info(f1, row, key)

        # --- column 2: cleanup
        f2 = ttk.LabelFrame(opts, text=" Noise / hallucination control ", padding=8)
        f2.grid(row=0, column=1, sticky="nsew", padx=6)
        f2.columnconfigure(1, weight=1)
        ttk.Checkbutton(f2, text="Skip silence with VAD (recommended for calls)",
                        variable=self.var("vad", "b", True)).grid(row=0, column=0, columnspan=2, sticky="w")
        ttk.Label(f2, text="VAD model").grid(row=1, column=0, sticky="w")
        self.vad_cb = ttk.Combobox(f2, textvariable=self.var("vad_model", "s", ""), values=self.vad_models,
                                   state="readonly")
        self.vad_cb.grid(row=1, column=1, sticky="ew", pady=2)
        ttk.Label(f2, text="VAD threshold").grid(row=2, column=0, sticky="w")
        ttk.Spinbox(f2, from_=0.1, to=0.95, increment=0.05, width=6, format="%.2f",
                    textvariable=self.var("vad_thold", "d", 0.5)).grid(row=2, column=1, sticky="w", pady=2)
        ttk.Checkbutton(f2, text="Don't carry context between segments (-mc 0)",
                        variable=self.var("mc0", "b", True)).grid(row=3, column=0, columnspan=2, sticky="w")
        ttk.Checkbutton(f2, text="Suppress non-speech tokens (-sns)",
                        variable=self.var("sns", "b", False)).grid(row=4, column=0, columnspan=2, sticky="w")
        ttk.Checkbutton(f2, text="Stereo call: label the two channels (-di)",
                        variable=self.var("diarize", "b", False)).grid(row=5, column=0, columnspan=2, sticky="w")
        ttk.Checkbutton(f2, text="Better: transcribe each channel separately (~2x time)",
                        variable=self.var("split", "b", True)).grid(row=6, column=0, columnspan=2, sticky="w")
        ttk.Checkbutton(f2, text="Mute echo / crosstalk between channels",
                        variable=self.var("gate", "b", True)).grid(row=7, column=0, columnspan=2, sticky="w", padx=(18, 0))
        self.spk_entries = []
        for row, (key, label, default) in enumerate([("spk0", "Caller (speaker 0)", SPK_DEFAULTS["spk0"]),
                                                      ("spk1", "Call recipient (speaker 1)", SPK_DEFAULTS["spk1"])], start=8):
            ttk.Label(f2, text=label).grid(row=row, column=0, sticky="w", padx=(18, 0))
            e = ttk.Entry(f2, textvariable=self.var(key, "s", default))
            e.grid(row=row, column=1, sticky="ew", pady=1)
            self.spk_entries.append(e)
        ttk.Label(f2, text="(left channel = who placed the call; blank keeps '(speaker 0)')", style="Muted.TLabel"
                  ).grid(row=10, column=0, columnspan=2, sticky="w", padx=(18, 0))
        for key in ("diarize", "split"):
            self.v[key].trace_add("write", lambda *_: self._toggle_speakers())
        self._toggle_speakers()
        for row, key in enumerate(("vad", "vad_model", "vad_thold", "mc0", "sns", "diarize", "split", "gate", "spk0", "spk1")):
            self._info(f2, row, key)
        for key in ("prompt", "mc0"):  # the hint is ignored while context is off: say so right under the box
            self.v[key].trace_add("write", lambda *_: self._update_prompt_hint())
        self._update_prompt_hint()

        # --- column 3: export
        f3 = ttk.LabelFrame(opts, text=" Export ", padding=8)
        f3.grid(row=0, column=2, sticky="nsew", padx=(6, 0))
        f3.columnconfigure(0, weight=1)
        self.ts_label = ttk.Label(f3, text="Timestamps inside the .txt file")
        self.ts_label.grid(row=0, column=0, columnspan=2, sticky="w")
        self.ts_cb = ttk.Combobox(f3, textvariable=self.var("ts", "s", list(TS_CHOICES)[0]), values=list(TS_CHOICES),
                                  state="readonly")
        self.ts_cb.grid(row=1, column=0, columnspan=2, sticky="ew", pady=2)
        self.paras_cb = ttk.Checkbutton(f3, text="Paragraph breaks at pauses (clean text only)",
                                        variable=self.var("paras", "b", False))
        self.paras_cb.grid(row=2, column=0, columnspan=2, sticky="w")
        fmt = ttk.Frame(f3)
        fmt.grid(row=3, column=0, columnspan=2, sticky="w", pady=(6, 0))
        for i, (key, label, default) in enumerate([("o_txt", ".txt", True), ("o_srt", ".srt", False),
                                                    ("o_vtt", ".vtt", False), ("o_csv", ".csv", False),
                                                    ("o_json", ".json", False)]):
            ttk.Checkbutton(fmt, text=label, variable=self.var(key, "b", default)).grid(row=i // 3, column=i % 3, sticky="w", padx=(0, 8))
        ttk.Label(f3, text="(.srt / .vtt / .csv / .json always contain timestamps)", style="Muted.TLabel"
                  ).grid(row=4, column=0, columnspan=2, sticky="w")
        ttk.Label(f3, text="Save to").grid(row=5, column=0, sticky="w", pady=(6, 0))
        self.var("outdir", "s", "")
        ttk.Entry(f3, textvariable=self.v["outdir"]).grid(row=6, column=0, sticky="ew")
        ttk.Button(f3, text="...", width=3, command=self.pick_outdir).grid(row=6, column=1, padx=(4, 0))
        ttk.Label(f3, text="(blank = same folder as the recording)", style="Muted.TLabel"
                  ).grid(row=7, column=0, columnspan=2, sticky="w")
        # merge / append_path are deliberately not saved between sessions (avoids surprise appends)
        ttk.Checkbutton(f3, text="Merge all recordings into one transcript", variable=self.var("merge", "b", False)
                        ).grid(row=8, column=0, columnspan=2, sticky="w", pady=(6, 0))
        self.var("append_path", "s", "")
        ttk.Entry(f3, textvariable=self.v["append_path"]).grid(row=9, column=0, sticky="ew")
        ttk.Button(f3, text="Append to file...", command=self.pick_append).grid(row=9, column=1, padx=(4, 0))
        ttk.Checkbutton(f3, text="Heading before each recording", variable=self.var("headings", "b", True)
                        ).grid(row=10, column=0, columnspan=2, sticky="w")
        ttk.Label(f3, text="(blank = new file named after the first recording; list order)", style="Muted.TLabel"
                  ).grid(row=11, column=0, columnspan=2, sticky="w")
        ttk.Checkbutton(f3, text="Open folder when finished", variable=self.var("open_when_done", "b", True)
                        ).grid(row=12, column=0, columnspan=2, sticky="w", pady=(4, 0))
        for row, key in ((0, "ts"), (2, "paras"), (3, "formats"), (5, "outdir"), (8, "merge"), (9, "append"),
                         (10, "headings"), (12, "open_when_done")):
            self._info(f3, row, key)
        # the timestamp style only shapes the .txt text; grey it out when no .txt will be written
        for key in ("o_txt", "merge"):
            self.v[key].trace_add("write", lambda *_: self._toggle_txt_options())
        self._toggle_txt_options()

        # advanced
        self.adv_open = tk.BooleanVar(value=False)
        adv_toggle = ttk.Checkbutton(main, text="Advanced options", variable=self.adv_open, command=self.toggle_adv)
        adv_toggle.grid(row=3, column=0, sticky="w", pady=(8, 0))
        self.adv = ttk.Frame(main, padding=(18, 4, 0, 0))
        self.adv.grid(row=4, column=0, sticky="ew")
        ttk.Label(self.adv, text="Threads").pack(side="left")
        ttk.Spinbox(self.adv, from_=1, to=64, width=4, textvariable=self.var("threads", "i", 4)).pack(side="left", padx=(4, 4))
        self._info_pack(self.adv, "threads", (0, 14))
        ttk.Label(self.adv, text="Beam size").pack(side="left")
        ttk.Spinbox(self.adv, from_=1, to=10, width=4, textvariable=self.var("beam", "i", 5)).pack(side="left", padx=(4, 4))
        self._info_pack(self.adv, "beam", (0, 14))
        ttk.Label(self.adv, text="Best of").pack(side="left")
        ttk.Spinbox(self.adv, from_=1, to=10, width=4, textvariable=self.var("best", "i", 5)).pack(side="left", padx=(4, 4))
        self._info_pack(self.adv, "best", (0, 14))
        ttk.Checkbutton(self.adv, text="CPU only (no GPU)", variable=self.var("nogpu", "b", False)).pack(side="left", padx=(0, 4))
        self._info_pack(self.adv, "nogpu", (0, 14))
        ttk.Label(self.adv, text="Extra flags").pack(side="left")
        self._info_pack(self.adv, "extra", (4, 0))
        ttk.Entry(self.adv, textvariable=self.var("extra", "s", ""), width=30).pack(side="left", padx=4, fill="x", expand=True)
        self.adv.grid_remove()

        # output tabs
        nb = ttk.Notebook(main)
        nb.grid(row=5, column=0, sticky="nsew", pady=(8, 0))
        self.txt_preview = self._text_tab(nb, "Transcript preview")
        self.txt_log = self._text_tab(nb, "Log")
        self.txt_cmd = self._text_tab(nb, "Command (PowerShell)")
        self.txt_cmd.configure(height=4)

        # action bar
        # packed to the bottom of the window itself (before `main`) so it can never be pushed off-screen
        bar = ttk.Frame(self.root, padding=(10, 8, 10, 10))
        bar.pack(side="bottom", fill="x", before=main)
        bar.columnconfigure(1, weight=1)
        self.go_btn = ttk.Button(bar, text="Transcribe", style="Big.TButton", command=self.start)
        self.go_btn.grid(row=0, column=0, rowspan=2, padx=(0, 10))
        self.progress = ttk.Progressbar(bar, mode="determinate", maximum=100)
        self.progress.grid(row=0, column=1, sticky="ew")
        self.status = tk.StringVar(value="Ready. Add recordings, then click Transcribe. Tip: click any (i) for help on that setting.")
        ttk.Label(bar, textvariable=self.status).grid(row=1, column=1, sticky="w")
        ttk.Button(bar, text="Copy command", command=self.copy_command).grid(row=0, column=2, rowspan=2, padx=(10, 0))
        ttk.Button(bar, text="Check for model updates...", command=lambda: UpdateDialog(self)
                   ).grid(row=0, column=3, rowspan=2, padx=(6, 0))

    @staticmethod
    def _peek_setting(key, default):
        """Read one saved setting before the widgets exist (the theme must be chosen first)."""
        try:
            with open(SETTINGS_FILE, "r", encoding="utf-8") as f:
                return json.load(f).get(key, default)
        except Exception:
            return default

    def set_dark(self, dark):
        """Switch the whole app (and any open dialog) between the light and dark palettes, live."""
        self.bubble.close()
        set_palette(dark)
        self.theme_imgs = apply_theme(self.root)
        self.drop.configure(background=ACCENT_SOFT)
        self._draw_drop()
        self._recolor_tree(self.root)
        self._update_prompt_hint()
        set_titlebar_dark(self.root, dark)
        for d in list(self.dialogs):
            d.recolor()

    def _recolor_tree(self, widget):
        """Repaint the classic (non-ttk) widgets, which do not follow ttk styles."""
        for c in widget.winfo_children():
            cls = c.winfo_class()
            try:
                if cls == "Toplevel":
                    c.configure(background=CARD)
                elif cls in ("Text", "Listbox"):
                    c.configure(background=CARD if getattr(c, "on_card", False) else FIELD_BG, foreground=TEXT,
                                selectbackground=SELECT, selectforeground=TEXT, highlightbackground=FIELD_BORDER,
                                highlightcolor=ACCENT)
                    if cls == "Text":
                        c.configure(insertbackground=TEXT)
                elif cls == "Menu":
                    c.configure(background=CARD, foreground=TEXT, activebackground=SELECT, activeforeground=TEXT)
                elif cls == "Canvas" and getattr(c, "is_info_icon", False):
                    self._paint_icon(c)
                elif cls == "TCombobox":  # its drop-down list is a separate widget created on first use
                    lb = f"{c}.popdown.f.l"
                    if self.root.tk.call("winfo", "exists", lb):
                        self.root.tk.call(lb, "configure", "-background", FIELD_BG, "-foreground", TEXT,
                                          "-selectbackground", SELECT, "-selectforeground", TEXT)
            except tk.TclError:
                pass
            self._recolor_tree(c)

    def _draw_drop(self, event=None):
        c = self.drop
        c.delete("all")
        w, h = c.winfo_width(), c.winfo_height()
        if w < 40 or h < 40:
            return
        k = max(c.winfo_fpixels("1i") / 96.0, 1.0)  # screen scale factor
        rounded_polygon(c, 3 * k, 3 * k, w - 3 * k, h - 3 * k, 14 * k, outline=ACCENT, fill=ACCENT_SOFT, width=2 * k,
                        dash=(int(8 * k), int(5 * k)))
        title_font = tkfont.Font(family="Segoe UI", size=12, weight="bold")
        line = title_font.metrics("linespace")
        s = 5 * k                                   # a small "drop here" tray with a down arrow
        cx, top = w / 2, h * 0.5 - line * 1.15 - s * 3.2
        c.create_line(cx, top, cx, top + s * 2.6, fill=ACCENT, width=3 * k, arrow="last", arrowshape=(s * 1.5, s * 1.8, s * 0.9))
        c.create_line(cx - s * 2.2, top + s * 2.2, cx - s * 2.2, top + s * 3.4, cx + s * 2.2, top + s * 3.4, cx + s * 2.2, top + s * 2.2,
                      fill=ACCENT, width=3 * k, joinstyle="round")
        c.create_text(cx, h * 0.5 + line * 0.35, text="Drop call recordings here", fill=ACCENT_DOWN, font=title_font)
        c.create_text(cx, h * 0.5 + line * 1.55, text="or click here / use Add files...", fill=MUTED)

    def _restyle_outside_cards(self, widget):
        """Widgets that sit directly on the grey window (not inside a white card) get the matching grey style."""
        for c in widget.winfo_children():
            cls = c.winfo_class()
            if cls in ("Toplevel", "TLabelframe", "TNotebook"):
                continue  # dialogs, cards and tab pages keep the white theme
            if cls in ("TFrame", "TLabel", "TCheckbutton"):
                cur = str(c.cget("style")) or cls
                if not cur.startswith("Bg."):
                    c.configure(style="Bg." + cur)  # e.g. Title.TLabel -> Bg.Title.TLabel
            elif getattr(c, "is_info_icon", False):
                c.outside = True
                self._paint_icon(c)
            self._restyle_outside_cards(c)

    def _update_prompt_hint(self):
        """With a hint and 'Don't carry context' both set, say what the app does about it (see build_args)."""
        hint = self.v["prompt"].get().strip()
        outside = "Bg." if str(self.prompt_hint.cget("style")).startswith("Bg.") else ""
        if hint and self.v["mc0"].get():
            self.prompt_hint.configure(text=f"Hint kept: context limited to ~{hint_context_tokens(hint)} tokens, not 0 (click the i).",
                                       style=outside + "Good.TLabel")
        else:
            self.prompt_hint.configure(text=PROMPT_HINT_TEXT, style=outside + "Muted.TLabel")

    def _toggle_txt_options(self):
        on = self.v["o_txt"].get() or self.v["merge"].get()
        self.ts_cb.configure(state="readonly" if on else "disabled")
        self.paras_cb.configure(state="normal" if on else "disabled")
        self.ts_label.configure(text="Timestamps inside the .txt file" if on
                                else "Timestamps inside the .txt file (tick .txt to use)")

    def _toggle_speakers(self):
        state = "normal" if (self.v["diarize"].get() or self.v["split"].get()) else "disabled"
        for e in self.spk_entries:
            e.configure(state=state)

    def _fit_window(self):
        """Size the window to its content (DPI-safe) but never larger than the screen."""
        r = self.root
        r.update_idletasks()
        sw, sh = r.winfo_screenwidth(), r.winfo_screenheight()
        w = min(r.winfo_reqwidth() + 20, sw - 40)
        h = min(r.winfo_reqheight() + 160, sh - 100)  # extra height = room for the transcript/log tabs
        r.geometry(f"{w}x{h}+{max((sw - w) // 2, 0)}+{max((sh - h) // 3, 0)}")
        r.minsize(min(w, 760), min(r.winfo_reqheight(), sh - 100))

    def _text_tab(self, nb, title):
        frame = ttk.Frame(nb)
        t = tk.Text(frame, height=8, wrap="word", font=("Consolas", 10), state="disabled")
        sb = ttk.Scrollbar(frame, command=t.yview)
        t.configure(yscrollcommand=sb.set)
        t.pack(side="left", fill="both", expand=True)
        sb.pack(side="right", fill="y")
        nb.add(frame, text=title)
        return t

    def toggle_adv(self):
        (self.adv.grid if self.adv_open.get() else self.adv.grid_remove)()

    # ---- presets / settings
    def apply_preset(self, initial=False):
        p = PRESETS[self.v["preset"].get()]
        if initial and self.v["model"].get():
            return  # settings restored a previous session; don't overwrite
        model = p["model"] if p["model"] in self.whisper_models else (self.whisper_models[0] if self.whisper_models else "")
        self.v["model"].set(model)
        self.v["vad"].set(p["vad"] and bool(self.vad_models))
        self.v["mc0"].set(p["mc0"])
        self.v["beam"].set(p["beam"])
        self.v["best"].set(p["best"])
        if not self.v["vad_model"].get() and self.vad_models:
            self.v["vad_model"].set(self.vad_models[0])
        if not self.v["threads"].get():
            self.v["threads"].set(4)

    def _load_settings(self):
        try:
            with open(SETTINGS_FILE, "r", encoding="utf-8") as f:
                data = json.load(f)
        except Exception:
            data = {}
        for k, val in data.items():
            if k in self.v:
                try:
                    self.v[k].set(val)
                except Exception:
                    pass
        # Older versions defaulted to fixed names ("Ryan (Me)" / "Them"), which come out swapped on inbound
        # calls. Move settings still on that old default to the caller/recipient role labels, once.
        if data.get("spk0") == OLD_SPK0_DEFAULT:
            for k, val in SPK_DEFAULTS.items():
                self.v[k].set(val)
        # a restored model/VAD model might have been deleted since
        if self.v["model"].get() not in self.whisper_models:
            self.v["model"].set("")
        if self.v["vad_model"].get() not in self.vad_models:
            self.v["vad_model"].set(self.vad_models[0] if self.vad_models else "")
        if not self.vad_models:
            self.v["vad"].set(False)

    def on_close(self):
        if self.running and not messagebox.askyesno("Quit", "A transcription is running. Cancel it and quit?"):
            return
        self.cancel()
        try:
            with open(SETTINGS_FILE, "w", encoding="utf-8") as f:
                json.dump({k: v.get() for k, v in self.v.items() if k not in ("append_path", "merge")}, f, indent=2)
        except Exception:
            pass
        self.root.destroy()

    # ---- file list
    def browse(self):
        paths = filedialog.askopenfilenames(title="Choose recordings", filetypes=AUDIO_TYPES,
                                            initialdir=os.path.join(APP_DIR, "To Transcribe")
                                            if os.path.isdir(os.path.join(APP_DIR, "To Transcribe")) else APP_DIR)
        self.add_files(paths)

    def add_files(self, paths):
        for p in paths:
            if os.path.isdir(p):
                for name in sorted(os.listdir(p)):
                    fp = os.path.join(p, name)
                    if os.path.isfile(fp) and os.path.splitext(name)[1].lower() in AUDIO_EXTS:
                        self._add(fp)
            elif p.lower().endswith(".zip") and os.path.isfile(p):
                # a whisper.cpp Windows build dropped onto the window: offer to install it
                if whisper_zip_entry(p):
                    if messagebox.askyesno("Install whisper.cpp?", f"{os.path.basename(p)} is a whisper.cpp Windows build.\n\n"
                                           "Install it now? The current Release folder is kept as a backup."):
                        UpdateDialog(self, install_zip=p)
                else:
                    self.status.set(f"{os.path.basename(p)} is not a whisper.cpp build (no whisper-cli.exe inside) - ignored.")
            elif os.path.isfile(p):
                self._add(p)
        self.update_command()

    def _add(self, path):
        path = os.path.normpath(path)
        if path not in self.files:
            self.files.append(path)
            self.listbox.insert("end", path)

    def remove_selected(self):
        for i in reversed(self.listbox.curselection()):
            self.listbox.delete(i)
            del self.files[i]
        self.update_command()

    def move_selected(self, step):
        """Reorder the queue (order matters when merging into one transcript)."""
        sel = list(self.listbox.curselection())
        if not sel:
            return
        idxs = sel if step < 0 else sel[::-1]
        for i in idxs:
            j = i + step
            if 0 <= j < len(self.files) and j not in sel:
                self.files[i], self.files[j] = self.files[j], self.files[i]
                sel[sel.index(i)] = j
        self.listbox.delete(0, "end")
        for f in self.files:
            self.listbox.insert("end", f)
        for i in sel:
            self.listbox.selection_set(i)
        self.update_command()

    def pick_latest_dir(self):
        d = filedialog.askdirectory(title="Folder to take the most recent recording from",
                                    initialdir=self.v["latest_dir"].get() if os.path.isdir(self.v["latest_dir"].get()) else APP_DIR)
        if d:
            self.v["latest_dir"].set(os.path.normpath(d))
            self.populate_latest()

    @staticmethod
    def newest_audio(folder):
        """Most recently modified audio file directly inside folder (transcripts and other files are ignored)."""
        best = None
        for name in os.listdir(folder):
            p = os.path.join(folder, name)
            if os.path.isfile(p) and os.path.splitext(name)[1].lower() in AUDIO_EXTS:
                m = os.path.getmtime(p)
                if best is None or m > best[0]:
                    best = (m, p)
        return best[1] if best else None

    def populate_latest(self, auto=False):
        folder = self.v["latest_dir"].get().strip()
        if auto and not folder:
            return  # nothing configured (fresh install): stay quiet
        if not os.path.isdir(folder):
            self.status.set(f"Recordings folder not found: {folder or '(not set)'}")
            if not auto:
                messagebox.showinfo("Folder not found", "Set the recordings folder with the ... button first.")
            return
        p = self.newest_audio(folder)
        if not p:
            self.status.set(f"No audio files found in {folder}")
            return
        p = os.path.normpath(p)
        when = time.strftime("%Y-%m-%d %H:%M", time.localtime(os.path.getmtime(p)))
        if p in self.files:
            self.status.set(f"Most recent recording is already listed: {os.path.basename(p)} ({when})")
        else:
            self._add(p)
            self.update_command()
            self.status.set(f"Added most recent recording: {os.path.basename(p)} ({when})")

    def sort_files(self, how):
        """Sort the whole queue by file name (natural order: 2 before 10), creation time or modification time."""
        def stamp(fn):
            def key(path):
                try:
                    return fn(path)
                except OSError:
                    return 0
            return key
        keys = {
            "name": lambda p: [int(s) if s.isdigit() else s.lower() for s in re.split(r"(\d+)", os.path.basename(p))],
            "created": stamp(os.path.getctime),   # creation time on Windows
            "modified": stamp(os.path.getmtime),
        }
        self.files.sort(key=keys[how], reverse=self.sort_desc.get())
        self.listbox.delete(0, "end")
        for f in self.files:
            self.listbox.insert("end", f)
        self.update_command()
        self.status.set(f"Sorted {len(self.files)} file(s) by {how}{' (descending)' if self.sort_desc.get() else ''}.")

    def pick_append(self):
        p = filedialog.asksaveasfilename(title="Append transcript(s) to - pick an existing file or type a new name",
                                         defaultextension=".txt", confirmoverwrite=False,
                                         filetypes=[("Text", "*.txt"), ("All files", "*.*")],
                                         initialdir=os.path.dirname(self.files[0]) if self.files else APP_DIR)
        if p:
            self.v["append_path"].set(os.path.normpath(p))
            self.v["merge"].set(True)  # choosing a target implies merging

    def clear_files(self):
        self.listbox.delete(0, "end")
        self.files.clear()
        self.update_command()

    def pick_outdir(self):
        d = filedialog.askdirectory(title="Save transcripts to")
        if d:
            self.v["outdir"].set(os.path.normpath(d))

    # ---- command construction
    def snapshot(self):
        o = {k: v.get() for k, v in self.v.items()}
        o["ts_mode"] = TS_CHOICES.get(o["ts"], "none")
        return o

    def build_args(self, o, audio, out_base, di=None, outputs=True):
        """di: pass -di (None = only when per-channel transcription is off). outputs: also ask for vtt/csv/json."""
        if di is None:
            di = bool(o["diarize"] and not o["split"])
        a = [CLI, "-m", os.path.join(MODELS_DIR, o["model"]), "-f", audio, "-of", out_base, "-osrt"]
        if outputs and o["o_vtt"]:
            a.append("-ovtt")
        if outputs and o["o_csv"]:
            a.append("-ocsv")
        if outputs and o["o_json"]:
            a.append("-oj")
        lang = (o["lang"] or "en").strip()
        a += ["-l", lang]
        if o["translate"]:
            a.append("-tr")
        if o["prompt"].strip():
            a += ["--prompt", o["prompt"].strip()]
        if o["mc0"]:
            if o["prompt"].strip():
                # -mc 0 would throw the Names hint away along with the context, so keep just enough room for it
                a += ["-mc", str(hint_context_tokens(o["prompt"])), "--carry-initial-prompt"]
            else:
                a += ["-mc", "0"]
        if o["sns"]:
            a.append("-sns")
        if di:
            a.append("-di")
        if o["vad"] and o["vad_model"]:
            a += ["--vad", "-vm", os.path.join(MODELS_DIR, o["vad_model"])]
            if abs(float(o["vad_thold"]) - 0.5) > 1e-6:
                a += ["-vt", f'{float(o["vad_thold"]):.2f}']
        a += ["-t", str(o["threads"])]
        if int(o["beam"]) != 5:
            a += ["-bs", str(o["beam"])]
        if int(o["best"]) != 5:
            a += ["-bo", str(o["best"])]
        if o["nogpu"]:
            a.append("-ng")
        if o["extra"].strip():
            a += o["extra"].split()
        a.append("-pp")
        return a

    def update_command(self):
        if not hasattr(self, "txt_cmd"):
            return
        try:
            o = self.snapshot()
            audio = self.files[0] if self.files else r"C:\path\to\recording.wav"
            base = os.path.join(os.path.dirname(audio), os.path.splitext(os.path.basename(audio))[0])
            args, lines = self.build_args(o, audio, base), []
            for x in args[1:]:  # keep each flag on one line with its value
                if lines and lines[-1].startswith("-") and " " not in lines[-1] and not x.startswith("-"):
                    lines[-1] += " " + ps_quote(x)
                else:
                    lines.append(ps_quote(x))
            cmd = "& " + ps_quote(args[0]) + " `\n    " + " `\n    ".join(lines)
            if o["split"]:
                cmd += ("\n# Stereo recordings: this runs twice, once on the left channel (speaker 0) and once on the right\n"
                        "# (speaker 1), each as a mono wav; the results are merged by time. Mono files run once.")
            if len(self.files) > 1:
                cmd += f"\n# ...repeated for the other {len(self.files) - 1} file(s)"
            self._set_text(self.txt_cmd, cmd)
        except Exception:
            pass

    def copy_command(self):
        self.root.clipboard_clear()
        self.root.clipboard_append(self.txt_cmd.get("1.0", "end").strip())
        self.status.set("Command copied to clipboard.")

    # ---- text widgets
    def _set_text(self, widget, text):
        widget.configure(state="normal")
        widget.delete("1.0", "end")
        widget.insert("1.0", text)
        widget.configure(state="disabled")

    def _append(self, widget, text):
        widget.configure(state="normal")
        widget.insert("end", text)
        widget.see("end")
        widget.configure(state="disabled")

    # ---- running
    def start(self):
        if self.running:
            return
        if not self.files:
            messagebox.showinfo("Nothing to do", "Drop one or more recordings onto the window first.")
            return
        if not os.path.exists(CLI):
            messagebox.showinfo("whisper.cpp is not installed", "Install the whisper.cpp program first "
                                "(it is the engine that does the transcribing). The next window will do it.")
            UpdateDialog(self)
            return
        o = self.snapshot()
        if not o["model"]:
            messagebox.showerror("No model", f"No Whisper model (.bin) found in\n{MODELS_DIR}")
            return
        if o["vad"] and not o["vad_model"]:
            messagebox.showerror("No VAD model", "VAD is ticked but no silero model was found in the models folder.")
            return
        if not any((o["o_txt"], o["o_srt"], o["o_vtt"], o["o_csv"], o["o_json"], o["merge"])):
            messagebox.showinfo("No output", "Tick at least one export format (.txt, .srt, ...).")
            return
        self.running, self.cancel_flag = True, False
        self.go_btn.configure(text="Cancel", command=self.cancel)
        self._set_text(self.txt_preview, "")
        self._set_text(self.txt_log, "")
        self.progress["value"] = 0
        threading.Thread(target=self.worker, args=(list(self.files), o), daemon=True).start()

    def cancel(self):
        self.cancel_flag = True
        if self.proc and self.proc.poll() is None:
            try:
                self.proc.terminate()
            except Exception:
                pass

    def worker(self, files, o):
        q = self.q
        results, failures = [], []
        t_all = time.time()
        o = dict(o, merge_to=None)
        if o["merge"]:  # explicit "Append to file" target, else a fresh file named after the first recording
            first = files[0]
            o["merge_to"] = o["append_path"].strip() or unique_path(os.path.join(
                o["outdir"].strip() or os.path.dirname(first), os.path.splitext(os.path.basename(first))[0] + ".txt"))
        for idx, audio in enumerate(files, 1):
            if self.cancel_flag:
                break
            name = os.path.basename(audio)
            tag = f"[{idx}/{len(files)}] "
            q.put(("status", f"{tag}Starting {name}..."))
            q.put(("progress", 0))
            q.put(("log", f"\n===== {name} =====\n"))
            tmp = tempfile.mkdtemp(prefix="whisper_")
            try:
                src = audio
                if os.path.splitext(audio)[1].lower() not in NATIVE_EXTS:
                    ff = find_ffmpeg()
                    if not ff:
                        raise RuntimeError("whisper-cli reads only wav/mp3/flac/ogg and ffmpeg was not found to convert this file.")
                    q.put(("status", f"{tag}Converting {name} with ffmpeg..."))
                    src = os.path.join(tmp, "input.wav")
                    r = subprocess.run([ff, "-y", "-i", audio, "-ar", "16000", "-c:a", "pcm_s16le", src],
                                       capture_output=True, creationflags=NO_WINDOW)
                    if r.returncode != 0:
                        raise RuntimeError("ffmpeg conversion failed:\n" + r.stderr.decode("utf-8", "replace")[-600:])
                t0 = time.time()
                chan_segs = None
                if o["split"]:
                    chans = self.split_channels(src, o, tmp, tag, name)
                    if chans:
                        chan_segs = self.transcribe_channels(chans, o, tmp, tag, name)
                    else:
                        q.put(("log", "Not a splittable stereo recording - transcribing it as one track.\n"))
                if chan_segs is not None:
                    made = self.export_segments(o, audio, chan_segs)
                else:
                    out_base = os.path.join(tmp, "out")
                    mono = self._is_mono_wav(src)  # -di on a mono file only produces '(speaker ?)' noise
                    self.run_whisper(self.build_args(o, src, out_base, di=bool(o["diarize"]) and not mono), tag, name)
                    made = self.export(o, audio, out_base)
                results += [m for m in made if m not in results]
                q.put(("log", f"\nSaved in {time.time() - t0:.0f}s:\n" + "\n".join("  " + m for m in made) + "\n"))
            except Exception as e:
                failures.append(name)
                q.put(("log", f"\nERROR: {e}\n"))
                if str(e) == "Cancelled":
                    break
            finally:
                shutil.rmtree(tmp, ignore_errors=True)
        self.proc = None
        q.put(("done", results, failures, time.time() - t_all, o))

    def run_whisper(self, args, tag, name, label="", lo=0, hi=100, prefix=""):
        """Run one whisper-cli pass; progress is mapped onto lo..hi of the bar. Raises on failure or cancel."""
        self.q.put(("log", " ".join(ps_quote(x) for x in args) + "\n\n"))
        self.proc = subprocess.Popen(args, cwd=RELEASE_DIR, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                     creationflags=NO_WINDOW)
        threads = [threading.Thread(target=self._pump, args=(self.proc.stdout, "seg", tag, name, label, lo, hi, prefix), daemon=True),
                   threading.Thread(target=self._pump, args=(self.proc.stderr, "err", tag, name, label, lo, hi, prefix), daemon=True)]
        for t in threads:
            t.start()
        rc = self.proc.wait()
        for t in threads:
            t.join(timeout=3)
        if self.cancel_flag:
            raise RuntimeError("Cancelled")
        out_srt = args[args.index("-of") + 1] + ".srt"
        if rc != 0 or not os.path.exists(out_srt):
            raise RuntimeError(f"whisper-cli exited with code {rc}. See the Log tab.")

    def _pump(self, stream, kind, tag, name, label="", lo=0, hi=100, prefix=""):
        for raw in iter(stream.readline, b""):
            line = raw.decode("utf-8", "replace")
            if kind == "err":
                m = re.search(r"progress\s*=\s*(\d+)%", line)
                if m:
                    pct = int(m.group(1))
                    self.q.put(("progress", lo + pct * (hi - lo) / 100))
                    self.q.put(("status", f"{tag}Transcribing {name}{' - ' + label if label else ''}... {pct}%"))
                    continue
                self.q.put(("log", line))
            else:
                self.q.put(("seg", prefix + line))

    # ---- stereo calls: one pass per channel, merged by time
    def split_channels(self, src, o, tmp, tag, name):
        """Write mono left/right wavs into tmp. Returns (left, right) or None when the file isn't stereo/splittable."""
        self.q.put(("status", f"{tag}Splitting {name} into two channels..."))
        d0, d1 = os.path.join(tmp, "ch0.wav"), os.path.join(tmp, "ch1.wav")
        stats = {}
        wav = src
        for attempt in (0, 1):  # attempt 1: decode with ffmpeg (non-wav input, or wav that isn't 16-bit PCM)
            res = split_stereo_wav(wav, d0, d1, gate=o["gate"], stats=stats) if wav.lower().endswith(".wav") else None
            if res:
                if stats.get("muted"):
                    self.q.put(("log", "Crosstalk gate muted %.1f%% of the left and %.1f%% of the right channel.\n"
                                % (100 * stats["muted"][0], 100 * stats["muted"][1])))
                return d0, d1
            ff = find_ffmpeg()
            if attempt == 1 or not ff or res is False and self._is_mono_wav(wav):
                return None
            wav = os.path.join(tmp, "stereo.wav")
            if not to_stereo_wav(ff, src, wav):
                return None
        return None

    @staticmethod
    def _is_mono_wav(path):
        try:
            with wave.open(path, "rb") as w:
                return w.getnchannels() != 2
        except (wave.Error, EOFError, OSError):
            return False

    def transcribe_channels(self, chans, o, tmp, tag, name):
        segs = []
        for ch, path in enumerate(chans):
            who = o[f"spk{ch}"].strip() or f"speaker {ch}"
            base = os.path.join(tmp, f"ch{ch}")
            args = self.build_args(o, path, base, di=False, outputs=False)
            self.run_whisper(args, tag, name, label=f"channel {ch + 1} of 2 ({who})", lo=ch * 50, hi=ch * 50 + 50,
                             prefix=f"[{who}] ")
            segs += [(s, e, t, str(ch)) for s, e, t in parse_srt(base + ".srt")]
        segs.sort(key=lambda x: (x[0], x[1]))
        return segs

    def export(self, o, audio, out_base):
        """Move/convert whisper's temp outputs next to the recording (or the chosen folder)."""
        dest_dir = o["outdir"].strip() or os.path.dirname(audio)
        os.makedirs(dest_dir, exist_ok=True)
        stem = os.path.splitext(os.path.basename(audio))[0]
        made = []
        names = {"0": o["spk0"], "1": o["spk1"]} if o["diarize"] else {}
        segs = [(s, e, name_speakers("txt", t, names)) for s, e, t in parse_srt(out_base + ".srt")]
        made += self._emit_txt(o, audio, dest_dir, stem, render_text(segs, o["ts_mode"], o["paras"] and o["ts_mode"] == "none"))
        for key, ext in (("o_srt", ".srt"), ("o_vtt", ".vtt"), ("o_csv", ".csv"), ("o_json", ".json")):
            if o[key] and os.path.exists(out_base + ext):
                p = unique_path(os.path.join(dest_dir, stem + ext))
                if names:
                    with open(out_base + ext, "r", encoding="utf-8", errors="replace", newline="") as f:
                        body = f.read()
                    with open(p, "w", encoding="utf-8", newline="") as f:
                        f.write(name_speakers(ext[1:], body, names))
                else:
                    shutil.copyfile(out_base + ext, p)
                made.append(p)
        return made

    def _emit_txt(self, o, audio, dest_dir, stem, text):
        """Write the .txt (or append it to the merged transcript); returns the paths written."""
        if o["merge_to"]:
            return [self.append_to_file(o["merge_to"], text, os.path.basename(audio), o["headings"])]
        if o["o_txt"]:
            p = unique_path(os.path.join(dest_dir, stem + ".txt"))
            with open(p, "w", encoding="utf-8", newline="\n") as f:
                f.write(text)
            return [p]
        return []

    def export_segments(self, o, audio, segs):
        """Export for per-channel transcription: segs are (start, end, text, channel) already merged by time."""
        dest_dir = o["outdir"].strip() or os.path.dirname(audio)
        os.makedirs(dest_dir, exist_ok=True)
        stem = os.path.splitext(os.path.basename(audio))[0]
        names = {"0": o["spk0"], "1": o["spk1"]}
        made = self._emit_txt(o, audio, dest_dir, stem, render_text(
            [(s, e, labeled(t, ch, names)) for s, e, t, ch in segs], o["ts_mode"], o["paras"] and o["ts_mode"] == "none"))
        for key, ext, fn in (("o_srt", ".srt", merged_srt), ("o_vtt", ".vtt", merged_vtt),
                             ("o_csv", ".csv", merged_csv), ("o_json", ".json", merged_json)):
            if o[key]:
                p = unique_path(os.path.join(dest_dir, stem + ext))
                with open(p, "w", encoding="utf-8", newline="") as f:
                    f.write(fn(segs, names))
                made.append(p)
        return made

    def append_to_file(self, path, text, name, heading):
        """Add one recording's transcript to the end of a (possibly existing) UTF-8 text file."""
        os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
        prefix = ""
        if os.path.exists(path) and os.path.getsize(path) > 0:
            with open(path, "rb") as f:
                head = f.read(2)
                f.seek(-1, os.SEEK_END)
                last = f.read(1)
            if head in (b"\xff\xfe", b"\xfe\xff"):
                raise RuntimeError(f"{os.path.basename(path)} is UTF-16 text; re-save it as UTF-8 before appending.")
            prefix = ("" if last == b"\n" else "\n") + "\n"  # blank line between recordings
        with open(path, "a", encoding="utf-8", newline="\n") as f:
            f.write(prefix + (f"=== {name} ===\n\n" if heading else "") + text)
        self.q.put(("log", f"Appended to {path}\n"))
        return path

    def refresh_models(self):
        """Re-scan the models folder (after a download) and update the dropdowns."""
        self.whisper_models, self.vad_models = list_models()
        self.model_cb.configure(values=self.whisper_models)
        self.vad_cb.configure(values=self.vad_models)
        if self.whisper_models and self.v["model"].get() not in self.whisper_models:
            self.v["model"].set(self.whisper_models[0])
        if self.vad_models and self.v["vad_model"].get() not in self.vad_models:
            self.v["vad_model"].set(self.vad_models[0])

    # ---- UI-thread queue pump
    def poll(self):
        try:
            while True:
                msg = self.q.get_nowait()
                kind = msg[0]
                if kind == "log":
                    self._append(self.txt_log, msg[1])
                elif kind == "seg":
                    self._append(self.txt_preview, msg[1])
                elif kind == "progress":
                    self.progress["value"] = msg[1]
                elif kind == "status":
                    self.status.set(msg[1])
                elif kind == "done":
                    self.finish(*msg[1:])
        except queue.Empty:
            pass
        self.root.after(100, self.poll)

    def finish(self, results, failures, elapsed, o):
        self.running = False
        self.go_btn.configure(text="Transcribe", command=self.start)
        if self.cancel_flag:
            self.status.set("Cancelled.")
            return
        self.progress["value"] = 100 if not failures else self.progress["value"]
        if failures:
            self.status.set(f"Finished with errors ({len(failures)} failed) in {elapsed:.0f}s - see the Log tab.")
            messagebox.showwarning("Some files failed", "\n".join(failures))
        else:
            self.status.set(f"Done in {elapsed:.0f}s - {len(results)} file(s) written.")
        if results and o["open_when_done"] and not failures:
            try:
                subprocess.Popen(["explorer", "/select,", os.path.normpath(results[0])])
            except Exception:
                pass


# ---------------------------------------------------------------- model / program update checker
HF_REPOS = [  # (repo, kind, filenames worth listing even when not installed)
    ("ggerganov/whisper.cpp", "Whisper model", re.compile(r"^ggml-large-v([3-9]|\d\d)(-turbo)?(-q\d_\d)?\.bin$")),
    ("ggml-org/whisper-vad", "VAD model", re.compile(r"^ggml-silero-.*\.bin$")),
]
RELEASES_API = "https://api.github.com/repos/ggml-org/whisper.cpp/releases/latest"
RELEASES_LIST_API = "https://api.github.com/repos/ggml-org/whisper.cpp/releases?per_page=15"
RELEASES_PAGE = "https://github.com/ggml-org/whisper.cpp/releases"
# Windows builds are attached to the nightly (bNNNN) releases. Asset names seen so far, newest naming first.
WHISPER_ASSETS = {
    "CUDA 12.4 - NVIDIA GPU (recommended)": [r"^whisper-bin-win-cuda-12\.4\.0-x64\.zip$", r"^whisper-cublas-12\.4\.0-bin-x64\.zip$"],
    "CPU only - any PC": [r"^whisper-bin-x64\.zip$"],
}


def http_get(url):
    req = urllib.request.Request(url, headers={"User-Agent": "WhisperTranscriber"})
    return urllib.request.urlopen(req, timeout=20)


def http_json(url, follow=True):
    """GET a JSON endpoint, following Hugging Face's 'Link: rel=next' pagination (unless follow=False)."""
    items = []
    while url:
        with http_get(url) as r:
            data = json.load(r)
            link = r.headers.get("Link", "")
        if isinstance(data, list):
            items += data
        else:
            return data
        m = re.search(r'<([^>]+)>;\s*rel="next"', link) if follow else None
        url = m.group(1) if m else None
    return items


# ---- installing whisper.cpp from a raw Windows build zip
def whisper_zip_entry(zip_path):
    """Name of whisper-cli.exe inside the zip (the shallowest one), or None if this isn't a whisper.cpp build."""
    try:
        with zipfile.ZipFile(zip_path) as zf:
            hits = [n for n in zf.namelist() if posixpath.basename(n).lower() == "whisper-cli.exe"]
    except (zipfile.BadZipFile, OSError):
        return None
    return min(hits, key=lambda n: n.count("/")) if hits else None


def whisper_version(exe):
    """Version string reported by a whisper-cli.exe ('1.9.6'), or None if it will not run."""
    try:
        r = subprocess.run([exe, "--version"], capture_output=True, cwd=os.path.dirname(exe), creationflags=NO_WINDOW, timeout=120)
    except (OSError, subprocess.SubprocessError):
        return None
    m = re.search(r"version:\s*([\d.]+)", (r.stdout + r.stderr).decode("utf-8", "replace"))
    return m.group(1) if r.returncode == 0 and m else None


def install_whisper_zip(zip_path, progress=None):
    """Install a raw whisper.cpp Windows zip into the Release folder.

    Only what the app needs is extracted: whisper-cli.exe plus every DLL beside it (the other example/test
    programs are skipped). Files go to a staging folder first and are test-run before anything is replaced; the
    existing Release folder is kept as Release.bak-<version>. Returns (new_version, backup_path_or_None).
    """
    entry = whisper_zip_entry(zip_path)
    if not entry:
        raise ValueError("This zip has no whisper-cli.exe, so it is not a whisper.cpp Windows build.")
    folder = posixpath.dirname(entry)
    stage = tempfile.mkdtemp(prefix=".whisper_stage_", dir=APP_DIR)  # same drive as Release: the final swap is a rename
    try:
        with zipfile.ZipFile(zip_path) as zf:
            members = [i for i in zf.infolist()
                       if not i.is_dir() and posixpath.dirname(i.filename) == folder
                       and (posixpath.basename(i.filename).lower() == "whisper-cli.exe" or i.filename.lower().endswith(".dll"))]
            total, done = sum(i.file_size for i in members) or 1, 0
            for info in members:
                with zf.open(info) as src, open(os.path.join(stage, posixpath.basename(info.filename)), "wb") as dst:
                    while True:
                        chunk = src.read(1 << 20)
                        if not chunk:
                            break
                        dst.write(chunk)
                        done += len(chunk)
                        if progress:
                            progress(done / total)
        new_ver = whisper_version(os.path.join(stage, "whisper-cli.exe"))
        if not new_ver:
            raise RuntimeError("The extracted whisper-cli.exe will not start (wrong build for this PC, or a DLL is missing). "
                               "Nothing was changed.")
        backup = None
        if os.path.exists(CLI):
            backup = unique_path(f"{RELEASE_DIR}.bak-{whisper_version(CLI) or 'old'}")
            os.replace(RELEASE_DIR, backup)  # fails (and changes nothing) if a transcription is using it
        elif os.path.isdir(RELEASE_DIR):
            shutil.rmtree(RELEASE_DIR, ignore_errors=True)  # an empty/placeholder Release folder
        os.replace(stage, RELEASE_DIR)
        return new_ver, backup
    finally:
        shutil.rmtree(stage, ignore_errors=True)


def find_whisper_asset(kind):
    """Newest published Windows zip of the chosen build: dict(name, url, size, sha, tag) or None."""
    patterns = [re.compile(p) for p in WHISPER_ASSETS[kind]]
    for rel in http_json(RELEASES_LIST_API, follow=False):
        for pat in patterns:
            for a in rel.get("assets", []):
                if pat.match(a["name"]):
                    digest = a.get("digest") or ""
                    return dict(name=a["name"], url=a["browser_download_url"], size=a.get("size"), tag=rel["tag_name"],
                                sha=digest.split(":", 1)[1] if digest.startswith("sha256:") else None)
    return None


def download_file(url, dest, size=None, sha=None, progress=None, cancelled=lambda: False):
    """Stream url to dest, verifying length and SHA-256 when known. progress(done_bytes, total_bytes)."""
    h, got = hashlib.sha256(), 0
    with http_get(url) as r, open(dest, "wb") as f:
        total = int(r.headers.get("Content-Length") or size or 0)
        while True:
            if cancelled():
                raise RuntimeError("Cancelled")
            chunk = r.read(1 << 20)
            if not chunk:
                break
            f.write(chunk)
            h.update(chunk)
            got += len(chunk)
            if progress:
                progress(got, total)
    if size and got != size:
        raise RuntimeError(f"download incomplete ({got} of {size} bytes)")
    if sha and h.hexdigest().lower() != sha.lower():
        raise RuntimeError("SHA-256 mismatch - file discarded")


def human_size(n):
    if n is None:
        return ""
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return f"{n:.0f} {unit}" if unit in ("B", "KB") else f"{n:.2f} {unit}"
        n /= 1024


def version_tuple(s):
    return tuple(int(x) for x in re.findall(r"\d+", s or "")[:4])


# Short guidance shown in the update window's Notes box when an entry is selected.
# Each entry: what it is / pros / cons / when to choose it.
MODEL_NOTES = {
    "ggml-large-v3.bin": (
        "OpenAI's most accurate Whisper model at full quality (16-bit).",
        "Best accuracy, especially with accents, background noise, crosstalk and technical words.",
        "Biggest file (about 3 GB) and needs about 3 GB of free GPU memory. Roughly 2x slower than turbo; very slow without a GPU.",
        "Important calls where wording matters, you have an NVIDIA GPU with 6 GB+ of memory, and a few extra seconds do not matter. "
        "Also the better choice for 'Translate to English'."),
    "ggml-large-v3-turbo.bin": (
        "large-v3 with a slimmed-down decoder (4 layers instead of 32), re-trained to stay accurate.",
        "About twice as fast as large-v3 here, uses about half the memory, and the accuracy is very close - the best all-round choice.",
        "Slightly more mistakes than large-v3 on hard audio (heavy accents, noise, overlapping voices). Not trained for translation, "
        "so 'Translate to English' works poorly.",
        "Your everyday model. Start here; move to large-v3 only if you see missed or wrong words."),
    "ggml-large-v3-q5_0.bin": (
        "large-v3 'compressed' to 5 bits per weight (quantized).",
        "About a third of the size (about 1 GB) and far less memory, with only a small loss in accuracy. Much faster than full large-v3 on a CPU.",
        "A little less accurate than full large-v3, mostly on difficult audio. On a fast GPU it is not noticeably faster, so there is little "
        "reason to use it if you have the memory for the full file.",
        "A small GPU (4 GB), a laptop with little memory, or CPU-only use where you still want large-v3 quality."),
    "ggml-large-v3-turbo-q8_0.bin": (
        "Turbo compressed to 8 bits per weight.",
        "About half the size of turbo (0.8 GB) with accuracy that is practically identical.",
        "Saves disk and memory but gives little speed-up on a GPU. Not trained for translation (same as turbo).",
        "Turbo quality on a PC that is short of memory or disk."),
    "ggml-large-v3-turbo-q5_0.bin": (
        "Turbo compressed to 5 bits per weight - the smallest large-class model.",
        "Tiny (about 0.55 GB), fast on a CPU, runs almost anywhere.",
        "Small accuracy drop versus turbo, noticeable mostly on noisy or accented audio.",
        "CPU-only PCs, old laptops, or when download size matters most."),
    "ggml-silero-v6.2.0.bin": (
        "A VAD model: 'voice activity detection'. A tiny neural network (under 1 MB) that marks where someone is actually "
        "speaking. The app cuts the silence and noise out first and gives Whisper only the speech.",
        "Stops hallucinations such as 'Thank you. Thank you. Thank you.' during silence, speeds things up on calls with long quiet "
        "stretches, and keeps timestamps tidy. Strongly recommended for phone recordings.",
        "Can occasionally clip very quiet speech or the first word (raise or lower 'VAD threshold' in the app if so). Does not change "
        "what Whisper hears in the speech itself.",
        "Keep this one ticked for call recordings. This is the newest silero version."),
    "ggml-silero-v5.1.2.bin": (
        "The previous silero VAD model (voice activity detection - see v6.2.0 for what that is).",
        "Older but well-tested and stable, so it behaves the same as before if you tuned your settings around it.",
        "Slightly older detection than v6.2.0.",
        "Only if v6.2.0 clips words on your recordings; otherwise use v6.2.0."),
    "whisper.cpp": (
        "The program that actually runs the models (whisper-cli.exe plus its DLLs, in the Release folder). The models are just data; "
        "this is the engine.",
        "Updates bring speed-ups, GPU/driver compatibility and fixes. Installing keeps your old version as Release.bak-<version>, so "
        "you can roll back.",
        "The CUDA build is large (about 735 MB) and needs an NVIDIA GPU. The CPU-only build is tiny (about 9 MB) but many times slower.",
        "CUDA 12.4 if you have an NVIDIA graphics card, CPU only otherwise. Already have a zip? Use 'Install from zip...'."),
}
MODEL_NOTES_GENERIC = [  # (pattern, same four fields) for models you add by hand
    (r"large", ("A large Whisper model.", "High accuracy.", "Big and slow without a GPU.", "When accuracy matters most.")),
    (r"medium", ("A mid-size Whisper model (about 1.5 GB).", "Good accuracy at a moderate speed.",
                 "Clearly less accurate than the large models.", "A mid-range GPU or patient CPU use.")),
    (r"small", ("A small Whisper model (about 0.5 GB).", "Fast, runs on modest hardware.", "Noticeably less accurate, especially on phone audio.",
                "Quick drafts.")),
    (r"(base|tiny)", ("A very small Whisper model.", "Very fast.", "Lowest accuracy; will miss and mangle words on calls.",
                      "Testing only.")),
]
NOTES_DEFAULT = (
    "Pick what to install\n"
    "- Not sure?  ggml-large-v3-turbo.bin + ggml-silero-v6.2.0.bin. Fast, very accurate, a sensible default.\n"
    "- Maximum accuracy?  Add ggml-large-v3.bin (larger and about 2x slower). You can keep several and choose per run in the Model box.\n"
    "- Small GPU, little disk, or no GPU?  Use a q5_0 or q8_0 file - the same model, compressed (smaller, slightly less accurate).\n"
    "- VAD model:  always get one for call recordings - it removes silence so Whisper does not hallucinate.\n"
    "Click any row for its pros, cons and when to choose it."
)


def model_notes(name):
    """The four note fields for a row name, or None."""
    if name in MODEL_NOTES:
        return MODEL_NOTES[name]
    low = name.lower()
    for pat, fields in MODEL_NOTES_GENERIC:
        if re.search(pat, low):
            return fields
    return None


def auto_scrollbar(sb):
    """yscrollcommand that shows the scrollbar only when the content actually overflows."""
    def set_(lo, hi):
        if float(lo) <= 0.0 and float(hi) >= 1.0:
            sb.grid_remove()
        else:
            sb.grid()
        sb.set(lo, hi)
    return set_


class UpdateDialog:
    """Compares the models folder and whisper.cpp build with what is published, and downloads on request."""

    def __init__(self, app, install_zip=None):
        self.app, self.q, self.busy, self.stop = app, queue.Queue(), False, False
        self.rows = {}
        self.installing = False
        top = self.top = tk.Toplevel(app.root, background=CARD)
        top.title("Models and whisper.cpp - install / update")
        top.transient(app.root)
        top.protocol("WM_DELETE_WINDOW", self.close)
        top.columnconfigure(0, weight=1)
        top.rowconfigure(1, weight=1)
        self.info = tk.StringVar(value="Checking Hugging Face and GitHub...")
        ttk.Label(top, textvariable=self.info, wraplength=840, justify="left").grid(row=0, column=0, sticky="ew", padx=10, pady=(10, 4))
        cols = ("kind", "installed", "available", "status")
        # the theme's fixed 20px rows clip text on scaled displays: size rows from the real font height
        self.row_h = row_h = tkfont.nametofont("TkDefaultFont").metrics("linespace") + 10
        ttk.Style().configure("Treeview", rowheight=row_h)
        tf = ttk.Frame(top)
        tf.grid(row=1, column=0, sticky="nsew", padx=10)
        tf.columnconfigure(0, weight=1)
        tf.rowconfigure(0, weight=1)
        self.tree = ttk.Treeview(tf, columns=cols, show="tree headings", selectmode="extended", height=8)
        vsb = ttk.Scrollbar(tf, orient="vertical", command=self.tree.yview)
        self.tree.configure(yscrollcommand=auto_scrollbar(vsb))  # scrollbar appears only when the list overflows
        k = max(top.winfo_fpixels("1i") / 96.0, 1.0)  # column widths are pixels: scale them with the display
        for c, text, w in (("#0", "File", 270), ("kind", "Type", 120), ("installed", "Installed", 95),
                           ("available", "Available", 95), ("status", "Status", 220)):
            self.tree.heading(c, text=text, anchor="w")
            self.tree.column(c, width=int(w * k), anchor="w")
        self.tree.grid(row=0, column=0, sticky="nsew")
        vsb.grid(row=0, column=1, sticky="ns")
        self.tree.bind("<Double-1>", lambda e: self.open_page_if_program())
        self.tree.bind("<<TreeviewSelect>>", lambda e: self.show_notes())
        nf = ttk.LabelFrame(top, text=" Notes - select an entry above ", padding=6)
        nf.grid(row=2, column=0, sticky="ew", padx=10, pady=(8, 0))
        nf.columnconfigure(0, weight=1)
        self.notes_frame = nf
        self.notes = tk.Text(nf, height=9, wrap="word", relief="flat", background=top.cget("background"),
                             font=tkfont.nametofont("TkDefaultFont"), state="disabled", cursor="arrow")
        nsb = ttk.Scrollbar(nf, orient="vertical", command=self.notes.yview)
        self.notes.configure(yscrollcommand=auto_scrollbar(nsb))
        self.notes.grid(row=0, column=0, sticky="ew")
        nsb.grid(row=0, column=1, sticky="ns")
        bold = tkfont.nametofont("TkDefaultFont").copy()
        bold.configure(weight="bold")
        self.notes.tag_configure("lbl", font=bold)
        self.notes.on_card = True  # sits on the card colour rather than the (darker) field colour
        self.notes.tag_configure("head", font=bold, foreground=ACCENT_TEXT)
        app.dialogs.append(self)
        set_titlebar_dark(top, DARK)
        bot = ttk.Frame(top)
        bot.grid(row=3, column=0, sticky="ew", padx=10, pady=10)
        bot.columnconfigure(1, weight=1)
        self.dl_btn = ttk.Button(bot, text="Download selected", command=self.download_selected, state="disabled")
        self.dl_btn.grid(row=0, column=0)
        self.bar = ttk.Progressbar(bot, mode="determinate", maximum=100)
        self.bar.grid(row=0, column=1, sticky="ew", padx=10)
        ttk.Button(bot, text="Re-check", command=self.check).grid(row=0, column=2)
        self.program_page = RELEASES_PAGE
        ttk.Button(bot, text="whisper.cpp download page", command=lambda: webbrowser.open(self.program_page)).grid(row=0, column=3, padx=(6, 0))
        ttk.Button(bot, text="Close", command=self.close).grid(row=0, column=4, padx=(6, 0))
        self.note = tk.StringVar(value="Select model rows and click Download. Nothing is downloaded until you do.")
        ttk.Label(bot, textvariable=self.note, style="Muted.TLabel").grid(row=1, column=0, columnspan=5, sticky="w", pady=(6, 0))
        prog = ttk.LabelFrame(top, text=" whisper.cpp program (the engine that does the transcribing) ", padding=8)
        prog.grid(row=4, column=0, sticky="ew", padx=10, pady=(0, 10))
        prog.columnconfigure(3, weight=1)
        ttk.Label(prog, text="Build").grid(row=0, column=0, sticky="w")
        self.build = tk.StringVar(value=next(iter(WHISPER_ASSETS)))
        ttk.Combobox(prog, textvariable=self.build, values=list(WHISPER_ASSETS), state="readonly", width=34
                     ).grid(row=0, column=1, padx=6)
        self.install_dl_btn = ttk.Button(prog, text="Download & install latest", command=self.download_whisper)
        self.install_dl_btn.grid(row=0, column=2)
        self.install_zip_btn = ttk.Button(prog, text="Install from zip...", command=self.pick_whisper_zip)
        self.install_zip_btn.grid(row=0, column=3, sticky="w", padx=(6, 0))
        ttk.Label(prog, text="Already have a whisper.cpp Windows zip (e.g. whisper-bin-win-cuda-12.4.0-x64.zip)? Use 'Install from zip' - "
                  "only whisper-cli.exe and its DLLs are extracted into the Release folder; the old one is kept as a backup.",
                  style="Muted.TLabel", wraplength=840, justify="left").grid(row=1, column=0, columnspan=4, sticky="w", pady=(6, 0))
        self.show_notes()
        self._autosize()
        self.poll()
        self.check()
        if install_zip:
            top.after(300, lambda: self.install_from_zip(install_zip))

    def close(self):
        self.stop = True
        if self in self.app.dialogs:
            self.app.dialogs.remove(self)
        self.top.destroy()

    def recolor(self):
        """Called by the main window after a light/dark switch."""
        self.top.configure(background=CARD)
        self.notes.configure(background=CARD, foreground=TEXT, insertbackground=TEXT)
        self.notes.tag_configure("head", foreground=ACCENT_TEXT)
        self.app._recolor_tree(self.top)
        set_titlebar_dark(self.top, DARK)

    # ---- notes box
    def show_notes(self):
        sel = [self.rows[i] for i in self.tree.selection() if i in self.rows]
        t = self.notes
        t.configure(state="normal")
        t.delete("1.0", "end")
        if not sel:
            self.notes_frame.configure(text=" Notes - select an entry above ")
            head, _, rest = NOTES_DEFAULT.partition("\n")
            t.insert("end", head + "\n", "head")
            t.insert("end", rest)
        elif len(sel) > 1:
            self.notes_frame.configure(text=f" Notes - {len(sel)} entries selected ")
            todo = [r for r in sel if not r.get("program") and r["status"] != "Up to date"]
            t.insert("end", f"{len(sel)} entries selected.\n", "head")
            t.insert("end", "Will download: " + (", ".join(f"{r['name']} ({human_size(r['size'])})" for r in todo) or "nothing (all up to date)")
                     + (f"\nTotal: {human_size(sum(r['size'] or 0 for r in todo))}" if todo else "")
                     + "\n\nClick a single row to read its pros and cons.")
        else:
            r = sel[0]
            name = "whisper.cpp" if r.get("program") else r["name"]
            self.notes_frame.configure(text=f" Notes - {name} ")
            t.insert("end", (r.get("title") or name) + "\n", "head")
            fields = model_notes(name)
            if fields:
                for label, text in zip(("What it is: ", "Pros: ", "Cons: ", "Choose it if: "), fields):
                    t.insert("end", label, "lbl")
                    t.insert("end", text + "\n")
            else:
                t.insert("end", "No notes for this file.")
        t.configure(state="disabled")
        t.yview_moveto(0)

    def _autosize(self):
        """Grow the window to fit the list (up to the screen height); the list scrolls only if it still does not fit."""
        top = self.top
        top.update_idletasks()
        sw, sh = top.winfo_screenwidth(), top.winfo_screenheight()
        limit = sh - 140  # title bar, taskbar, a little air
        rows = max(len(self.tree.get_children()), 4)
        self.tree.configure(height=rows)
        top.update_idletasks()
        req = top.winfo_reqheight()
        if req > limit:  # too tall: shrink the list (it gets a scrollbar) rather than the notes/buttons
            rows = max(rows - -(-(req - limit) // self.row_h), 4)
            self.tree.configure(height=rows)
            top.update_idletasks()
            req = top.winfo_reqheight()
        w, h = min(max(top.winfo_reqwidth(), 920), sw - 40), min(req, limit)
        root = self.app.root  # sit just inside the main window's top-left, kept fully on screen
        x = max(min(root.winfo_rootx() + 40, sw - w - 20), 0)
        y = max(min(root.winfo_rooty() + 40, sh - h - 80), 0)
        top.geometry(f"{w}x{h}+{x}+{y}")
        top.minsize(min(w, 760), min(h, 420))

    def open_page_if_program(self):
        sel = self.tree.selection()
        if sel and self.rows.get(sel[0], {}).get("program"):
            webbrowser.open(self.program_page)

    # ---- checking
    def check(self):
        if self.busy:
            return
        self.busy = True
        self.dl_btn.configure(state="disabled")
        self.info.set("Checking Hugging Face and GitHub...")
        threading.Thread(target=self._check_thread, daemon=True).start()

    def _check_thread(self):
        rows, errors = [], []
        local = {f: os.path.getsize(os.path.join(MODELS_DIR, f)) for f in os.listdir(MODELS_DIR)
                 if f.lower().endswith(".bin")} if os.path.isdir(MODELS_DIR) else {}
        for repo, kind, pattern in HF_REPOS:
            try:
                for item in http_json(f"https://huggingface.co/api/models/{repo}/tree/main"):
                    name = os.path.basename(item.get("path", ""))
                    if item.get("type") != "file" or not name.endswith(".bin"):
                        continue
                    if not (pattern.match(name) or name in local):
                        continue
                    size = (item.get("lfs") or {}).get("size", item.get("size"))
                    sha = (item.get("lfs") or {}).get("oid")
                    have = local.get(name)
                    if have is None:
                        status = "Not installed"
                    elif have == size:
                        status = "Up to date"
                    else:
                        status = "Different from published version - update available"
                    rows.append(dict(name=name, kind=kind, repo=repo, path=item["path"], size=size, sha=sha,
                                     local=have, status=status))
            except Exception as e:
                errors.append(f"{repo}: {e}")
        program = None
        try:
            rel = http_json(RELEASES_API)
            installed = (whisper_version(CLI) or "?") if os.path.exists(CLI) else "(none)"
            latest = rel.get("tag_name", "?")
            newer = installed == "(none)" or (version_tuple(latest) > version_tuple(installed) if installed != "?" else False)
            program = dict(name="whisper.cpp (whisper-cli.exe)", kind="Program", installed=installed, latest=latest,
                           status=("Not installed" if installed == "(none)" else "Newer release available") if newer else "Up to date",
                           date=(rel.get("published_at") or "")[:10], page=RELEASES_PAGE)
            # Windows binaries are attached to the matching nightly release (bNNNN), not the vX.Y.Z one
            nightly = re.search(r"releases/tag/(b\d+)", rel.get("body") or "")
            if nightly:
                program["page"] = f"{RELEASES_PAGE}/tag/{nightly.group(1)}"
                program["nightly"] = nightly.group(1)
        except Exception as e:
            errors.append(f"GitHub: {e}")
        self.q.put(("rows", rows, program, errors))

    # ---- downloading
    def download_selected(self):
        picks = [self.rows[i] for i in self.tree.selection() if i in self.rows and not self.rows[i].get("program")
                 and self.rows[i]["status"] != "Up to date"]
        if not picks:
            messagebox.showinfo("Nothing to download", "Select one or more models that are 'Not installed' or have an update.", parent=self.top)
            return
        total = sum(p["size"] or 0 for p in picks)
        replaced = [p["name"] for p in picks if p["local"] is not None]
        msg = "Download from Hugging Face:\n\n" + "\n".join(f"  {p['name']}  ({human_size(p['size'])})" for p in picks)
        msg += f"\n\nTotal: {human_size(total)}"
        if replaced:
            msg += "\n\nExisting copies of " + ", ".join(replaced) + " will be renamed to *.old (not deleted)."
        if not messagebox.askyesno("Download models?", msg, parent=self.top):
            return
        self.busy = True
        self.dl_btn.configure(state="disabled")
        threading.Thread(target=self._download_thread, args=(picks,), daemon=True).start()

    def _download_thread(self, picks):
        done_names, failed = [], []
        for n, p in enumerate(picks, 1):
            tmp = tempfile.mkdtemp(prefix="whisper_dl_")
            try:
                dest_tmp = os.path.join(tmp, p["name"])
                h, got = hashlib.sha256(), 0
                with http_get(f"https://huggingface.co/{p['repo']}/resolve/main/{p['path']}") as r, open(dest_tmp, "wb") as f:
                    total = int(r.headers.get("Content-Length") or p["size"] or 0)
                    last = 0
                    while True:
                        if self.stop:
                            raise RuntimeError("Cancelled")
                        chunk = r.read(1 << 20)
                        if not chunk:
                            break
                        f.write(chunk)
                        h.update(chunk)
                        got += len(chunk)
                        if time.time() - last > 0.2:
                            last = time.time()
                            self.q.put(("dl", f"[{n}/{len(picks)}] {p['name']}: {human_size(got)} / {human_size(total)}",
                                        100 * got / total if total else 0))
                if p["size"] and got != p["size"]:
                    raise RuntimeError(f"size mismatch ({got} vs {p['size']})")
                if p["sha"] and h.hexdigest() != p["sha"]:
                    raise RuntimeError("SHA-256 mismatch - file discarded")
                final = os.path.join(MODELS_DIR, p["name"])
                if os.path.exists(final):
                    old = unique_path(final + ".old")
                    os.replace(final, old)
                shutil.move(dest_tmp, final)
                done_names.append(p["name"])
            except Exception as e:
                failed.append(f"{p['name']}: {e}")
            finally:
                shutil.rmtree(tmp, ignore_errors=True)
        self.q.put(("downloaded", done_names, failed))

    # ---- UI-thread queue pump
    def poll(self):
        try:
            while True:
                msg = self.q.get_nowait()
                if msg[0] == "rows":
                    self.show(*msg[1:])
                elif msg[0] == "dl":
                    self.note.set(msg[1])
                    self.bar["value"] = msg[2]
                elif msg[0] == "downloaded":
                    self.bar["value"] = 0
                    self.busy = False
                    self.app.refresh_models()
                    text = f"Downloaded: {', '.join(msg[1]) or 'nothing'}."
                    if msg[2]:
                        text += "  FAILED: " + "; ".join(msg[2])
                        messagebox.showwarning("Some downloads failed", "\n".join(msg[2]), parent=self.top)
                    self.note.set(text)
                    self.check()
                elif msg[0] == "asset":
                    self.confirm_whisper_download(msg[1])
                elif msg[0] == "installed":
                    self.finish_install(*msg[1:])
        except queue.Empty:
            pass
        except tk.TclError:
            return  # dialog closed
        if not self.stop:
            self.top.after(100, self.poll)

    # ---- whisper.cpp program: install from a zip, or download the latest build and install it
    def _lock(self, on):
        self.installing = on
        state = "disabled" if on else "normal"
        self.install_dl_btn.configure(state=state)
        self.install_zip_btn.configure(state=state)

    def _can_install(self):
        if self.installing or self.busy:
            messagebox.showinfo("Please wait", "Another install or download is still running.", parent=self.top)
            return False
        if self.app.running:
            messagebox.showinfo("Transcription running", "Wait for the current transcription to finish (or cancel it) "
                                "before replacing whisper.cpp.", parent=self.top)
            return False
        return True

    def pick_whisper_zip(self):
        p = filedialog.askopenfilename(parent=self.top, title="Choose a whisper.cpp Windows zip",
                                       filetypes=[("whisper.cpp build", "*.zip"), ("All files", "*.*")])
        if p:
            self.install_from_zip(p)

    def install_from_zip(self, path):
        if not self._can_install():
            return
        if not whisper_zip_entry(path):
            messagebox.showerror("Not a whisper.cpp build", f"{os.path.basename(path)} has no whisper-cli.exe inside.\n\n"
                                 "Pick a Windows build such as whisper-bin-win-cuda-12.4.0-x64.zip (CUDA) or "
                                 "whisper-bin-x64.zip (CPU).", parent=self.top)
            return
        self._lock(True)
        threading.Thread(target=self._install_thread, args=(path, None), daemon=True).start()

    def _install_thread(self, path, cleanup_dir):
        name = os.path.basename(path)
        try:
            ver, backup = install_whisper_zip(path, progress=lambda f: self.q.put(
                ("dl", f"Installing {name}: extracting and testing... {int(f * 100)}%", f * 100)))
            self.q.put(("installed", ver, backup, None))
        except Exception as e:
            self.q.put(("installed", None, None, str(e)))
        finally:
            if cleanup_dir:
                shutil.rmtree(cleanup_dir, ignore_errors=True)

    def download_whisper(self):
        if not self._can_install():
            return
        self._lock(True)
        self.note.set("Looking up the latest build on GitHub...")

        def look():
            try:
                asset = find_whisper_asset(self.build.get())
                if not asset:
                    raise RuntimeError("No matching Windows build was found on GitHub. Download a zip from the releases page "
                                       "and use 'Install from zip...'.")
                self.q.put(("asset", asset))
            except Exception as e:
                self.q.put(("installed", None, None, str(e)))
        threading.Thread(target=look, daemon=True).start()

    def confirm_whisper_download(self, asset):
        if not messagebox.askyesno("Download whisper.cpp?", f"Download {asset['name']} ({human_size(asset['size'])}) from the "
                                   f"whisper.cpp release {asset['tag']} on GitHub and install it?\n\nThe current Release folder "
                                   "is kept as a backup.", parent=self.top):
            self._lock(False)
            self.note.set("Cancelled.")
            return
        threading.Thread(target=self._download_whisper_thread, args=(asset,), daemon=True).start()

    def _download_whisper_thread(self, asset):
        tmp = tempfile.mkdtemp(prefix="whisper_dl_")
        try:
            dest = os.path.join(tmp, asset["name"])
            download_file(asset["url"], dest, asset["size"], asset["sha"], cancelled=lambda: self.stop,
                          progress=lambda got, total: self.q.put(
                              ("dl", f"Downloading {asset['name']}: {human_size(got)} / {human_size(total)}",
                               100 * got / total if total else 0)))
            self._install_thread(dest, tmp)
        except Exception as e:
            shutil.rmtree(tmp, ignore_errors=True)
            self.q.put(("installed", None, None, str(e)))

    def finish_install(self, version, backup, error):
        self._lock(False)
        self.bar["value"] = 0
        if error:
            self.note.set("Install failed: " + error)
            messagebox.showerror("whisper.cpp install failed", error, parent=self.top)
            return
        msg = f"whisper.cpp {version} is installed." + (f" The previous version was kept in {os.path.basename(backup)}." if backup else "")
        self.note.set(msg)
        self.app.status.set(msg)
        messagebox.showinfo("whisper.cpp installed", msg, parent=self.top)
        self.check()

    def show(self, rows, program, errors):
        self.busy = False
        self.tree.delete(*self.tree.get_children())
        self.rows = {}
        if program:
            iid = self.tree.insert("", "end", text=program["name"],
                                   values=(program["kind"], program["installed"], program["latest"], program["status"]))
            self.rows[iid] = dict(program=True, title=f"whisper.cpp - you have {program['installed']}, latest is "
                                  f"{program['latest']} ({program['status']})")
        rank = {"Not installed": 1, "Up to date": 2}  # anything else = update available, listed first
        for r in sorted(rows, key=lambda r: (r["kind"], rank.get(r["status"], 0), r["name"])):
            iid = self.tree.insert("", "end", text=r["name"], values=(r["kind"], human_size(r["local"]), human_size(r["size"]), r["status"]))
            r["title"] = (f"{r['name']} - {r['kind']}, {human_size(r['size'])} - "
                          + ("not installed" if r["local"] is None else f"installed ({r['status'].lower()})"))
            self.rows[iid] = r
        updates = [r for r in rows if r["local"] is not None and r["status"] != "Up to date"]
        parts = []
        if errors:
            parts.append("Could not reach: " + "; ".join(errors))
        if updates:
            parts.append(f"{len(updates)} installed model(s) differ from the published version.")
        elif rows and not errors:
            parts.append("All installed models match the published versions.")
        if not os.path.exists(CLI):
            parts.insert(0, "whisper.cpp is not installed yet - click 'Download & install latest' below "
                            "(or 'Install from zip...' if you already have the zip).")
        elif program and program["status"] != "Up to date":
            parts.append(f"whisper.cpp {program['latest']} is out ({program['date']}); you have {program['installed']}. "
                         "Use 'Download & install latest' below - your current version is kept as a backup.")
        if not self.app.whisper_models:
            parts.append("No Whisper model is installed yet: select ggml-large-v3-turbo.bin (fast) or ggml-large-v3.bin "
                         "(most accurate) above and click 'Download selected'.")
        self.program_page = (program or {}).get("page", RELEASES_PAGE)
        self.info.set("  ".join(parts) or "No results.")
        self.dl_btn.configure(state="normal")
        self.show_notes()
        self._autosize()


def main():
    try:
        ctypes.windll.shcore.SetProcessDpiAwareness(1)
    except Exception:
        pass
    root = tk.Tk()
    app = App(root)
    if len(sys.argv) > 1:  # files dropped on the .exe / sent via "Send to"
        app.add_files(sys.argv[1:])
    root.mainloop()


if __name__ == "__main__":
    main()
