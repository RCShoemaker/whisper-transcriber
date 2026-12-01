WHISPER TRANSCRIBER
===================

A drag-and-drop transcriber for call recordings. Runs locally on your PC using whisper.cpp
(OpenAI Whisper). Nothing is uploaded.

QUICK START
-----------
1. Extract this whole zip to a normal folder (for example C:\Ai\WhisperTranscriber).
   Do not run it from inside the zip. No Python or other software needs to be installed.
2. Double-click  WhisperTranscriber.exe.
3. First run only: a window opens to install what is not in the zip:
     - whisper.cpp (the engine)  ->  "Download & install latest"
                                     or "Install from zip..." if you already have a
                                     whisper.cpp Windows zip (e.g. whisper-bin-win-cuda-12.4.0-x64.zip)
                                     - you can also just drop that zip onto the main window.
     - a model                    ->  tick ggml-large-v3-turbo.bin (fast) and/or ggml-large-v3.bin
                                     (most accurate) plus ggml-silero-v6.2.0.bin (VAD), then
                                     "Download selected".
   Pick the "CUDA" build if you have an NVIDIA graphics card, otherwise "CPU only".
4. Drop a recording onto the window, choose your export options, click Transcribe.

WHAT IS IN THE ZIP
------------------
  WhisperTranscriber.exe   launcher (starts the bundled runtime)
  WhisperTranscriber.pyw   the program source code
  runtime\                 bundled Python + Tcl/Tk (Python Software Foundation license: runtime\LICENSE.txt)
  tools\                   build_package.ps1 and launcher.cs - rebuild this zip
  How-To.md                full guide (options, stereo speaker handling, command line, troubleshooting)
  Transcribe.bat           alternative launcher

NOT INCLUDED (installed by the app on first run)
------------------------------------------------
  Release\   whisper.cpp program files (MIT license; the CUDA build also contains NVIDIA runtime DLLs)
  models\    speech models

Windows 10/11, 64-bit. See How-To.md for details.
