<#
.SYNOPSIS
  Builds the portable Whisper Transcriber zip (no prerequisites on the target PC).

.DESCRIPTION
  1. Copies a trimmed Python runtime (python.exe, pythonw.exe, DLLs, Lib, Tcl/Tk) from an installed Python
     into  runtime\  and byte-compiles it.
  2. Compiles WhisperTranscriber.exe (a small launcher) from tools\launcher.cs with the C# compiler that ships
     with Windows (csc.exe, .NET Framework 4), with a generated icon.
  3. Copies the program (WhisperTranscriber.pyw), docs and tools.
  4. Zips it to dist\WhisperTranscriber-<version>.zip (+ .sha256).

  Left out on purpose: models\ (the app downloads them), Release\ (the app installs whisper.cpp from the
  internet or from a zip you supply), and personal settings.

.PARAMETER PythonHome
  Folder of the Python installation to copy the runtime from. Default: the python on PATH.
.PARAMETER Version
  Used in the zip name. Default: today's date (yyyy.MM.dd).
#>
param(
    [string]$PythonHome = "",
    [string]$Version = (Get-Date -Format "yyyy.MM.dd")
)
$ErrorActionPreference = "Stop"
$root  = Split-Path $PSScriptRoot -Parent
$dist  = Join-Path $root "dist"
$stage = Join-Path $dist "WhisperTranscriber"
$zip   = Join-Path $dist "WhisperTranscriber-$Version.zip"

if (-not $PythonHome) { $PythonHome = (& python -c "import sys; print(sys.base_prefix)").Trim() }
foreach ($need in "python.exe", "pythonw.exe", "DLLs\_tkinter.pyd", "tcl\tcl8.6", "Lib\os.py") {
    if (-not (Test-Path (Join-Path $PythonHome $need))) { throw "Not a usable Python install (missing $need): $PythonHome" }
}
$csc = Join-Path $env:WINDIR "Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if (-not (Test-Path $csc)) { throw "csc.exe not found at $csc (needs .NET Framework 4, part of Windows 10/11)." }

Write-Host "Staging in $stage"
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory -Force $stage | Out-Null

# ---- 1. runtime -------------------------------------------------------------------------------------------
$rt = Join-Path $stage "runtime"
New-Item -ItemType Directory -Force $rt | Out-Null
foreach ($f in "python.exe", "pythonw.exe", "LICENSE.txt") { Copy-Item (Join-Path $PythonHome $f) $rt }
Get-ChildItem $PythonHome -File | Where-Object { $_.Name -like "python*.dll" -or $_.Name -like "vcruntime*.dll" -or $_.Name -like "msvcp*.dll" -or $_.Name -like "concrt*.dll" -or $_.Name -like "vccorlib*.dll" } |
    Copy-Item -Destination $rt
