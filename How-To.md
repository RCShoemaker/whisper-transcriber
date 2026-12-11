# Whisper Transcriber - How-To Guide

Whisper Transcriber is a small drag-and-drop Windows app around **whisper.cpp** (OpenAI's Whisper speech
recognition, running locally - nothing is uploaded anywhere). It is built for call recordings: drop in a
recording, check the options, click **Transcribe**.

Folder layout:

| Item | What it is |
|---|---|
| `WhisperTranscriber.exe` | Launcher. Double-click to start the app (it runs the bundled `runtime\` Python). |
| `WhisperTranscriber.pyw` | The program (source code). Plain Python + Tkinter, no extra packages. |
| `Release\` | whisper.cpp program files (`whisper-cli.exe` + DLLs). Installed by the app - see below. |
| `models\` | Speech models (`ggml-*.bin`). Downloaded by the app. |
| `runtime\` | Bundled Python, so no Python install is needed. (Only in the portable zip.) |
| `tools\` | `build_package.ps1` + `launcher.cs`: rebuild the portable zip. |
| `WhisperTranscriber.settings.json` | Your remembered settings (created on first close). Delete it to reset. |
| `Transcribe.bat` | Alternative launcher (uses `runtime\` if present, else an installed Python). |

---

## 1. Quick start

1. Start **WhisperTranscriber.exe** (or `Transcribe.bat`).
2. Drop one or more recordings onto the window (or **Add files...**). If your 3CX folder is found, the most
   recent recording is already in the list.
3. Pick a **Preset** (the default, *Call recording - accurate*, is right for phone calls).
4. Choose what to export (`.txt`, `.srt`, ...) and where.
5. Click **Transcribe**. Results appear next to the recording unless you chose a folder.

---

## 2. Setting up on a new computer

You need no prerequisites except Windows 10/11 (64-bit). Everything else is inside the zip or is downloaded by
the app on first run.

1. **Extract the whole zip** to a folder you can write to (for example `C:\Ai\WhisperTranscriber` or your
   Documents). Do not run it from inside the zip, and avoid `C:\Program Files`.
2. Start **WhisperTranscriber.exe**. On a fresh copy a window opens automatically: *Models and whisper.cpp -
   install / update*. (It opens whenever whisper.cpp or all models are missing; reopen it any time with
   **Check for model updates...**.)
3. **Install whisper.cpp** (the engine) - either way:
   * **Download & install latest** - pick the build and click. *CUDA 12.4 - NVIDIA GPU* is the fast one
     (needs an NVIDIA graphics card and a reasonably current driver); *CPU only* works on any PC but is much
     slower. The app finds the newest build on GitHub, shows its size (CUDA is about 735 MB), asks, downloads,
     checks the SHA-256, and installs it.
   * **Install from zip...** - if you already have a whisper.cpp Windows zip (for example
     `whisper-bin-win-cuda-12.4.0-x64.zip` copied from another PC or downloaded from the
     [whisper.cpp releases](https://github.com/ggml-org/whisper.cpp/releases) page), choose it. You can also
     simply **drop the zip onto the main window**. The app extracts only `whisper-cli.exe` and its DLLs into
     `Release\`, test-runs it, and only then swaps it in (the old one is kept as `Release.bak-<version>`).
4. **Download a model** in the same window: tick `ggml-large-v3-turbo.bin` (1.5 GB - fast, very good) and/or
   `ggml-large-v3.bin` (2.9 GB - most accurate), plus a VAD model (`ggml-silero-v6.2.0.bin`, under 1 MB,
   strongly recommended for call recordings), then **Download selected**. Files are verified (SHA-256) before
   they are installed.
5. Close the window and transcribe.

Notes:
* On a PC without an NVIDIA GPU use the **CPU only** build. If a CUDA build cannot start, the install is
  refused and nothing is changed.
* The GitHub Windows builds are attached to the nightly release (`bNNNN`) that matches each version, not to
  the `vX.Y.Z` release page - that is why the releases page for a version can look like it has "only source
  code". The app knows this.
* SmartScreen / antivirus: the launcher `.exe` is small, unsigned and built locally, so Windows may warn the
  first time. It only starts `runtime\pythonw.exe` on `WhisperTranscriber.pyw` - the source is in
  `tools\launcher.cs`.
* ffmpeg is optional. Without it only wav / mp3 / flac / ogg files are supported; with ffmpeg on the PATH other
  formats (m4a, mp4, ...) are converted automatically.

---

## 3. The window, section by section

**Dark mode:** tick **Dark mode** at the top right to switch the whole app (and any open window, including the
title bar) between the light and dark look. The first time the app runs it follows your Windows light/dark
setting; after that it remembers your choice.

**Every setting has a small blue (i) beside it.** Click it for a short bubble: what the setting does, what a
lower or higher value (or on / off) means, the default, and a tip. Click anywhere else (or press Esc) to
close it.

### Recording list (top)
* **Drag & drop** files or folders onto the window. **Add files...**, **Remove selected**, **Clear list**.
* **Up / Down** reorder the list; **Sort list** sorts by file name (natural: 2 before 10), date created or date
  modified, ascending or descending. Order matters when merging.
* **Recordings folder + Populate most recent file**: points at a folder (default: your 3CX Softphone
  `Recordings` folder) and adds the newest audio file in it. **Do this on startup** does it every time the app
  opens. Transcript files in that folder are ignored.
* Dropping a whisper.cpp `.zip` offers to install it instead (see section 2).

### Quality
* **Preset** fills in sensible settings:
  * *Call recording - accurate*: `large-v3` + VAD + no context carry-over. Best for phone calls. (default)
  * *Call recording - fast*: `large-v3-turbo` + VAD + no context carry-over.
  * *Clean audio / meeting*: turbo, no VAD.
  * *Fast draft*: turbo with greedy decoding (beam 1) - quickest.
* **Model**, **Language** (`en`, or `auto` to detect), **Translate to English**.
* **Names / jargon hint**: words that should be spelled correctly (company names, people). A short sentence
  works best, e.g. `Alex Morgan from Acme Technologies is calling Sam Rivera.` whisper.cpp throws the hint
  away together with the context when "Don't carry context between segments" (`-mc 0`) is ticked, so when you
  enter a hint the app automatically uses a small context window just big enough to hold it (about 3 characters
  per token, shown under the box as e.g. "context limited to ~27 tokens", i.e. `-mc 27 --carry-initial-prompt`)
  instead of none. A few words of the previous sentence can come along, so loop protection is slightly weaker
  than with an empty hint. In testing on a real call this corrected a mis-heard company name with no repetition loops.

### Noise / hallucination control
* **Skip silence with VAD** (voice activity detection) removes silence before it reaches Whisper - the best
  fix for hallucination loops ("Thank you. Thank you. Thank you...") in recordings with long quiet stretches.
  **VAD threshold** (default 0.5): raise to be stricter about what counts as speech.
* **Don't carry context between segments (-mc 0)**: normally Whisper feeds the text it just wrote back in as
  context for the next ~30-second chunk, which keeps spelling, capitalisation and sentence flow consistent.
  Ticked, each chunk is decoded alone, so a mistake (a repeated phrase, text invented over silence or hold
  music) cannot snowball into a loop - best for long, messy call recordings. Unticked, you get smoother,
  more consistent text, at the risk of loops on recordings with long silences.
  Calls: leave it ticked. Clean meetings/dictation: untick it (keep VAD on).
* **Suppress non-speech tokens (-sns)**: drops `[music]`, `(coughs)` style text.
* **Stereo call options** - see section 4.

### Export
* **Timestamps inside the .txt file**: none (clean text), start time `[00:01:23]`, start and end, or
  milliseconds. Only affects the `.txt`; `.srt/.vtt/.csv/.json` always contain full timestamps. The control is
  greyed out when no `.txt` will be written.
* **Paragraph breaks at pauses** (clean text only): blank line after a 2-second pause.
* **Formats**: `.txt`, `.srt`, `.vtt`, `.csv`, `.json`. **Save to**: a folder, or blank for next to the
  recording. Existing files are never overwritten (a ` (2)` is added).
* **Merge all recordings into one transcript**: puts every recording's text into one file, in list order, with
  an optional `=== name ===` heading before each. With no file chosen it creates `<first recording>.txt`;
  **Append to file...** picks an existing (or new) file to append to instead (and ticks the box). The merge
  settings are not remembered between sessions.
* **Open folder when finished**.

### Advanced options
Threads, beam size, best-of, CPU only (no GPU), and extra raw flags passed straight to `whisper-cli.exe`.

### Bottom bar
**Transcribe** (becomes **Cancel**), progress bar and status, **Copy command** (the exact PowerShell command,
also shown on the *Command* tab), **Check for model updates...**. Tabs show the live *Transcript preview*, the
*Log*, and the *Command*.

---

## 4. Stereo calls: speaker names and accuracy

Most call systems (3CX included) record **two channels**: you on one, the other party on the other. The app
exploits that.

* **Better: transcribe each channel separately** (on by default): each channel is cut out and transcribed on its
  own, then the lines are merged by time. Every line is attributed to the right person, even when you talk
  over each other, and Whisper is not confused by the other voice. Costs roughly 2x the time (an 18-minute
  call took about 77 seconds on an RTX 5090).
* **Mute echo / crosstalk between channels** (on by default): in some recordings one party's voice leaks faintly
  into the other party's channel (speakerphone echo), which makes Whisper transcribe ghost lines such as
  "Good morning, Brian." on the wrong side. The gate silences a channel in the moments when the other channel
  is clearly much louder. The log says how much was muted. Untick it if real overlapping speech is being lost.
* **Caller (speaker 0) / Call recipient (speaker 1)**: shown instead of `(speaker 0)` / `(speaker 1)`.
  In 3CX recordings the first (left) channel is whoever placed the call and the second (right) channel is
  whoever answered, so the defaults are the role labels `Caller` and `Call Recipient`. Those are correct on
  every call, inbound or outbound. You can type real names per call instead; just put the person who dialled
  in the Caller box. If your phone system records the channels the other way round, swap the two. Blank keeps
  the generic label. (Settings from older versions that still had the old fixed default `Ryan (Me)` switch to
  the role labels automatically.)
* **Stereo call: label the two channels (-di)**: the older, quicker single-pass method (whisper's own diarize
  flag, which labels each line by whichever channel is louder). It misattributes lines that span a change of
  speaker, so prefer the per-channel mode. Mono files are transcribed once either way.

---

## 5. Models

| Model | Size | Notes |
|---|---|---|
| `ggml-large-v3-turbo.bin` | 1.5 GB | Best speed/accuracy balance. Start here. |
| `ggml-large-v3.bin` | 2.9 GB | Highest accuracy; better on accents and noisy audio; about 2x slower. |
| `ggml-large-v3-turbo-q8_0.bin` / `-q5_0.bin` | 0.8 GB / 0.5 GB | Smaller, slightly less accurate; handy for CPU or small GPUs. |
| `ggml-large-v3-q5_0.bin` | 1.0 GB | Quantized large-v3. |
| `ggml-silero-v6.2.0.bin` | < 1 MB | VAD model (newest). `ggml-silero-v5.1.2.bin` is the older, stable one. |

The update window lists the large-v3 family and the silero models, compares what you have to what is
published, and downloads on request. **Click any row to read its notes** (what it is, pros, cons, when to
choose it - including what a VAD model is and how the full `large-v3` differs from the `q5_0` and turbo
files); select several rows to see the total download size. The window grows to fit the list and shows a
scrollbar only if the list is taller than your screen. Smaller models (`medium`, `small`, `base`) can be added by hand: put the
`ggml-*.bin` file in `models\` (download from
`https://huggingface.co/ggerganov/whisper.cpp/resolve/main/<filename>`).

---

## 6. Updating

* **Models**: *Check for model updates...* shows each installed model's size against the published one.
* **whisper.cpp**: the same window shows your version against the latest release. **Download & install
  latest** (or **Install from zip...**) replaces `Release\` after a test run and keeps the old one as
  `Release.bak-<version>`. To roll back: delete `Release`, rename the backup to `Release`. Delete old
  backups (about 1.1 GB each) when you are happy.
* A transcription must not be running while whisper.cpp is replaced.

---

## 7. Using whisper-cli directly (PowerShell)

The app builds ordinary `whisper-cli.exe` commands; *Copy command* shows the exact one. Reference for the
current build (whisper.cpp 1.9.x):

```powershell
cd "<app folder>\Release"
.\whisper-cli.exe `
    -m "..\models\ggml-large-v3.bin" `
    -f "C:\path\to\call.wav" `
    -osrt -of "C:\path\to\call" `
    -mc 0 --vad -vm "..\models\ggml-silero-v6.2.0.bin"
```

Output flags: `-otxt`, `-osrt`, `-ovtt`, `-ocsv`, `-oj` (`-ojf` fuller JSON), `-olrc`; `-of` sets the output
path **without** extension. `-nt` removes timestamps from the console output and `.txt`.

| Flag | Meaning |
|---|---|
| `-m` / `-f` / `-l` | model / audio file (wav, mp3, flac, ogg) / language (`en`, `auto`, ...) |
| `-t N` | CPU threads (default 4) |
| `-bs N`, `-bo N` | beam size / best-of (default 5 / 5; `-bs 1 -bo 1` = fast draft) |
| `-mc 0` | do not feed earlier text back in as context (stops hallucination loops) |
| `-nth`, `-et`, `-lpt` | no-speech, entropy and log-prob thresholds for discarding bad segments |
| `-sns` | suppress non-speech tokens |
| `--prompt "text"` | initial prompt: spellings of names and jargon |
| `-tr` | translate to English |
| `-di` | stereo diarization (labels lines `(speaker 0)` / `(speaker 1)`) |
| `-ml N`, `-sow` | maximum segment length in characters / split on word |
| `-ng`, `-dev N` | CPU only / GPU index |
| `--vad -vm <model>` | voice activity detection; also `-vt` threshold, `-vspd`, `-vsd`, `-vmsd`, `-vp`, `-vo` |

Per-channel transcription from the command line: split the stereo wav into two mono files (for example with
ffmpeg: `ffmpeg -i call.wav -filter_complex "channelsplit=channel_layout=stereo[l][r]" -map "[l]" left.wav -map "[r]" right.wav`),
run `whisper-cli` on each with `-osrt`, and merge by time - which is what the app does for you.

---

## 8. Troubleshooting

| Symptom | Fix |
|---|---|
| "whisper.cpp is not installed" | Open *Check for model updates...* and use **Download & install latest** or **Install from zip...**. |
| Looping text ("Thank you. Thank you.") | Turn on **VAD** and **-mc 0**; use the *Call recording* presets. |
| Wrong speaker on a line | Use per-channel mode (section 4). If names are swapped, swap the two name boxes. |
| Lines that belong to the *other* person | Keep **Mute echo / crosstalk** on. |
| Names misspelled | Fill in **Names / jargon hint** (one short sentence using the correct spellings). It works with **Don't carry context** ticked too - the app keeps a small context window for it. |
| First transcription after installing a new whisper.cpp takes ~30 s extra | One-time CUDA kernel compilation for your GPU; later runs are fast. |
| CUDA build refused to install / "will not start" | No NVIDIA GPU or an old driver: install the **CPU only** build instead (slower). |
| Out of memory on the GPU | Use a smaller model (turbo or a q5/q8 file) or tick **CPU only**. |
| Nothing happens when launching | Extract the zip fully (not from inside it), keep all files together, and avoid read-only folders. |

---

## 9. Rebuilding the portable zip

From the app folder, in PowerShell:

```powershell
.\tools\build_package.ps1
```

It needs a Python installation to copy the runtime from (the same 3.14 used for development) and uses the C#
compiler that is part of Windows. It stages `runtime\` (Python + Tcl/Tk, trimmed and byte-compiled), compiles
`WhisperTranscriber.exe` from `tools\launcher.cs`, copies the program and docs, and writes
`dist\WhisperTranscriber-<date>.zip` plus a `.sha256` file. Models, `Release\` and personal settings are
deliberately left out.

---

## 10. Approximate speed (RTX 5090 laptop, 24 GB)

| Setup | Speed |
|---|---|
| `large-v3-turbo`, no VAD | ~18x real time (110 min of audio in ~6 min) |
| `large-v3` + VAD | ~32x real time on calls where VAD removes about half the audio |
| `large-v3` + VAD, per-channel stereo | ~14x real time (18-minute call in ~77 s) |

---

## 11. References

* [whisper.cpp](https://github.com/ggml-org/whisper.cpp) and its [releases](https://github.com/ggml-org/whisper.cpp/releases)
* [Model files (Hugging Face)](https://huggingface.co/ggerganov/whisper.cpp) and [VAD models](https://huggingface.co/ggml-org/whisper-vad)
* [Silero VAD](https://github.com/snakers4/silero-vad), [OpenAI Whisper](https://github.com/openai/whisper)
