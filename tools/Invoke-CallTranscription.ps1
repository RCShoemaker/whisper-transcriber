function Get-TranscriberPython {
    <#
    .SYNOPSIS
        Returns the command (and any leading arguments) used to run Python for Whisper Transcriber.
    .DESCRIPTION
        Prefers the portable runtime\python.exe next to the app, then the py launcher, then python on PATH.
        Uses console python (not pythonw) so stdout can be captured.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$TranscriberPath)
    $portable = Join-Path $TranscriberPath 'runtime\python.exe'
    if (Test-Path -LiteralPath $portable) {
        Write-Verbose "Using portable runtime: $portable"
        return @($portable)
    }
    if (Get-Command py -ErrorAction SilentlyContinue) {
        Write-Verbose 'Using the py launcher'
        return @('py', '-3')
    }
    if (Get-Command python -ErrorAction SilentlyContinue) {
        Write-Verbose 'Using python on PATH'
        return @('python')
    }
    throw 'No Python found (runtime\python.exe, py or python).'
}

function Save-CallRecording {
    <#
    .SYNOPSIS
        Downloads a 3CX recording link to a .wav file and checks that it really is audio.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RecordingUrl,
        [Parameter(Mandatory)][string]$Destination
    )
    $dir = Split-Path $Destination -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $oldPref = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'
    try {
        Write-Verbose "Downloading recording to $Destination"
        Invoke-WebRequest -Uri $RecordingUrl -OutFile $Destination -UseBasicParsing
    } finally {
        $ProgressPreference = $oldPref
    }
    $fs = [System.IO.File]::OpenRead($Destination)
    try {
        $head = New-Object byte[] 4
        [void]$fs.Read($head, 0, 4)
    } finally {
        $fs.Close()
    }
    if ([System.Text.Encoding]::ASCII.GetString($head) -ne 'RIFF') {
        throw "The recording link did not return a WAV file (got a web page or error). Saved response: $Destination"
    }
    Get-Item -LiteralPath $Destination
}

function Invoke-CallTranscription {
    <#
    .SYNOPSIS
        Downloads a 3CX call recording and transcribes it locally with Whisper Transcriber (headless).
    .DESCRIPTION
        3CX stereo recordings carry one party per channel. The left channel (speaker 0) is always the caller and the right channel (speaker 1)
        the call recipient. Inbound: left = contact, right = tech. Outbound: left = tech, right = contact.
        -SwapChannels is an override for an unusual recording only.
    .EXAMPLE
        . .\tools\Invoke-CallTranscription.ps1
        Invoke-CallTranscription -RecordingUrl $url -ContactName 'Pat Lee' -Direction Inbound -TicketNumber 21924 -Hint 'Example Law'
    .OUTPUTS
        PSCustomObject with AudioPath, TranscriptPath, Seconds and Transcript (the text).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RecordingUrl,
        [Parameter(Mandatory)][string]$ContactName,
        [ValidateSet('Inbound', 'Outbound')][string]$Direction = 'Inbound',
        [string]$TechName = 'Ryan',
        [string]$TicketNumber = '',
        [string]$Hint = '',
        [string]$TranscriberPath = 'C:\Ai\Whisper Transcriber',
        [string]$DownloadFolder = '',
        [switch]$SwapChannels
    )
    if (-not $DownloadFolder) { $DownloadFolder = Join-Path $TranscriberPath 'To Transcribe\3CX Calls' }
    $cli = Join-Path $TranscriberPath 'transcribe_cli.py'
    if (-not (Test-Path -LiteralPath $cli)) { throw "transcribe_cli.py not found in $TranscriberPath" }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $stem = if ($TicketNumber) { "Ticket$($TicketNumber)_$stamp" } else { "Call_$stamp" }
    $wav = Join-Path $DownloadFolder "$stem.wav"
    $txt = Join-Path $DownloadFolder "$stem.txt"
    $errLog = Join-Path $DownloadFolder "$stem.log"

    Save-CallRecording -RecordingUrl $RecordingUrl -Destination $wav | Out-Null

    $callerLeft = ($Direction -eq 'Inbound')
    if ($SwapChannels) { $callerLeft = -not $callerLeft }
    if ($callerLeft) { $left = $ContactName; $right = $TechName } else { $left = $TechName; $right = $ContactName }
    Write-Verbose "Channels: left=$left right=$right"

    $py = @(Get-TranscriberPython -TranscriberPath $TranscriberPath)
    $pyArgs = @()
    if ($py.Count -gt 1) { $pyArgs += $py[1..($py.Count - 1)] }
    $pyArgs += @($cli, '--file', $wav, '--left', $left, '--right', $right, '--out', $txt)
    if ($Hint) { $pyArgs += @('--hint', $Hint) }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'  # Windows PowerShell 5.1 turns redirected native stderr into errors
    try {
        $stdout = & $py[0] @pyArgs 2> $errLog
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $oldEap
    }
    $sw.Stop()
    if (Test-Path -LiteralPath $errLog) { Get-Content -LiteralPath $errLog | ForEach-Object { Write-Verbose $_ } }
    if ($code -ne 0 -or -not (Test-Path -LiteralPath $txt)) {
        $detail = if (Test-Path -LiteralPath $errLog) { (Get-Content -LiteralPath $errLog -Raw) } else { '' }
        throw "Transcription failed (exit $code). $detail"
    }
    Remove-Item -LiteralPath $errLog -ErrorAction SilentlyContinue
    Write-Verbose "Transcriber output: $stdout"

    [pscustomobject]@{
        AudioPath      = $wav
        TranscriptPath = $txt
        Seconds        = [int]$sw.Elapsed.TotalSeconds
        Transcript     = (Get-Content -LiteralPath $txt -Raw -Encoding UTF8)
    }
}
