# Whisper Transcriber

A small drag-and-drop Windows app for transcribing call recordings locally with
[whisper.cpp](https://github.com/ggml-org/whisper.cpp) (OpenAI Whisper). Nothing is uploaded anywhere.

* Drop in one or more recordings, pick a preset, click **Transcribe**.
* Export `.txt` (with or without timestamps), `.srt`, `.vtt`, `.csv`, `.json`, or merge several recordings into one transcript.
* **Stereo calls**: each channel is transcribed separately and merged by time, with named speakers and an
  echo/crosstalk gate - far more accurate speaker attribution than whisper's single-pass diarization.
* Voice-activity detection (VAD), a Names / jargon hint, and every setting has an **(i)** bubble explaining
  what it does, what lower/higher values mean, and the default.
* Built-in installer/updater for whisper.cpp (download, or ingest a zip you supply) and for the models, with
  pros/cons notes for each model.
* Light and dark mode.

Pure Python + Tkinter (standard library only). Windows 10/11, 64-bit.

## Use it

**Portable build (no prerequisites):** download `WhisperTranscriber-v1.0.zip` from the
[Releases](../../releases) page, extract it to a normal folder and run `WhisperTranscriber.exe`. On first run the
app offers to download whisper.cpp (CUDA for NVIDIA GPUs, or CPU-only) and a model. You can also hand it a
whisper.cpp Windows zip with *Install from zip...* (or drop the zip on the window).

**From source:** install Python 3.12+ (with Tcl/Tk), then

```powershell
python WhisperTranscriber.pyw
```

See [How-To.md](How-To.md) for the full guide (options, stereo handling, command line, troubleshooting).

## Repository layout

| Path | What |
|---|---|
| `WhisperTranscriber.pyw` | The whole app. |
| `WhisperTranscriber.ico` | Window / launcher icon. |
| `tools/build_package.ps1` | Builds the portable zip: trimmed Python runtime + compiled launcher + app. |
| `tools/launcher.cs` | Source of `WhisperTranscriber.exe` (compiled with the C# compiler that ships with Windows). |
| `How-To.md`, `README.txt` | User guide; quick-start text that goes inside the zip. |
| `Transcribe.bat` | Alternative launcher. |

Not in the repository (installed or created at run time): `Release\` (whisper.cpp binaries), `models\`,
`runtime\`, your settings file.

## Build the portable zip

```powershell
.\tools\build_package.ps1 -Version 1.0
```

Needs an installed Python to copy the runtime from. Output: `dist\WhisperTranscriber-1.0.zip` + `.sha256`.

## Third-party

whisper.cpp (MIT) and the Whisper models are downloaded by the app, not bundled. The portable zip bundles the
Python runtime (PSF license, `runtime\LICENSE.txt`). The CUDA build of whisper.cpp contains NVIDIA runtime DLLs.
