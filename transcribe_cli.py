"""
transcribe_cli.py - headless front-end for Whisper Transcriber (no window, no clicks).

Reuses WhisperTranscriber.pyw's own helpers (stereo split, whisper-cli arguments, speaker labels) and the
settings saved by the GUI (model, VAD, Names hint, threads...), so results match what the app produces.

Usage:
    python transcribe_cli.py --file call.wav --left "Pat Lee" --right "Ryan" [--hint "Example Law"]
                             [--out transcript.txt] [--timestamps none|start] [--model ggml-large-v3-turbo.bin]

Left = first channel (speaker 0), right = second channel (speaker 1). On 3CX recordings of inbound calls the
caller is on the left; check outbound calls once and swap if needed.

Prints the transcript path as the last line of stdout. Progress goes to stderr. Exit code 0 = success.
"""
import argparse
import importlib.machinery
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
APP_FILE = os.path.join(HERE, "WhisperTranscriber.pyw")

DEFAULTS = dict(model="ggml-large-v3-turbo.bin", lang="en", translate=False, prompt="", mc0=True, sns=True,
                vad=True, vad_model="", vad_thold=0.5, gate=False, threads=4, beam=5, best=5, nogpu=False,
                extra="", o_vtt=False, o_csv=False, o_json=False)


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def load_app():
    """Import WhisperTranscriber.pyw as a module (its GUI only starts under __main__)."""
    loader = importlib.machinery.SourceFileLoader("whisper_transcriber", APP_FILE)
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


def load_options(wt, args):
    o = dict(DEFAULTS)
    if os.path.exists(wt.SETTINGS_FILE):
        with open(wt.SETTINGS_FILE, "r", encoding="utf-8") as f:
            saved = json.load(f)
        o.update({k: v for k, v in saved.items() if k in DEFAULTS})
    if args.model:
        o["model"] = args.model
    whisper_models, vad_models = wt.list_models()
    if o["model"] not in whisper_models:
        if not whisper_models:
            raise RuntimeError(f"No Whisper model (.bin) found in {wt.MODELS_DIR}")
        log(f"Model {o['model']} not found, using {whisper_models[0]}")
        o["model"] = whisper_models[0]
    if o["vad"] and o["vad_model"] not in vad_models:
        o["vad_model"] = vad_models[0] if vad_models else ""
        o["vad"] = bool(vad_models)
    hint = ", ".join(x.strip() for x in (o["prompt"], args.hint or "") if x and x.strip())
    o["prompt"] = hint[:200]
    return o


def run_whisper(wt, args, label):
    log(f"Transcribing {label}...")
    r = subprocess.run(args, cwd=wt.RELEASE_DIR, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                       creationflags=wt.NO_WINDOW)
    srt = args[args.index("-of") + 1] + ".srt"
    if r.returncode != 0 or not os.path.exists(srt):
        tail = r.stderr.decode("utf-8", "replace")[-800:]
        raise RuntimeError(f"whisper-cli exited with code {r.returncode} on {label}:\n{tail}")
    return wt.parse_srt(srt)


def merge_turns(segs, gap=2.0):
    """Join consecutive segments from the same speaker into one turn: (start, end, text, channel)."""
    turns = []
    for s, e, t, ch in segs:
        if turns and turns[-1][3] == ch and s - turns[-1][1] < gap:
            ps, pe, pt, pch = turns[-1]
            turns[-1] = (ps, max(pe, e), pt + " " + t, pch)
        else:
            turns.append((s, e, t, ch))
    return turns


def transcribe(wt, o, audio, left, right, ts_mode):
    tmp = tempfile.mkdtemp(prefix="whisper_cli_")
    try:
        src = audio
        if os.path.splitext(audio)[1].lower() not in wt.NATIVE_EXTS:
            ff = wt.find_ffmpeg()
            if not ff:
                raise RuntimeError("whisper-cli reads only wav/mp3/flac/ogg and ffmpeg was not found.")
            src = os.path.join(tmp, "input.wav")
            r = subprocess.run([ff, "-y", "-i", audio, "-c:a", "pcm_s16le", src], capture_output=True,
                               creationflags=wt.NO_WINDOW)
            if r.returncode != 0:
                raise RuntimeError("ffmpeg conversion failed:\n" + r.stderr.decode("utf-8", "replace")[-600:])
        names = {"0": left, "1": right}
        d0, d1 = os.path.join(tmp, "ch0.wav"), os.path.join(tmp, "ch1.wav")
        split = src.lower().endswith(".wav") and wt.split_stereo_wav(src, d0, d1, gate=o["gate"], stats={})
        if split:
            segs = []
            for ch, path in enumerate((d0, d1)):
                base = os.path.join(tmp, f"ch{ch}")
                args = wt.App.build_args(None, o, path, base, di=False, outputs=False)
                segs += [(s, e, t, str(ch)) for s, e, t in run_whisper(wt, args, f"channel {ch + 1} of 2 ({names[str(ch)]})")]
            segs.sort(key=lambda x: (x[0], x[1]))
            turns = merge_turns(segs)
            lines = [(s, e, wt.labeled(t, ch, names)) for s, e, t, ch in turns]
        else:
            log("Not a stereo recording - transcribing as one track without speaker labels.")
            base = os.path.join(tmp, "mono")
            args = wt.App.build_args(None, o, src, base, di=False, outputs=False)
            lines = run_whisper(wt, args, "mono track")
        return wt.render_text(lines, ts_mode, ts_mode == "none")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main():
    p = argparse.ArgumentParser(description="Headless Whisper Transcriber")
    p.add_argument("--file", required=True, help="Audio file to transcribe")
    p.add_argument("--left", default="Speaker 0", help="Name for the first (left) channel")
    p.add_argument("--right", default="Speaker 1", help="Name for the second (right) channel")
    p.add_argument("--hint", default="", help="Extra names/jargon added to the saved Names hint")
    p.add_argument("--out", default="", help="Transcript path (default: next to the audio, .txt)")
    p.add_argument("--timestamps", choices=["none", "start"], default="none")
    p.add_argument("--model", default="", help="Override the model saved in the GUI settings")
    args = p.parse_args()

    audio = os.path.abspath(args.file)
    if not os.path.exists(audio):
        log(f"File not found: {audio}")
        return 2
    try:
        wt = load_app()
        if not os.path.exists(wt.CLI):
            raise RuntimeError(f"whisper-cli.exe not found at {wt.CLI}. Install whisper.cpp from the GUI first.")
        o = load_options(wt, args)
        log(f"Model: {o['model']}  VAD: {o['vad']}  Hint: {o['prompt'] or '(none)'}")
        t0 = time.time()
        text = transcribe(wt, o, audio, args.left, args.right, args.timestamps)
        out = args.out or wt.unique_path(os.path.splitext(audio)[0] + ".txt")
        os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
        with open(out, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)
        log(f"Done in {time.time() - t0:.0f}s")
        print(out)
        return 0
    except Exception as e:
        log(f"ERROR: {e}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
