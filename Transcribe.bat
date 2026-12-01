@echo off
rem Launches the Whisper Transcriber GUI (no console window).
rem Uses the bundled runtime\ folder when present (portable package), otherwise an installed Python.
if exist "%~dp0runtime\pythonw.exe" (
    start "" "%~dp0runtime\pythonw.exe" "%~dp0WhisperTranscriber.pyw" %*
    goto :eof
)
where pythonw >nul 2>nul
if %errorlevel%==0 (
    start "" pythonw "%~dp0WhisperTranscriber.pyw" %*
) else (
    start "" pyw "%~dp0WhisperTranscriber.pyw" %*
)