function Copy-Tree($from, $to, [string[]]$skipDirs = @(), [string[]]$skipFiles = @()) {
    $a = @($from, $to, "/E", "/NFL", "/NDL", "/NJH", "/NJS", "/NP")
    if ($skipDirs)  { $a += "/XD"; $a += $skipDirs }
    if ($skipFiles) { $a += "/XF"; $a += $skipFiles }
    & robocopy @a | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy failed ($LASTEXITCODE) copying $from" }
    $global:LASTEXITCODE = 0
}
Copy-Tree (Join-Path $PythonHome "DLLs") (Join-Path $rt "DLLs") -skipFiles "*.lib", "*.pdb"
Copy-Tree (Join-Path $PythonHome "Lib")  (Join-Path $rt "Lib") `
    -skipDirs "site-packages", "test", "tests", "idlelib", "turtledemo", "ensurepip", "pydoc_data", "lib2to3", "__pycache__"
Copy-Tree (Join-Path $PythonHome "tcl")  (Join-Path $rt "tcl") -skipDirs "nmake", "dde1.4", "reg1.3" -skipFiles "*.lib", "*.sh"
New-Item -ItemType Directory -Force (Join-Path $rt "Lib\site-packages") | Out-Null   # keeps site.py quiet
Write-Host "Byte-compiling the runtime..."
& (Join-Path $rt "python.exe") -I -m compileall -q -j 0 (Join-Path $rt "Lib") | Out-Null

# ---- 2. icon + launcher -----------------------------------------------------------------------------------
Add-Type -AssemblyName System.Drawing
$icoPath = Join-Path $stage "WhisperTranscriber.ico"
$size = 256
$bmp = New-Object System.Drawing.Bitmap $size, $size
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.SmoothingMode = "AntiAlias"
$g.Clear([System.Drawing.Color]::Transparent)
$path = New-Object System.Drawing.Drawing2D.GraphicsPath
$r = 52; $d = $r * 2
$path.AddArc(0, 0, $d, $d, 180, 90); $path.AddArc($size - $d, 0, $d, $d, 270, 90)
$path.AddArc($size - $d, $size - $d, $d, $d, 0, 90); $path.AddArc(0, $size - $d, $d, $d, 90, 90); $path.CloseFigure()
$g.FillPath((New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 43, 95, 184))), $path)
$white = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::White)
$heights = 60, 120, 170, 110, 70, 130, 50     # a little waveform
for ($i = 0; $i -lt $heights.Count; $i++) {
    $h = $heights[$i]; $x = 30 + $i * 29
    $bar = New-Object System.Drawing.Drawing2D.GraphicsPath
    $bar.AddArc($x, 128 - $h / 2, 18, 18, 180, 180); $bar.AddArc($x, 128 + $h / 2 - 18, 18, 18, 0, 180); $bar.CloseFigure()
    $g.FillPath($white, $bar)
}
$g.Dispose()
$ms = New-Object System.IO.MemoryStream
$bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
$png = $ms.ToArray()
$fs = [System.IO.File]::Create($icoPath); $bw = New-Object System.IO.BinaryWriter $fs
$bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]1)                       # ICONDIR: 1 image
$bw.Write([byte]0); $bw.Write([byte]0); $bw.Write([byte]0); $bw.Write([byte]0)         # 256x256, no palette
$bw.Write([uint16]1); $bw.Write([uint16]32); $bw.Write([uint32]$png.Length); $bw.Write([uint32]22)
$bw.Write($png); $bw.Close(); $fs.Close()

Write-Host "Compiling WhisperTranscriber.exe..."
& $csc /nologo /target:winexe "/out:$stage\WhisperTranscriber.exe" "/win32icon:$icoPath" /reference:System.Windows.Forms.dll `
    (Join-Path $PSScriptRoot "launcher.cs")
if ($LASTEXITCODE -ne 0) { throw "csc failed" }

# ---- 3. program, docs, tools ------------------------------------------------------------------------------
foreach ($f in "WhisperTranscriber.pyw", "How-To.md", "README.txt", "Transcribe.bat") { Copy-Item (Join-Path $root $f) $stage }
New-Item -ItemType Directory -Force (Join-Path $stage "tools") | Out-Null
foreach ($f in "build_package.ps1", "launcher.cs") { Copy-Item (Join-Path $PSScriptRoot $f) (Join-Path $stage "tools") }

# ---- 4. zip (forward-slash entry names so every unzip tool is happy) ------------------------------------------
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
if (Test-Path $zip) { Remove-Item $zip -Force }
$za = [System.IO.Compression.ZipFile]::Open($zip, "Create")
try {
    $base = (Split-Path $stage -Parent) + "\"
    Get-ChildItem $stage -Recurse -File | ForEach-Object {
        $entry = $_.FullName.Substring($base.Length).Replace("\", "/")
        [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($za, $_.FullName, $entry, [System.IO.Compression.CompressionLevel]::Optimal)
    }
} finally { $za.Dispose() }
$hash = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLower()
"$hash  $(Split-Path $zip -Leaf)" | Set-Content "$zip.sha256" -Encoding ascii
"{0:N1} MB  {1}" -f ((Get-Item $zip).Length / 1MB), $zip
"sha256 $hash"
