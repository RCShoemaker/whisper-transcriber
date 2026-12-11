#Requires -Version 7.0
<#
.SYNOPSIS
    One-call entry point for the transcript-video-ticket-notes skill. Prints a JSON summary on stdout.
.DESCRIPTION
    Analyze mode (default):
      1. Transcribes the call with a start time on every line (Invoke-TimedCallTranscription), or uses -TranscriptPath.
      2. Works out the call window from the ticket's created_at (UTC) minus the audio length, or -AnsweredAt.
      3. Finds the overlapping screen recording (Find-CallScreenRecording), or uses -VideoPath.
      4. Runs Invoke-CallScreenAnalysis (local frames, local captions, merged timeline, key frames).
    With no overlapping recording it stops after step 2 and reports status 'no-recording'.

    Screenshots mode (-KeyFramesPath and -FrameId): copies the chosen key frames into <job>\ticket with readable
    names (Copy-TicketScreenshot) and, with -Open, opens that folder in Explorer for drag and drop.

    Runs from Windows PowerShell 5.1 or 7 as: pwsh -NoProfile -File <this script> ...
    Frames never leave the machine: captioning uses the local Ollama server only.
.PARAMETER RecordingUrl
    3CX recording link.
.PARAMETER AudioPath
    An already downloaded call recording instead of -RecordingUrl.
.PARAMETER TranscriptPath
    An existing timed transcript (SRT or '[hh:mm:ss]  Name: text') instead of transcribing.
.PARAMETER ContactName
    Contact's name for their audio channel.
.PARAMETER Direction
    Inbound (contact called) or Outbound.
.PARAMETER TicketNumber
    HappyFox ticket number; names the job folder Ticket<number>.
.PARAMETER TicketCreatedAt
    Ticket created_at in UTC ('yyyy-MM-dd HH:mm:ss'); 3CX creates the ticket when the call ends.
.PARAMETER AnsweredAt
    Exact 3CX answer time, when known; overrides the created_at estimate.
.PARAMETER ComputerName
    The contact's computer name(s), comma or semicolon separated, to pick the right capture.
.PARAMETER VideoPath
    Screen recording to use instead of searching the capture folder.
.PARAMETER CaptureFolder
    Folder to search; default <OneDrive for Business>\Documents\ScreenConnect\Captures.
.PARAMETER OffsetSeconds
    Call seconds minus screen seconds, when known (0 = screen and audio start together).
.PARAMETER Hint
    Names and jargon for the transcriber.
.PARAMETER SwapChannels
    Override for a 3CX recording whose channels are reversed.
.PARAMETER KeyFramesPath
    Screenshots mode: key-frames.json from an earlier analyze run.
.PARAMETER FrameId
    Screenshots mode: frame ids to copy, in order (comma separated is fine).
.PARAMETER IncludeReviewed
    Screenshots mode: allow pixelated copies from reviewBeforeAttach, after a person has checked them.
.PARAMETER Open
    Screenshots mode: open the ticket folder in Explorer.
.PARAMETER TranscriberPath
    Whisper Transcriber folder.
.EXAMPLE
    pwsh -NoProfile -File 'C:\Ai\Whisper Transcriber\tools\Start-CallVideoNotes.ps1' -RecordingUrl $url -ContactName 'Pat Lee' -Direction Inbound -TicketNumber 22117 -TicketCreatedAt '2026-12-11 20:18:38' -ComputerName 'PC-01'
.EXAMPLE
    pwsh -NoProfile -File 'C:\Ai\Whisper Transcriber\tools\Start-CallVideoNotes.ps1' -KeyFramesPath $kf -FrameId 's1_00028,s1_00038' -Open
#>
[CmdletBinding(DefaultParameterSetName = 'Analyze')]
param(
    [Parameter(ParameterSetName = 'Analyze')][string]$RecordingUrl = '',
    [Parameter(ParameterSetName = 'Analyze')][string]$AudioPath = '',
    [Parameter(ParameterSetName = 'Analyze')][string]$TranscriptPath = '',
    [Parameter(ParameterSetName = 'Analyze')][string]$ContactName = 'Contact',
    [Parameter(ParameterSetName = 'Analyze')][ValidateSet('Inbound', 'Outbound')][string]$Direction = 'Inbound',
    [Parameter(ParameterSetName = 'Analyze')][string]$TicketNumber = '',
    [Parameter(ParameterSetName = 'Analyze')][string]$TicketCreatedAt = '',
    [Parameter(ParameterSetName = 'Analyze')][string]$AnsweredAt = '',
    [Parameter(ParameterSetName = 'Analyze')][string[]]$ComputerName = @(),
    [Parameter(ParameterSetName = 'Analyze')][string]$VideoPath = '',
    [Parameter(ParameterSetName = 'Analyze')][string]$CaptureFolder = '',
    [Parameter(ParameterSetName = 'Analyze')][string]$OffsetSeconds = '',
    [Parameter(ParameterSetName = 'Analyze')][string]$Hint = '',
    [Parameter(ParameterSetName = 'Analyze')][switch]$SwapChannels,
    [Parameter(Mandatory, ParameterSetName = 'Screenshots')][string]$KeyFramesPath,
    [Parameter(Mandatory, ParameterSetName = 'Screenshots')][string[]]$FrameId,
    [Parameter(ParameterSetName = 'Screenshots')][switch]$IncludeReviewed,
    [Parameter(ParameterSetName = 'Screenshots')][switch]$Open,
    [string]$TranscriberPath = 'C:\Ai\Whisper Transcriber'
)
$ErrorActionPreference = 'Stop'
. (Join-Path $TranscriberPath 'tools\Invoke-CallScreenAnalysis.ps1')
$split = { param($v) @($v | ForEach-Object { $_ -split '[,;]' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }

if ($PSCmdlet.ParameterSetName -eq 'Screenshots') {
    $files = @(Copy-TicketScreenshot -KeyFramesPath $KeyFramesPath -Id (& $split $FrameId) -IncludeReviewed:$IncludeReviewed)
    $folder = if ($files.Count) { Split-Path $files[0].Path -Parent } else { '' }
    if ($Open -and $folder) { Start-Process explorer.exe -ArgumentList "`"$folder`"" }
    [ordered]@{ status = 'ok'; folder = $folder; files = $files } | ConvertTo-Json -Depth 4
    return
}

$out = [ordered]@{ status = 'ok' }
$sw = [System.Diagnostics.Stopwatch]::StartNew()

# 1. Timed transcript
$audioSeconds = 0
if (-not $TranscriptPath -and ($RecordingUrl -or $AudioPath)) {
    $tArgs = @{ ContactName = $ContactName; Direction = $Direction; TicketNumber = $TicketNumber; Hint = $Hint; SwapChannels = $SwapChannels; TranscriberPath = $TranscriberPath }
    if ($RecordingUrl) { $tArgs.RecordingUrl = $RecordingUrl } else { $tArgs.AudioPath = $AudioPath }
    $t = Invoke-TimedCallTranscription @tArgs
    $TranscriptPath = $t.TranscriptPath
    $AudioPath = $t.AudioPath
    $audioSeconds = $t.AudioSeconds
    $out.transcribeSeconds = $t.Seconds
}
$out.transcriptPath = $TranscriptPath
$out.audioPath = $AudioPath

# 2. Call window
$call = $null
$callArgs = @{}
if ($TicketCreatedAt) { $callArgs.TicketCreatedAt = $TicketCreatedAt }
if ($AnsweredAt) { $callArgs.AnsweredAt = $AnsweredAt }
if ($callArgs.Count -and $AudioPath) {
    $callArgs.AudioPath = $AudioPath
    $call = Get-RecordingTimeWindow @callArgs
    $out.call = [ordered]@{ start = $call.Start.ToString('o'); end = $call.End.ToString('o'); seconds = [math]::Round($call.Duration, 1); method = $call.Method }
}

# 3. Screen recording
$others = @()
if (-not $VideoPath) {
    if (-not $call) { throw 'Give -VideoPath, or the call details (-TicketCreatedAt or -AnsweredAt plus a recording) so the screen recording can be found.' }
    $hits = @(Find-CallScreenRecording -CallWindow $call -Folder $CaptureFolder -ComputerName (& $split $ComputerName))
    if (-not $hits.Count) {
        $out.status = 'no-recording'
        $out.message = 'No screen recording overlaps the call. Write the notes from the transcript alone.'
        $out.runSeconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        $out | ConvertTo-Json -Depth 5
        return
    }
    $VideoPath = $hits[0].Path
    $out.screenRecording = $hits[0] | Select-Object Path, @{ n = 'Start'; e = { $_.Start.ToString('o') } }, @{ n = 'End'; e = { $_.End.ToString('o') } }, OverlapSeconds, OffsetSeconds, NameMatch
    $others = @($hits | Select-Object -Skip 1 | ForEach-Object Path)
}
$out.otherRecordings = $others

# 4. Screen analysis and merged timeline
$aArgs = @{ VideoPath = $VideoPath; TranscriberPath = $TranscriberPath }
if ($TranscriptPath) { $aArgs.TranscriptPath = $TranscriptPath }
if ($TicketNumber) { $aArgs.JobName = "Ticket$TicketNumber" }
if ($OffsetSeconds -ne '') {
    $aArgs.OffsetSeconds = [double]::Parse($OffsetSeconds, [Globalization.CultureInfo]::InvariantCulture)
} elseif ($call) {
    foreach ($k in 'TicketCreatedAt', 'AnsweredAt', 'AudioPath') { if ($callArgs.ContainsKey($k)) { $aArgs[$k] = $callArgs[$k] } }
    if ($audioSeconds -gt 0) { $aArgs.AudioDuration = $audioSeconds }
}
$r = Invoke-CallScreenAnalysis @aArgs
$out.jobFolder = $r.JobFolder
$out.timelinePath = $r.TimelinePath
$out.keyFramesPath = $r.KeyFramesPath
$out.alignment = [ordered]@{ mode = $r.Alignment.Mode; offsetSeconds = $r.Alignment.OffsetSeconds }
$out.keyFrames = @($r.KeyFrames | Select-Object id, priority, callTime, phase, screen, app, window_title, what_changed, file)
$out.reviewFrames = @($r.ReviewFrames | Select-Object id, callTime, screen, file)  # no titles or reasons: they can carry the sensitive data
$out.stats = $r.Stats
$out.runSeconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
$out | ConvertTo-Json -Depth 5
