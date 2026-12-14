#Requires -Version 7.0
# Screen-recording analysis for call notes. Everything here runs locally: ffmpeg extracts frames and a local
# Ollama vision model describes them. No frame is ever sent to a cloud service by this code.
# Dot-source this file, then call Invoke-CallScreenAnalysis (or the phase functions on their own).

#region Helpers

function Invoke-NativeTool {
    <#
    .SYNOPSIS
        Runs a native tool (ffmpeg, ffprobe) with stderr captured to a log, and throws with the log tail on failure.
    .PARAMETER FilePath
        Executable name or path.
    .PARAMETER ArgumentList
        Arguments passed as an array (no shell parsing).
    .PARAMETER WorkingDirectory
        Folder to run in. ffmpeg filter graphs use relative file names so paths never need filter escaping.
    .EXAMPLE
        Invoke-NativeTool -FilePath ffprobe -ArgumentList @('-v', 'error', '-show_format', $path)
    .OUTPUTS
        The tool's stdout lines.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [string]$WorkingDirectory = ''
    )
    $errLog = [System.IO.Path]::GetTempFileName()
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'  # redirected native stderr must not become terminating errors
    if ($WorkingDirectory) { Push-Location -LiteralPath $WorkingDirectory }
    try {
        Write-Verbose "$FilePath $($ArgumentList -join ' ')"
        $stdout = & $FilePath @ArgumentList 2> $errLog
        $code = $LASTEXITCODE
    } finally {
        if ($WorkingDirectory) { Pop-Location }
        $ErrorActionPreference = $oldEap
    }
    $stderr = Get-Content -LiteralPath $errLog -Raw -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $errLog -ErrorAction SilentlyContinue
    if ($code -ne 0) {
        $tail = if ($stderr) { $stderr.Substring([math]::Max(0, $stderr.Length - 1500)) } else { '' }
        throw "$FilePath exited with code $code. $tail"
    }
    if ($stderr) { Write-Verbose "$FilePath stderr: $($stderr.Substring(0, [math]::Min(400, $stderr.Length)))" }
    $stdout
}

function Confirm-LocalFile {
    <#
    .SYNOPSIS
        Makes sure a OneDrive Files On-Demand file is downloaded before it is read.
    .DESCRIPTION
        A cloud-only file carries the RECALL_ON_DATA_ACCESS (0x400000) or OFFLINE (0x1000) attribute. The file is
        pinned (attrib +P, the same flag Invoke-OneDriveFreeUpSpace -Mode KeepLocal uses in MauleTech/PWSH) and
        then read once end to end, which makes the sync client download it. Reading does not change LastWriteTime.
    .PARAMETER Path
        File to check.
    .EXAMPLE
        Confirm-LocalFile -Path $video
    .OUTPUTS
        The FileInfo, with times read before any download happened.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    $cloudOnly = 0x400000 -bor 0x1000
    if (([int]$item.Attributes -band $cloudOnly) -eq 0) {
        Write-Verbose "Local copy present: $Path"
        return $item
    }
    Write-Verbose "Cloud-only file, downloading: $Path"
    & attrib.exe +P "$Path" | Out-Null
    $buffer = New-Object byte[] (4MB)
    $fs = [System.IO.File]::OpenRead($item.FullName)
    try {
        while ($fs.Read($buffer, 0, $buffer.Length) -gt 0) { }
    } finally {
        $fs.Close()
    }
    $after = Get-Item -LiteralPath $Path
    if (([int]$after.Attributes -band $cloudOnly) -ne 0) {
        Write-Verbose "File read completely but OneDrive still reports it as cloud-only: $Path"
    }
    $item
}

function Get-VideoInfo {
    <#
    .SYNOPSIS
        Returns width, height, frame rate, duration and container creation_time of a video via ffprobe.
    .PARAMETER Path
        Video file.
    .EXAMPLE
        Get-VideoInfo -Path 'C:\Captures\ScreenConnect_PC-01_2026-12-11_1.avi'
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    $json = Invoke-NativeTool -FilePath 'ffprobe' -ArgumentList @('-v', 'error', '-select_streams', 'v:0',
        '-show_entries', 'stream=width,height,avg_frame_rate,r_frame_rate:format=duration:format_tags=creation_time',
        '-of', 'json', $Path)
    $info = ($json -join "`n") | ConvertFrom-Json
    $stream = $info.streams | Select-Object -First 1
    if (-not $stream) { throw "No video stream in $Path" }
    $rate = if ($stream.avg_frame_rate -and $stream.avg_frame_rate -ne '0/0') { $stream.avg_frame_rate } else { $stream.r_frame_rate }
    $num, $den = $rate -split '/'
    $fps = if ([double]$den -gt 0) { [double]$num / [double]$den } else { [double]$num }
    $created = $null
    if ($info.format.tags -and $info.format.tags.creation_time) {
        $created = [DateTimeOffset]::Parse($info.format.tags.creation_time, [Globalization.CultureInfo]::InvariantCulture)
    }
    [pscustomobject]@{
        Width        = [int]$stream.width
        Height       = [int]$stream.height
        Fps          = [math]::Round($fps, 3)
        Duration     = [double]$info.format.duration
        CreationTime = $created
    }
}

function Get-ScreenLayout {
    <#
    .SYNOPSIS
        Splits a capture frame into per-monitor rectangles.
    .DESCRIPTION
        ScreenConnect records all monitors side by side (3840x1080 = two 1920x1080 screens). With no override the
        screen count is inferred from the aspect ratio: round(width / (height * 16/9)), at least 1. A 21:9
        ultrawide (2560x1080) stays one screen. Mixed-size monitors need -ScreenRect.
    .PARAMETER Width
        Frame width.
    .PARAMETER Height
        Frame height.
    .PARAMETER ScreenCount
        Equal side-by-side screens; 0 = infer.
    .PARAMETER ScreenRect
        Explicit rectangles as WxH+X+Y, e.g. '2560x1440+0+0','1920x1080+2560+360'. Wins over ScreenCount.
    .EXAMPLE
        Get-ScreenLayout -Width 3840 -Height 1080
    .OUTPUTS
        One object per screen: Index (1-based), Width, Height, X, Y.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Width,
        [Parameter(Mandatory)][int]$Height,
        [int]$ScreenCount = 0,
        [string[]]$ScreenRect = @()
    )
    if ($ScreenRect.Count -gt 0) {
        $i = 0
        foreach ($r in $ScreenRect) {
            if ($r -notmatch '^(\d+)x(\d+)\+(\d+)\+(\d+)$') { throw "ScreenRect '$r' is not WxH+X+Y" }
            $i++
            $rect = [pscustomobject]@{ Index = $i; Width = [int]$Matches[1]; Height = [int]$Matches[2]; X = [int]$Matches[3]; Y = [int]$Matches[4] }
            if ($rect.X + $rect.Width -gt $Width -or $rect.Y + $rect.Height -gt $Height) { throw "ScreenRect '$r' is outside the ${Width}x$Height frame" }
            $rect
        }
        return
    }
    if ($ScreenCount -le 0) {
        $ScreenCount = [math]::Max(1, [int][math]::Round($Width / ($Height * 16.0 / 9.0)))
        Write-Verbose "Inferred $ScreenCount screen(s) from ${Width}x$Height"
    }
    $w = [int][math]::Floor($Width / $ScreenCount)
    $w -= $w % 2  # even sizes keep encoders and scalers happy
    for ($i = 0; $i -lt $ScreenCount; $i++) {
        [pscustomobject]@{ Index = $i + 1; Width = $w; Height = $Height; X = $i * $w; Y = 0 }
    }
}

function ConvertFrom-FfmpegMetadataLog {
    <#
    .SYNOPSIS
        Parses the file written by ffmpeg's metadata=mode=print filter into frame records.
    .PARAMETER Path
        Log file. Each frame is a 'frame:N pts:P pts_time:T' line followed by key=value lines.
    .EXAMPLE
        ConvertFrom-FfmpegMetadataLog -Path .\screen1.txt
    .OUTPUTS
        Objects with Frame (0-based), Seconds, SceneScore (NaN when not set) and Black (blackframe matched).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $current = $null
    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -match '^frame:(\d+)\s+pts:(-?\d+)\s+pts_time:([-\d.eE+]+)') {
            if ($current) { [pscustomobject]$current }
            $current = [ordered]@{ Frame = [int]$Matches[1]; Seconds = [double]::Parse($Matches[3], [Globalization.CultureInfo]::InvariantCulture); SceneScore = [double]::NaN; Black = $false }
        } elseif ($current -and $line -match '^lavfi\.scene_score=([-\d.eE+]+)') {
            $current.SceneScore = [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture)
        } elseif ($current -and $line -match '^lavfi\.blackframe\.pblack=') {
            $current.Black = $true
        }
    }
    if ($current) { [pscustomobject]$current }
}

function Get-SafeJobName {
    <#
    .SYNOPSIS
        Turns a file or job name into a folder-safe name.
    .PARAMETER Name
        Source name.
    .EXAMPLE
        Get-SafeJobName -Name 'Training Session'
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name)
    $bad = [regex]::Escape(-join [System.IO.Path]::GetInvalidFileNameChars())
    ($Name -replace "[$bad]", '_').Trim().TrimEnd('.')
}

#endregion Helpers

#region Phase 2: time windows and call alignment

function ConvertTo-DateTimeOffsetValue {
    <#
    .SYNOPSIS
        Converts a DateTimeOffset, DateTime or string to a DateTimeOffset.
    .DESCRIPTION
        Strings and DateTimes without a zone are taken as UTC with -AssumeUtc (HappyFox and 3CX store UTC, e.g.
        '2026-12-11 18:18:38'), otherwise as local time. A value that carries its own offset or 'Z' keeps it.
    .PARAMETER Value
        The time to convert.
    .PARAMETER AssumeUtc
        Treat zone-less values as UTC.
    .EXAMPLE
        ConvertTo-DateTimeOffsetValue -Value '2026-12-11 18:18:38' -AssumeUtc
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Value,
        [switch]$AssumeUtc
    )
    if ($Value -is [DateTimeOffset]) { return $Value }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq 'Utc' -or ($Value.Kind -eq 'Unspecified' -and $AssumeUtc)) { return [DateTimeOffset]::new([datetime]::SpecifyKind($Value, 'Utc')) }
        return [DateTimeOffset]::new([datetime]::SpecifyKind($Value, 'Local'))
    }
    $s = ([string]$Value).Trim()
    $inv = [Globalization.CultureInfo]::InvariantCulture
    if ($s -match '(Z|[+-]\d{2}:?\d{2})$') { return [DateTimeOffset]::Parse($s, $inv) }
    $style = if ($AssumeUtc) { [Globalization.DateTimeStyles]::AssumeUniversal } else { [Globalization.DateTimeStyles]::AssumeLocal }
    [DateTimeOffset]::Parse($s, $inv, $style)
}

function Get-MediaDuration {
    <#
    .SYNOPSIS
        Returns the duration in seconds of any audio or video file via ffprobe.
    .PARAMETER Path
        Media file.
    .EXAMPLE
        Get-MediaDuration -Path .\Ticket21924.wav
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    $out = Invoke-NativeTool -FilePath 'ffprobe' -ArgumentList @('-v', 'error', '-show_entries', 'format=duration', '-of', 'csv=p=0', $Path)
    [double]::Parse(($out | Select-Object -First 1).Trim(), [Globalization.CultureInfo]::InvariantCulture)
}

function Get-RecordingTimeWindow {
    <#
    .SYNOPSIS
        Returns the wall-clock start and end of a screen recording or of a call recording.
    .DESCRIPTION
        Screen recording (-Path). Recordings carry no reliable start timestamp. Priority:
          1. -StartTime when given.
          2. A start time in the file name (OBS default 'yyyy-MM-dd HH-mm-ss').
          3. LastWriteTime (= recording end) minus the ffprobe duration. CreationTime is not used: on ScreenConnect
             captures it is about a minute after the end.
        The OBS mp4 creation_time tag is reported with -Verbose for cross-checking but not used.

        Call (-TicketCreatedAt or -AnsweredAt). Audio 0:00 is the 3CX answer time. The exact value comes from the
        3CX database (cdroutput.cdr_answered_at / recordings.start_time) when supplied with -AnsweredAt. Otherwise it
        is the HappyFox ticket created_at (UTC, equal to the call end to the second) minus the audio duration.
    .PARAMETER Path
        Screen recording.
    .PARAMETER StartTime
        Known screen recording start; overrides the file logic.
    .PARAMETER Duration
        Screen recording duration in seconds when already known (skips ffprobe).
    .PARAMETER TicketCreatedAt
        HappyFox ticket created_at. Zone-less values are UTC.
    .PARAMETER AnsweredAt
        3CX answered time. Zone-less values are UTC.
    .PARAMETER AudioDuration
        Call recording length in seconds.
    .PARAMETER AudioPath
        Call recording; its duration is read with ffprobe when -AudioDuration is not given.
    .EXAMPLE
        Get-RecordingTimeWindow -Path 'C:\Captures\ScreenConnect_PC-01_2026-12-11_1.avi'
    .EXAMPLE
        Get-RecordingTimeWindow -TicketCreatedAt '2026-12-11 18:18:38' -AudioDuration 1545.3
    .OUTPUTS
        PSCustomObject with Kind (Screen or Call), Start, End (DateTimeOffset, local offset), Duration, Method, TagStart.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Screen')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Screen')][string]$Path,
        [Parameter(ParameterSetName = 'Screen')][Nullable[DateTimeOffset]]$StartTime = $null,
        [Parameter(ParameterSetName = 'Screen')][double]$Duration = 0,
        [Parameter(ParameterSetName = 'Call')]$TicketCreatedAt = $null,
        [Parameter(ParameterSetName = 'Call')]$AnsweredAt = $null,
        [Parameter(ParameterSetName = 'Call')][double]$AudioDuration = 0,
        [Parameter(ParameterSetName = 'Call')][string]$AudioPath = ''
    )
    $local = [TimeZoneInfo]::Local
    if ($PSCmdlet.ParameterSetName -eq 'Call') {
        if ($AudioDuration -le 0 -and $AudioPath) { $AudioDuration = Get-MediaDuration -Path $AudioPath }
        $created = if ($null -ne $TicketCreatedAt) { ConvertTo-DateTimeOffsetValue -Value $TicketCreatedAt -AssumeUtc } else { $null }
        if ($null -ne $AnsweredAt) {
            $start = ConvertTo-DateTimeOffsetValue -Value $AnsweredAt -AssumeUtc
            $method = '3CX answered_at'
            if ($created -and $AudioDuration -gt 0) {
                Write-Verbose ("answered_at differs from created_at - duration by {0:N1} s" -f ($start - $created.AddTicks(-[long][math]::Round($AudioDuration * 1e7))).TotalSeconds)
            }
        } elseif ($created -and $AudioDuration -gt 0) {
            $start = $created.AddTicks(-[long][math]::Round($AudioDuration * 1e7))
            $method = 'ticket created_at - audio duration'
        } else {
            throw 'A call window needs -AnsweredAt, or -TicketCreatedAt with -AudioDuration or -AudioPath.'
        }
        if ($AudioDuration -le 0) {
            if (-not $created) { throw 'A call window from -AnsweredAt needs its length: -AudioDuration, -AudioPath or -TicketCreatedAt.' }
            $AudioDuration = ($created - $start).TotalSeconds
        }
        $start = [TimeZoneInfo]::ConvertTime($start, $local)
        return [pscustomobject]@{ Kind = 'Call'; Start = $start; End = $start.AddTicks([long][math]::Round($AudioDuration * 1e7)); Duration = $AudioDuration; Method = $method; TagStart = $null }
    }

    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    $tagStart = $null
    if ($Duration -le 0) {
        $info = Get-VideoInfo -Path $item.FullName
        $Duration = $info.Duration
        $tagStart = $info.CreationTime
    }
    if ($null -ne $StartTime) {
        $start = $StartTime.Value
        $method = 'parameter'
    } elseif ($item.BaseName -match '(\d{4}-\d{2}-\d{2})[ _T](\d{2})[-.](\d{2})[-.](\d{2})') {
        $dt = [datetime]::ParseExact("$($Matches[1]) $($Matches[2]):$($Matches[3]):$($Matches[4])", 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
        $start = [DateTimeOffset]::new($dt, $local.GetUtcOffset($dt))
        $method = 'file name'
    } else {
        $start = ([DateTimeOffset]$item.LastWriteTime).AddTicks(-[long][math]::Round($Duration * 1e7))
        $method = 'LastWriteTime - duration'
    }
    if ($tagStart) {
        Write-Verbose ("Container creation_time {0:o} differs from the {1} start by {2:N1} s" -f $tagStart.ToLocalTime(), $method, ($start - $tagStart).TotalSeconds)
    }
    [pscustomobject]@{ Kind = 'Screen'; Start = $start; End = $start.AddTicks([long][math]::Round($Duration * 1e7)); Duration = $Duration; Method = $method; TagStart = $tagStart }
}

function Get-CallScreenOffset {
    <#
    .SYNOPSIS
        Returns the offset that places screen-recording time on the call timeline.
    .DESCRIPTION
        call seconds = screen seconds + OffsetSeconds. A positive offset means the screen recording started after the
        call was answered.
    .PARAMETER ScreenWindow
        Output of Get-RecordingTimeWindow -Path.
    .PARAMETER CallWindow
        Output of Get-RecordingTimeWindow -TicketCreatedAt/-AnsweredAt.
    .EXAMPLE
        Get-CallScreenOffset -ScreenWindow $screen -CallWindow $call
    .OUTPUTS
        PSCustomObject with OffsetSeconds, CallDuration, OverlapSeconds, ScreenStartsAt and ScreenEndsAt (call seconds).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$ScreenWindow,
        [Parameter(Mandatory)]$CallWindow
    )
    $offset = ($ScreenWindow.Start - $CallWindow.Start).TotalSeconds
    $startOnCall = $offset
    $endOnCall = $offset + $ScreenWindow.Duration
    $overlap = [math]::Max(0.0, [math]::Min([double]$endOnCall, [double]$CallWindow.Duration) - [math]::Max([double]$startOnCall, 0.0))
    if ($overlap -le 0) { Write-Verbose 'The screen recording does not overlap the call.' }
    [pscustomobject]@{
        OffsetSeconds  = [math]::Round($offset, 3)
        CallDuration   = $CallWindow.Duration
        OverlapSeconds = [math]::Round($overlap, 3)
        ScreenStartsAt = [math]::Round($startOnCall, 3)
        ScreenEndsAt   = [math]::Round($endOnCall, 3)
    }
}

function Get-CallTimelinePosition {
    <#
    .SYNOPSIS
        Places one screen-recording time on the call timeline and labels it before, during or after the call.
    .PARAMETER Seconds
        Seconds from the start of the screen recording.
    .PARAMETER OffsetSeconds
        From Get-CallScreenOffset.
    .PARAMETER CallDuration
        Call length in seconds; 0 = unknown (everything at or after 0 is 'during').
    .EXAMPLE
        Get-CallTimelinePosition -Seconds 60 -OffsetSeconds 127.3 -CallDuration 1545.3
    .OUTPUTS
        PSCustomObject with CallSeconds and Phase.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][double]$Seconds,
        [Parameter(Mandatory)][double]$OffsetSeconds,
        [double]$CallDuration = 0
    )
    $t = $Seconds + $OffsetSeconds
    $phase = if ($t -lt 0) { 'before' } elseif ($CallDuration -gt 0 -and $t -gt $CallDuration) { 'after' } else { 'during' }
    [pscustomobject]@{ CallSeconds = [math]::Round($t, 2); Phase = $phase }
}

#endregion Phase 2

#region Phase 1: frame extraction

function Get-ScreenFrames {
    <#
    .SYNOPSIS
        Extracts candidate screenshots from a screen recording, one image per changed monitor, and writes manifest.json.
    .DESCRIPTION
        One ffmpeg pass: the video is sampled at -SampleFps, split into per-monitor crops, and for each monitor a
        frame is kept when the scene score passes -SceneThreshold (no closer than -MinGapSeconds to the last kept
        frame of that monitor) or when -FallbackSeconds passed without one. mpdecimate then drops frames that are
        near-duplicates of the last kept frame, so a monitor that did not change contributes nothing new.
        Full-resolution PNGs go to frames\; when a screen is wider than -CaptionMaxWidth a downscaled copy for the
        vision model goes to caption\. If more than -MaxFrames survive, only the best-ranked ones are marked selected for
        captioning (scene score, demoted when the frame was replaced within -TransitionSeconds; each monitor keeps its
        first frame). Unselected frames are kept so they can still be opened by time. Frames that are almost entirely black (screen blanked, session switching) are
        dropped.
    .PARAMETER Path
        Video file (ScreenConnect .avi or OBS .mp4).
    .PARAMETER OutputFolder
        Job folder. Default: <TranscriberPath>\To Transcribe\Screen\<video name>.
    .PARAMETER SceneThreshold
        ffmpeg scene score (0-1) that counts as a change. Screen content scores low; 0.03 catches windows and dialogs.
    .PARAMETER FallbackSeconds
        Take a frame at least this often per monitor (dropped again if nothing changed).
    .PARAMETER MinGapSeconds
        Minimum time between two scene-change frames of one monitor (stops scrolling from flooding the set).
    .PARAMETER MaxFrames
        Caption budget: how many frames are marked selected for captioning (each monitor's first frame always is).
        0 = scale with the recording: 2.5 per minute, at least 50 and at most 150. A negative value captions every
        candidate. Half the budget is spread evenly over the recording (the best-ranked frame of each time slice),
        so a long run of small changes such as dialogs still gets captions; the rest goes by rank. The other
        candidates stay on disk and in the manifest with selected = false.
    .PARAMETER TransitionSeconds
        A frame replaced by a newer one within this many seconds counts as mid-transition and ranks lower.
    .PARAMETER SampleFps
        Frames per second examined (capped at the video's own rate).
    .PARAMETER DuplicateHi
        mpdecimate 'hi' (8x8 block SAD). Higher ignores small changes such as a blinking caret.
    .PARAMETER BlackPercent
        Drop frames with at least this percentage of near-black pixels; 0 keeps them.
    .PARAMETER CaptionMaxWidth
        Width of the downscaled caption copy; 0 = caption from the full-resolution file.
    .PARAMETER ScreenCount
        Number of side-by-side monitors; 0 = infer from the aspect ratio.
    .PARAMETER ScreenRect
        Explicit monitor rectangles (WxH+X+Y); see Get-ScreenLayout.
    .PARAMETER StartTime
        Recording start when known; see Get-RecordingTimeWindow.
    .PARAMETER TranscriberPath
        Whisper Transcriber folder (for the default output location).
    .EXAMPLE
        . .\tools\Invoke-CallScreenAnalysis.ps1
        Get-ScreenFrames -Path 'C:\...\Captures\ScreenConnect_PC-01_2026-12-11_1.avi' -Verbose
    .OUTPUTS
        PSCustomObject with ManifestPath, OutputFolder, Frames (every candidate), Selected (the caption set), Screens,
        Candidates and Seconds.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$OutputFolder = '',
        [double]$SceneThreshold = 0.03,
        [double]$FallbackSeconds = 15,
        [double]$MinGapSeconds = 1,
        [int]$MaxFrames = 0,
        [double]$TransitionSeconds = 1.5,
        [double]$SampleFps = 2,
        [int]$DuplicateHi = 768,
        [int]$DuplicateLo = 320,
        [double]$DuplicateFrac = 0.33,
        [int]$BlackPercent = 94,
        [int]$CaptionMaxWidth = 0,
        [int]$ScreenCount = 0,
        [string[]]$ScreenRect = @(),
        [Nullable[DateTimeOffset]]$StartTime = $null,
        [string]$TranscriberPath = 'C:\Ai\Whisper Transcriber'
    )
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $item = Confirm-LocalFile -Path $Path
    if (-not $OutputFolder) { $OutputFolder = Join-Path $TranscriberPath ('To Transcribe\Screen\' + (Get-SafeJobName -Name $item.BaseName)) }
    $framesDir = Join-Path $OutputFolder 'frames'
    $captionDir = Join-Path $OutputFolder 'caption'
    foreach ($d in $framesDir, $captionDir) {
        if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force }  # a re-run replaces the frame set
        New-Item -ItemType Directory -Path $d -Force | Out-Null
    }
    $oldRedacted = Join-Path $OutputFolder 'redacted'
    if (Test-Path -LiteralPath $oldRedacted) { Remove-Item -LiteralPath $oldRedacted -Recurse -Force }  # pixelated copies of the previous frame set

    $info = Get-VideoInfo -Path $item.FullName
    $window = Get-RecordingTimeWindow -Path $item.FullName -StartTime $StartTime -Duration $info.Duration
    $screens = @(Get-ScreenLayout -Width $info.Width -Height $info.Height -ScreenCount $ScreenCount -ScreenRect $ScreenRect)
    $fps = [math]::Min($SampleFps, $info.Fps)
    Write-Verbose ("{0}x{1} @ {2} fps, {3:N1} s, {4} screen(s), sampling {5} fps; start {6:o} ({7})" -f $info.Width, $info.Height, $info.Fps, $info.Duration, $screens.Count, $fps, $window.Start, $window.Method)

    $inv = [Globalization.CultureInfo]::InvariantCulture
    $sel = [string]::Format($inv, "select='isnan(prev_selected_t)+gte(t-prev_selected_t,{0})+gt(scene,{1})*gte(t-prev_selected_t,{2})'", $FallbackSeconds, $SceneThreshold, $MinGapSeconds)
    $parts = @([string]::Format($inv, '[0:v]fps={0},split={1}{2}', $fps, $screens.Count, (-join ($screens | ForEach-Object { "[in$($_.Index)]" }))))
    $dec = [string]::Format($inv, 'mpdecimate=hi={0}:lo={1}:frac={2}', $DuplicateHi, $DuplicateLo, $DuplicateFrac)
    $black = if ($BlackPercent -gt 0) { ",blackframe=amount=$($BlackPercent):threshold=24" } else { '' }
    $outArgs = @()
    foreach ($s in $screens) {
        $n = $s.Index
        $chain = "[in$n]crop=$($s.Width):$($s.Height):$($s.X):$($s.Y),$sel,$dec$black,metadata=mode=print:file=screen$n.txt"
        $scaled = ($CaptionMaxWidth -gt 0 -and $s.Width -gt $CaptionMaxWidth)
        if ($scaled) {
            $parts += "$chain,split=2[full$n][cap$n]"
            $parts += "[cap$n]scale=$($CaptionMaxWidth):-2:flags=area[small$n]"
            $outArgs += @('-map', "[full$n]", '-fps_mode', 'passthrough', "frames/s$($n)_%05d.png")
            $outArgs += @('-map', "[small$n]", '-fps_mode', 'passthrough', "caption/s$($n)_%05d.png")
        } else {
            $parts += "$chain[full$n]"
            $outArgs += @('-map', "[full$n]", '-fps_mode', 'passthrough', "frames/s$($n)_%05d.png")
        }
    }
    $ffArgs = @('-hide_banner', '-nostats', '-loglevel', 'error', '-y', '-an', '-i', $item.FullName, '-filter_complex', ($parts -join ';')) + $outArgs
    Invoke-NativeTool -FilePath 'ffmpeg' -ArgumentList $ffArgs -WorkingDirectory $OutputFolder | Out-Null

    $frames = New-Object System.Collections.Generic.List[object]
    $blackCount = 0
    foreach ($s in $screens) {
        $n = $s.Index
        $log = Join-Path $OutputFolder "screen$n.txt"
        foreach ($m in @(ConvertFrom-FfmpegMetadataLog -Path $log)) {
            $num = '{0:D5}' -f ($m.Frame + 1)
            $file = "frames\s$($n)_$num.png"
            if (-not (Test-Path -LiteralPath (Join-Path $OutputFolder $file))) { Write-Verbose "Missing $file"; continue }
            if ($m.Black) {
                $blackCount++
                Remove-Item -LiteralPath (Join-Path $OutputFolder $file), (Join-Path $OutputFolder "caption\s$($n)_$num.png") -ErrorAction SilentlyContinue
                continue
            }
            $cap = if (Test-Path -LiteralPath (Join-Path $OutputFolder "caption\s$($n)_$num.png")) { "caption\s$($n)_$num.png" } else { $file }
            $score = if ([double]::IsNaN($m.SceneScore)) { 0 } else { [math]::Round($m.SceneScore, 4) }
            $reason = if ($m.Frame -eq 0) { 'first' } elseif ($score -gt $SceneThreshold) { 'scene' } else { 'interval' }
            $frames.Add([pscustomobject]@{
                    id          = "s$($n)_$num"
                    file        = $file
                    captionFile = $cap
                    screen      = $n
                    seconds     = [math]::Round($m.Seconds, 2)
                    time        = $window.Start.AddSeconds($m.Seconds).ToString('o')
                    sceneScore  = $score
                    reason      = $reason
                })
        }
        Remove-Item -LiteralPath $log -ErrorAction SilentlyContinue
    }
    $extracted = $frames.Count

    # Dwell = time until the same screen changed again. Frames replaced within -TransitionSeconds are usually
    # mid-transition (loading, animations) and rank lower when the caption budget is short.
    foreach ($grp in @($frames | Group-Object screen)) {
        $list = @($grp.Group | Sort-Object seconds)
        for ($i = 0; $i -lt $list.Count; $i++) {
            $next = if ($i + 1 -lt $list.Count) { $list[$i + 1].seconds } else { $info.Duration }
            $list[$i] | Add-Member -NotePropertyName dwell -NotePropertyValue ([math]::Round($next - $list[$i].seconds, 2))
            $list[$i] | Add-Member -NotePropertyName selected -NotePropertyValue $true
        }
    }
    if ($MaxFrames -eq 0) {
        $MaxFrames = [int][math]::Min(150, [math]::Max(50, [math]::Ceiling($info.Duration / 60 * 2.5)))
        Write-Verbose "Caption budget $MaxFrames for $([math]::Round($info.Duration / 60, 1)) min"
    }
    if ($MaxFrames -gt 0 -and $frames.Count -gt $MaxFrames) {
        $keep = @($frames | Where-Object reason -eq 'first')
        $rank = { if ($_.dwell -lt $TransitionSeconds) { $_.sceneScore * 0.3 } else { $_.sceneScore } }
        $keepIds = @{}
        foreach ($k in $keep) { $keepIds[$k.id] = $true }
        $rest = @($frames | Where-Object reason -ne 'first' | Sort-Object -Property @{ Expression = $rank; Descending = $true }, seconds)
        $slices = [int][math]::Floor([math]::Max(0, $MaxFrames - $keep.Count) / 2)
        if ($slices -gt 0 -and $info.Duration -gt 0) {
            $len = $info.Duration / $slices
            foreach ($best in @($rest | Group-Object { [math]::Min($slices - 1, [math]::Floor($_.seconds / $len)) } | ForEach-Object { $_.Group[0] })) {
                $keepIds[$best.id] = $true
            }
        }
        foreach ($r in $rest) {
            if ($keepIds.Count -ge $MaxFrames) { break }
            $keepIds[$r.id] = $true
        }
        foreach ($f in $frames) { $f.selected = $keepIds.ContainsKey($f.id) }
        Write-Verbose "Selected $($keepIds.Count) of $($frames.Count) frames for captioning ($slices time slices); the rest stay on disk, uncaptioned"
    }
    $sorted = @($frames | Sort-Object seconds, screen)
    $sw.Stop()

    $manifest = [ordered]@{
        source      = $item.FullName
        createdAt   = (Get-Date).ToString('o')
        video       = [ordered]@{ width = $info.Width; height = $info.Height; fps = $info.Fps; duration = [math]::Round($info.Duration, 3) }
        timeWindow  = [ordered]@{ start = $window.Start.ToString('o'); end = $window.End.ToString('o'); method = $window.Method }
        settings    = [ordered]@{ sceneThreshold = $SceneThreshold; fallbackSeconds = $FallbackSeconds; minGapSeconds = $MinGapSeconds; maxFrames = $MaxFrames; transitionSeconds = $TransitionSeconds; sampleFps = $fps; duplicateHi = $DuplicateHi; duplicateLo = $DuplicateLo; duplicateFrac = $DuplicateFrac; blackPercent = $BlackPercent; captionMaxWidth = $CaptionMaxWidth }
        screens     = @($screens | ForEach-Object { [ordered]@{ index = $_.Index; width = $_.Width; height = $_.Height; x = $_.X; y = $_.Y } })
        stats       = [ordered]@{ candidates = $extracted; blackDropped = $blackCount; selected = @($sorted | Where-Object selected).Count; seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1) }
        frames      = $sorted
    }
    $manifestPath = Join-Path $OutputFolder 'manifest.json'
    $manifest | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $manifestPath -Encoding UTF8
    Write-Verbose "$extracted candidate frames, $(@($sorted | Where-Object selected).Count) selected for captioning, in $([int]$sw.Elapsed.TotalSeconds) s"

    [pscustomobject]@{
        ManifestPath = $manifestPath
        OutputFolder = $OutputFolder
        Frames       = $sorted
        Selected     = @($sorted | Where-Object selected)
        Screens      = $screens
        Candidates   = $extracted
        Seconds      = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    }
}

#endregion Phase 1

#region Phase 3: local captioning

function Assert-LocalOllama {
    <#
    .SYNOPSIS
        Refuses any Ollama endpoint or model that would send frames off this machine.
    .DESCRIPTION
        The URL must be a loopback address. Ollama cloud models (names with a 'cloud' tag, or /api/show reporting a
        remote host) are rejected, because Ollama forwards their requests to ollama.com. The model must be pulled
        and have the vision capability.
    .PARAMETER OllamaUrl
        Ollama base URL.
    .PARAMETER Model
        Model name.
    .EXAMPLE
        Assert-LocalOllama -OllamaUrl 'http://localhost:11434' -Model 'qwen3-vl:8b'
    .OUTPUTS
        The /api/show response.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$OllamaUrl,
        [Parameter(Mandatory)][string]$Model
    )
    $uri = [Uri]$OllamaUrl
    if (-not $uri.IsLoopback) { throw "OllamaUrl must be on this machine (localhost); frames are never sent elsewhere. Got: $OllamaUrl" }
    if ($Model -match '(?i)(^|[:\-])cloud($|[:\-])') { throw "Model '$Model' is an Ollama cloud model; frames must stay local." }
    try {
        $show = Invoke-RestMethod -Uri "$($OllamaUrl.TrimEnd('/'))/api/show" -Method Post -Body (@{ model = $Model } | ConvertTo-Json) -ContentType 'application/json' -TimeoutSec 30
    } catch {
        throw "Ollama at $OllamaUrl did not return model '$Model' (is the service running and the model pulled? 'ollama pull $Model'). $($_.Exception.Message)"
    }
    if ($show.remote_host -or $show.remote_model) { throw "Model '$Model' is served from $($show.remote_host); frames must stay local." }
    if ($show.capabilities -and ($show.capabilities -notcontains 'vision')) { throw "Model '$Model' has no vision capability." }
    $show
}

function Get-CaptionPrompt {
    <#
    .SYNOPSIS
        Returns the instruction text sent with every frame.
    .EXAMPLE
        Get-CaptionPrompt
    #>
    [CmdletBinding()]
    param()
    @'
You are reading one screenshot from an IT support remote-control session or a recorded training (one monitor). Return a JSON object with these keys:
app: the application in the foreground, e.g. "Microsoft Outlook", "Adobe Acrobat", "Windows Settings", "File Explorer", "Desktop".
window_title: the exact title of the active window or dialog, copied from its title bar. Empty string if there is none.
visible_text: the exact on-screen text that matters for a support ticket: error and warning messages, dialog titles and their messages, the settings shown and whether each is checked or selected, hostnames, IP addresses, file paths, version numbers, status bar messages, and chat messages with the sender name. Copy text exactly as shown, character for character; do not paraphrase. Separate items with " | ". Leave out menus, ribbons, toolbars, the taskbar, desktop icons and the rows of long data tables (give the column names only). At most 120 words.
what_changed: one short sentence on what is happening: which window, dialog, menu or setting is open, selected or highlighted.
sensitive: {"flag": true or false, "reason": short reason, "boxes": list of [x1, y1, x2, y2]}. Set flag true when the screen shows any of: a password or MFA / one-time code field with content, personal data (SSN, date of birth, home address, bank or card number), medical information, the readable body text of a client document or email, an email client's message list or message headers (From, To, Cc names and addresses), a calendar with appointment titles, a chat or messaging conversation, any email address, or a list of people's names with their email addresses or IDs. boxes: a tight box around each sensitive region, coordinates scaled 0 to 1000 relative to the image width and height. Empty list when flag is false.
key_frame: true when this screenshot would be useful evidence in the ticket: an error, a dialog, a changed setting, or a result. False for desktops, loading screens and spinners, video-call or meeting windows (participant tiles, share dialogs), reminder or notification popups, and routine navigation.
'@
}

function Get-CaptionSchema {
    <#
    .SYNOPSIS
        Returns the JSON schema passed to Ollama's structured output ('format').
    .EXAMPLE
        Get-CaptionSchema | ConvertTo-Json -Depth 10
    #>
    [CmdletBinding()]
    param()
    [ordered]@{
        type       = 'object'
        properties = [ordered]@{
            app          = @{ type = 'string' }
            window_title = @{ type = 'string' }
            visible_text = @{ type = 'string' }
            what_changed = @{ type = 'string' }
            sensitive    = [ordered]@{
                type       = 'object'
                properties = [ordered]@{
                    flag   = @{ type = 'boolean' }
                    reason = @{ type = 'string' }
                    boxes  = @{ type = 'array'; items = @{ type = 'array'; items = @{ type = 'number' } } }
                }
                required   = @('flag', 'reason', 'boxes')
            }
            key_frame    = @{ type = 'boolean' }
        }
        required   = @('app', 'window_title', 'visible_text', 'what_changed', 'sensitive', 'key_frame')
    }
}

function Invoke-OllamaVisionRequest {
    <#
    .SYNOPSIS
        Sends one image and prompt to the local Ollama chat API and returns the raw reply.
    .DESCRIPTION
        Self-contained (no calls to other functions in this file) so it can be recreated inside
        ForEach-Object -Parallel runspaces. Call Assert-LocalOllama first.
    .PARAMETER OllamaUrl
        Local Ollama base URL.
    .PARAMETER Model
        Vision model.
    .PARAMETER Prompt
        Instruction text.
    .PARAMETER ImagePath
        PNG or JPEG to send.
    .PARAMETER SchemaJson
        JSON schema for structured output; empty = free text.
    .PARAMETER NumPredict
        Maximum output tokens.
    .PARAMETER TimeoutSec
        HTTP timeout.
    .PARAMETER KeepAlive
        How long Ollama keeps the model loaded afterwards.
    .EXAMPLE
        Invoke-OllamaVisionRequest -OllamaUrl 'http://localhost:11434' -Model 'qwen3-vl:8b' -Prompt 'Describe' -ImagePath .\f.png
    .OUTPUTS
        PSCustomObject with Content, Ms, PromptTokens, OutputTokens, DoneReason.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$OllamaUrl,
        [Parameter(Mandatory)][string]$Model,
        [Parameter(Mandatory)][string]$Prompt,
        [Parameter(Mandatory)][string]$ImagePath,
        [string]$SchemaJson = '',
        [int]$NumPredict = 700,
        [int]$TimeoutSec = 180,
        [string]$KeepAlive = '15m'
    )
    $img = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($ImagePath))
    $body = [ordered]@{
        model      = $Model
        stream     = $false
        think      = $false
        keep_alive = $KeepAlive
        options    = @{ temperature = 0; num_predict = $NumPredict }
        messages   = @(@{ role = 'user'; content = $Prompt; images = @($img) })
    }
    if ($SchemaJson) { $body.format = $SchemaJson | ConvertFrom-Json -AsHashtable }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-RestMethod -Uri "$($OllamaUrl.TrimEnd('/'))/api/chat" -Method Post -Body ($body | ConvertTo-Json -Depth 20 -Compress) -ContentType 'application/json; charset=utf-8' -TimeoutSec $TimeoutSec
    $sw.Stop()
    [pscustomobject]@{
        Content      = [string]$r.message.content
        Ms           = [int]$sw.Elapsed.TotalMilliseconds
        PromptTokens = [int]$r.prompt_eval_count
        OutputTokens = [int]$r.eval_count
        DoneReason   = [string]$r.done_reason
    }
}

function ConvertTo-CaptionBool {
    <#
    .SYNOPSIS
        Reads a model's boolean that may arrive as a bool, number or string.
    .PARAMETER Value
        Value to read.
    .EXAMPLE
        ConvertTo-CaptionBool -Value 'yes'
    #>
    [CmdletBinding()]
    param($Value)
    if ($null -eq $Value) { return $false }
    if ($Value -is [bool]) { return $Value }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [double]) { return ($Value -ne 0) }
    return ([string]$Value).Trim() -match '^(?i)(true|yes|y|1)$'
}

function ConvertTo-CaptionString {
    <#
    .SYNOPSIS
        Reads a model's text field that may arrive as a string, list or object.
    .PARAMETER Value
        Value to read.
    .EXAMPLE
        ConvertTo-CaptionString -Value @('a', 'b')
    #>
    [CmdletBinding()]
    param($Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [string]) { return $Value.Trim() }
    if ($Value -is [System.Collections.IDictionary]) { return (($Value.GetEnumerator() | ForEach-Object { "$($_.Key): $($_.Value)" }) -join ' | ') }
    if ($Value -is [System.Collections.IEnumerable]) { return ((@($Value) | ForEach-Object { ConvertTo-CaptionString -Value $_ }) -join ' | ') }
    [string]$Value
}

function Get-ValidSensitiveBox {
    <#
    .SYNOPSIS
        Keeps only well-formed [x1, y1, x2, y2] boxes on the 0-1000 scale.
    .PARAMETER Boxes
        Boxes as returned by the model.
    .EXAMPLE
        Get-ValidSensitiveBox -Boxes @(,@(100, 100, 400, 300))
    .OUTPUTS
        int[] boxes (x1, y1, x2, y2), each at least 5 units wide and high.
    #>
    [CmdletBinding()]
    param($Boxes)
    foreach ($b in @($Boxes)) {
        if ($null -eq $b -or $b -is [string]) { continue }
        $n = @($b)
        if ($n.Count -ne 4) { continue }
        try { $v = @($n | ForEach-Object { [double]$_ }) } catch { continue }
        if (@($v | Where-Object { $_ -lt 0 -or $_ -gt 1000 }).Count -gt 0) { continue }
        if ($v[2] - $v[0] -lt 5 -or $v[3] - $v[1] -lt 5) { continue }
        , [int[]]@($v | ForEach-Object { [math]::Round($_) })
    }
}

function ConvertFrom-CaptionJson {
    <#
    .SYNOPSIS
        Parses a model reply into a normalized caption, tolerating code fences, chatter, wrong types and missing keys.
    .DESCRIPTION
        Status 'ok' = every key present. 'partial' = valid JSON with some keys missing (filled with defaults).
        'invalid' = no parseable JSON object (empty, truncated or not JSON). Never throws.
    .PARAMETER Text
        Raw model reply.
    .EXAMPLE
        ConvertFrom-CaptionJson -Text $reply.Content
    .OUTPUTS
        PSCustomObject with Status, Missing, Error and Caption (app, window_title, visible_text, what_changed,
        sensitive {flag, reason, boxes}, key_frame).
    #>
    [CmdletBinding()]
    param([AllowEmptyString()][AllowNull()][string]$Text)
    $required = @('app', 'window_title', 'visible_text', 'what_changed', 'sensitive', 'key_frame')
    $fail = { param($msg) [pscustomobject]@{ Status = 'invalid'; Missing = $required; Error = $msg; Caption = $null } }
    if ([string]::IsNullOrWhiteSpace($Text)) { return (& $fail 'empty reply') }
    $t = $Text.Trim() -replace '^```(?:json)?\s*', '' -replace '\s*```$', ''
    $i = $t.IndexOf('{')
    $j = $t.LastIndexOf('}')
    if ($i -lt 0 -or $j -le $i) { return (& $fail 'no JSON object in reply') }
    try {
        $o = $t.Substring($i, $j - $i + 1) | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    } catch {
        return (& $fail "JSON parse error: $($_.Exception.Message)")
    }
    if ($o -isnot [System.Collections.IDictionary]) { return (& $fail 'reply is not a JSON object') }
    $missing = @($required | Where-Object { -not $o.Contains($_) })

    $sens = $o['sensitive']
    $flag = $false; $reason = ''; $boxes = @()
    if ($sens -is [System.Collections.IDictionary]) {
        $flag = ConvertTo-CaptionBool -Value $sens['flag']
        $reason = ConvertTo-CaptionString -Value $sens['reason']
        $boxes = @(Get-ValidSensitiveBox -Boxes $sens['boxes'])
    } elseif ($null -ne $sens) {
        $flag = ConvertTo-CaptionBool -Value $sens
    }
    $caption = [ordered]@{
        app          = ConvertTo-CaptionString -Value $o['app']
        window_title = ConvertTo-CaptionString -Value $o['window_title']
        visible_text = ConvertTo-CaptionString -Value $o['visible_text']
        what_changed = ConvertTo-CaptionString -Value $o['what_changed']
        sensitive    = [ordered]@{ flag = $flag; reason = $reason; boxes = $boxes }
        key_frame    = ConvertTo-CaptionBool -Value $o['key_frame']
    }
    [pscustomobject]@{
        Status  = if ($missing.Count -eq 0) { 'ok' } else { 'partial' }
        Missing = $missing
        Error   = if ($missing.Count) { "missing: $($missing -join ', ')" } else { '' }
        Caption = $caption
    }
}

function Test-ConfidentSensitiveBox {
    <#
    .SYNOPSIS
        Decides whether the model's boxes are good enough to blur instead of withholding the frame.
    .DESCRIPTION
        Confident = at least one valid box and the boxes cover no more than -MaxCoverage of the frame (a box over
        most of the screen means the model could not localize the sensitive content).
    .PARAMETER Boxes
        Valid boxes from Get-ValidSensitiveBox.
    .PARAMETER MaxCoverage
        Largest share of the frame (0-1) the boxes may cover.
    .EXAMPLE
        Test-ConfidentSensitiveBox -Boxes $caption.sensitive.boxes
    #>
    [CmdletBinding()]
    param($Boxes, [double]$MaxCoverage = 0.5)
    $list = @($Boxes | Where-Object { $null -ne $_ })
    if ($list.Count -eq 0) { return $false }
    $area = 0.0
    foreach ($b in $list) { $area += ($b[2] - $b[0]) * ($b[3] - $b[1]) }
    return ($area / 1000000.0) -le $MaxCoverage
}

function Write-RedactedFrame {
    <#
    .SYNOPSIS
        Writes a copy of a frame with the given regions pixelated beyond recovery.
    .PARAMETER Path
        Source image.
    .PARAMETER Destination
        Output PNG.
    .PARAMETER Boxes
        [x1, y1, x2, y2] boxes on the 0-1000 scale.
    .PARAMETER PadPercent
        Margin added around each box, as a percentage of the image size.
    .EXAMPLE
        Write-RedactedFrame -Path .\frames\s1_00012.png -Destination .\redacted\s1_00012.png -Boxes $boxes
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)]$Boxes,
        [double]$PadPercent = 1.5
    )
    $info = Get-VideoInfo -Path $Path
    $W = $info.Width; $H = $info.Height
    $padX = [int]($W * $PadPercent / 100); $padY = [int]($H * $PadPercent / 100)
    $list = @($Boxes)
    $parts = @("[0:v]format=rgb24,split=$($list.Count + 1)[base]" + (-join (1..$list.Count | ForEach-Object { "[c$_]" })))
    $prev = 'base'
    for ($k = 1; $k -le $list.Count; $k++) {
        $b = $list[$k - 1]
        $x1 = [math]::Max(0, [int]($b[0] * $W / 1000) - $padX); $y1 = [math]::Max(0, [int]($b[1] * $H / 1000) - $padY)
        $x2 = [math]::Min($W, [int]($b[2] * $W / 1000) + $padX); $y2 = [math]::Min($H, [int]($b[3] * $H / 1000) + $padY)
        $w = [math]::Max(2, $x2 - $x1); $h = [math]::Max(2, $y2 - $y1)
        $sw = [math]::Max(1, [int]($w / 32)); $sh = [math]::Max(1, [int]($h / 32))
        $parts += "[c$k]crop=$($w):$($h):$($x1):$($y1),scale=$($sw):$($sh):flags=area,scale=$($w):$($h):flags=neighbor[p$k]"
        $parts += "[$prev][p$k]overlay=$($x1):$($y1)[o$k]"
        $prev = "o$k"
    }
    $dir = Split-Path $Destination -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Invoke-NativeTool -FilePath 'ffmpeg' -ArgumentList @('-hide_banner', '-loglevel', 'error', '-y', '-i', $Path, '-filter_complex', ($parts -join ';'), '-map', "[$prev]", '-frames:v', '1', '-update', '1', $Destination) | Out-Null
    Get-Item -LiteralPath $Destination
}

function Invoke-CaptionBatch {
    <#
    .SYNOPSIS
        Sends a list of frames to the local model, optionally several at a time, and returns the raw replies.
    .PARAMETER Items
        Objects with Id and Image (full path).
    .PARAMETER RequestArgs
        Hashtable splatted into Invoke-OllamaVisionRequest (OllamaUrl, Model, Prompt, SchemaJson, NumPredict...).
    .PARAMETER ThrottleLimit
        Concurrent requests (1 = sequential).
    .EXAMPLE
        Invoke-CaptionBatch -Items $items -RequestArgs $req -ThrottleLimit 2
    .OUTPUTS
        Objects with Id, Response (or $null) and Error.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Items,
        [Parameter(Mandatory)][hashtable]$RequestArgs,
        [int]$ThrottleLimit = 1
    )
    if ($ThrottleLimit -le 1) {
        $n = 0
        foreach ($it in $Items) {
            $n++
            Write-Verbose "Captioning $($it.Id) ($n of $($Items.Count))"
            try {
                $r = Invoke-OllamaVisionRequest @RequestArgs -ImagePath $it.Image
                [pscustomobject]@{ Id = $it.Id; Response = $r; Error = '' }
            } catch {
                [pscustomobject]@{ Id = $it.Id; Response = $null; Error = $_.Exception.Message }
            }
        }
        return
    }
    $def = ${function:Invoke-OllamaVisionRequest}.ToString()
    $Items | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
        $it = $_
        ${function:Invoke-OllamaVisionRequest} = [scriptblock]::Create($using:def)
        $a = $using:RequestArgs
        try {
            $r = Invoke-OllamaVisionRequest @a -ImagePath $it.Image
            [pscustomobject]@{ Id = $it.Id; Response = $r; Error = '' }
        } catch {
            [pscustomobject]@{ Id = $it.Id; Response = $null; Error = $_.Exception.Message }
        }
    }
}

function Get-SensitiveRuleReason {
    <#
    .SYNOPSIS
        Returns why a caption must be treated as sensitive even when the model did not flag it, or ''.
    .DESCRIPTION
        A backstop for the small vision model, which misses some sensitive screens: any email address in the
        caption, or a mail, calendar or chat screen. The caption itself is the only input, so this works on frames
        the model described but did not flag.
    .PARAMETER Caption
        Parsed caption (app, window_title, visible_text, what_changed).
    .EXAMPLE
        Get-SensitiveRuleReason -Caption $c
    #>
    [CmdletBinding()]
    param($Caption)
    if (-not $Caption) { return '' }
    $all = "$($Caption.app) | $($Caption.window_title) | $($Caption.visible_text) | $($Caption.what_changed)"
    if ($all -match '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]{2,}') { return 'rule: email address visible' }
    $where = "$($Caption.app) | $($Caption.window_title) | $($Caption.what_changed)"
    if ("$($Caption.app) | $($Caption.window_title)" -match '(?i)\boutlook\b|gmail|thunderbird|\bmail\b') { return 'rule: mail or calendar app' }
    if ($where -match '(?i)\b(inbox|calendar|message list|chat|conversation|upcoming events|appointments?)\b') { return 'rule: inbox, calendar or chat screen' }
    ''
}

function Invoke-FrameCaption {
    <#
    .SYNOPSIS
        Describes the selected frames in manifest.json with a local Ollama vision model and writes screen-log.json.
    .DESCRIPTION
        One image per request, structured JSON output (app, window_title, visible_text, what_changed, sensitive,
        key_frame). A reply that is not valid JSON, or is missing keys, is retried once with a larger token budget;
        a reply that still has no JSON is recorded with status 'failed' and the raw text, and the run continues.
        Sensitive frames are never key frames and are marked doNotAttach. When the model gave confident boxes a
        pixelated copy is written to redacted\ and the entry is marked reviewBeforeAttach (the boxes often miss part
        of the sensitive content, so a person checks the copy). -AttachRedacted makes that copy attachable instead.
        Only a loopback Ollama URL and a local (non-cloud) model are accepted.
    .PARAMETER ManifestPath
        manifest.json from Get-ScreenFrames.
    .PARAMETER Model
        Local vision model.
    .PARAMETER OllamaUrl
        Local Ollama base URL.
    .PARAMETER ThrottleLimit
        Concurrent requests.
    .PARAMETER NumPredict
        Output token budget per frame (the retry uses 1.5x).
    .PARAMETER UseFullResolution
        Send the full-resolution frame instead of the downscaled caption copy.
    .PARAMETER NoRedact
        Do not write pixelated copies.
    .PARAMETER AttachRedacted
        Treat a pixelated copy (confident boxes only) as attachable, so the frame can be a key frame.
    .PARAMETER FrameId
        Caption only these frame ids (for testing and benchmarks).
    .PARAMETER LogName
        Output file name in the job folder.
    .PARAMETER TimeoutSec
        Per-request timeout.
    .PARAMETER KeepAlive
        How long Ollama keeps the model loaded after the last frame (Ollama duration, e.g. '5m', '0').
    .EXAMPLE
        Invoke-FrameCaption -ManifestPath '.\To Transcribe\Screen\Job\manifest.json' -Verbose
    .OUTPUTS
        PSCustomObject with ScreenLogPath, Entries and Stats.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ManifestPath,
        [string]$Model = 'qwen3-vl:8b-instruct',
        [string]$OllamaUrl = 'http://localhost:11434',
        [int]$ThrottleLimit = 1,
        [int]$NumPredict = 700,
        [switch]$UseFullResolution,
        [switch]$NoRedact,
        [switch]$AttachRedacted,
        [string[]]$FrameId = @(),
        [string]$LogName = 'screen-log.json',
        [int]$TimeoutSec = 180,
        [string]$KeepAlive = '5m'
    )
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Assert-LocalOllama -OllamaUrl $OllamaUrl -Model $Model | Out-Null
    $folder = Split-Path (Resolve-Path -LiteralPath $ManifestPath).Path -Parent
    $manifest = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json
    $frames = @($manifest.frames | Where-Object { $_.selected -ne $false })
    if ($FrameId.Count) { $frames = @($manifest.frames | Where-Object { $FrameId -contains $_.id }) }
    $items = @($frames | ForEach-Object {
            $rel = if ($UseFullResolution) { $_.file } else { $_.captionFile }
            [pscustomobject]@{ Id = $_.id; Image = (Join-Path $folder $rel) }
        })
    $req = @{
        OllamaUrl  = $OllamaUrl
        Model      = $Model
        Prompt     = (Get-CaptionPrompt)
        SchemaJson = (Get-CaptionSchema | ConvertTo-Json -Depth 10 -Compress)
        NumPredict = $NumPredict
        TimeoutSec = $TimeoutSec
        KeepAlive  = $KeepAlive
    }
    $raw = @{}
    if ($items.Count) {
        foreach ($r in @(Invoke-CaptionBatch -Items $items -RequestArgs $req -ThrottleLimit $ThrottleLimit)) { $raw[$r.Id] = $r }
    }
    $parsed = @{}
    $retry = @()
    foreach ($it in $items) {
        $r = $raw[$it.Id]
        $p = if ($r -and $r.Response) { ConvertFrom-CaptionJson -Text $r.Response.Content } else { [pscustomobject]@{ Status = 'invalid'; Error = $r.Error; Caption = $null } }
        $parsed[$it.Id] = $p
        if ($p.Status -ne 'ok') { $retry += $it }
    }
    $retried = @{}
    if ($retry.Count) {
        Write-Verbose "Retrying $($retry.Count) frame(s) with bad or partial JSON"
        $req.NumPredict = [int]($NumPredict * 1.5)
        foreach ($r in @(Invoke-CaptionBatch -Items $retry -RequestArgs $req -ThrottleLimit $ThrottleLimit)) {
            $retried[$r.Id] = $true
            $p2 = if ($r.Response) { ConvertFrom-CaptionJson -Text $r.Response.Content } else { [pscustomobject]@{ Status = 'invalid'; Error = $r.Error; Caption = $null } }
            $first = $parsed[$r.Id]
            if ($p2.Status -eq 'ok' -or ($p2.Status -eq 'partial' -and $first.Status -eq 'invalid')) {
                $parsed[$r.Id] = $p2
                $raw[$r.Id] = $r
            }
        }
    }

    $entries = foreach ($f in $frames) {
        $p = $parsed[$f.id]
        $r = $raw[$f.id]
        $resp = if ($r) { $r.Response } else { $null }
        $status = if ($p.Status -eq 'invalid') { 'failed' } else { $p.Status }
        $c = $p.Caption
        if ($c -and -not $c.sensitive.flag) {
            $ruleWhy = Get-SensitiveRuleReason -Caption $c
            if ($ruleWhy) { $c.sensitive = [ordered]@{ flag = $true; reason = $ruleWhy; boxes = @() } }
        }
        $sensitive = [bool]($c -and $c.sensitive.flag)
        $attach = $f.file
        $doNotAttach = $false
        $redacted = ''
        $review = $false
        if ($sensitive) {
            $doNotAttach = $true
            if (-not $NoRedact -and (Test-ConfidentSensitiveBox -Boxes $c.sensitive.boxes)) {
                $redacted = "redacted\$($f.id).png"
                try {
                    Write-RedactedFrame -Path (Join-Path $folder $f.file) -Destination (Join-Path $folder $redacted) -Boxes $c.sensitive.boxes | Out-Null
                    if ($AttachRedacted) {
                        $attach = $redacted
                        $doNotAttach = $false
                    } else {
                        $review = $true
                    }
                } catch {
                    Write-Verbose "Redaction failed for $($f.id): $($_.Exception.Message)"
                    $redacted = ''
                }
            }
        }
        if ($status -eq 'failed') { $doNotAttach = $true }
        [pscustomobject][ordered]@{
            id           = $f.id
            file         = $f.file
            screen       = $f.screen
            seconds      = $f.seconds
            time         = $f.time
            status       = $status
            app          = if ($c) { $c.app } else { '' }
            window_title = if ($c) { $c.window_title } else { '' }
            visible_text = if ($c) { $c.visible_text } else { '' }
            what_changed = if ($c) { $c.what_changed } else { '' }
            sensitive    = if ($c) { $c.sensitive } else { [ordered]@{ flag = $false; reason = ''; boxes = @() } }
            key_frame    = [bool]($c -and $c.key_frame -and -not $doNotAttach)
            modelKeyFrame = [bool]($c -and $c.key_frame)
            doNotAttach  = $doNotAttach
            attachFile   = if ($doNotAttach) { '' } else { $attach }
            redactedFile = $redacted
            reviewBeforeAttach = $review
            retried      = $retried.ContainsKey($f.id)
            error        = if ($status -ne 'ok') { [string]$p.Error } else { '' }
            raw          = if ($status -eq 'failed' -and $resp) { $resp.Content.Substring(0, [math]::Min(2000, $resp.Content.Length)) } else { '' }
            ms           = if ($resp) { $resp.Ms } else { 0 }
            outputTokens = if ($resp) { $resp.OutputTokens } else { 0 }
        }
    }
    $entries = @($entries)
    $sw.Stop()
    $ok = @($entries | Where-Object status -ne 'failed')
    $stats = [ordered]@{
        frames        = $entries.Count
        captioned     = $ok.Count
        partial       = @($entries | Where-Object status -eq 'partial').Count
        failed        = @($entries | Where-Object status -eq 'failed').Count
        retried       = $retried.Count
        sensitive     = @($entries | Where-Object { $_.sensitive.flag }).Count
        redacted      = @($entries | Where-Object redactedFile).Count
        review        = @($entries | Where-Object reviewBeforeAttach).Count
        doNotAttach   = @($entries | Where-Object doNotAttach).Count
        keyFrames     = @($entries | Where-Object key_frame).Count
        seconds       = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        avgMsPerFrame = if ($ok.Count) { [int](($ok | Measure-Object ms -Average).Average) } else { 0 }
    }
    $log = [ordered]@{
        model        = $Model
        ollamaUrl    = $OllamaUrl
        createdAt    = (Get-Date).ToString('o')
        manifest     = (Resolve-Path -LiteralPath $ManifestPath).Path
        settings     = [ordered]@{ throttleLimit = $ThrottleLimit; numPredict = $NumPredict; fullResolution = [bool]$UseFullResolution; redact = -not $NoRedact; attachRedacted = [bool]$AttachRedacted }
        stats        = $stats
        entries      = $entries
    }
    $logPath = Join-Path $folder $LogName
    $log | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $logPath -Encoding UTF8
    Write-Verbose "Captioned $($ok.Count) of $($entries.Count) frames in $($stats.seconds) s ($($stats.failed) failed, $($stats.sensitive) sensitive)"
    [pscustomobject]@{ ScreenLogPath = $logPath; Entries = $entries; Stats = [pscustomobject]$stats }
}

#endregion Phase 3

#region Phase 4: merged timeline and wrapper

function ConvertFrom-TranscriptFile {
    <#
    .SYNOPSIS
        Reads a timed transcript (SRT, VTT, or the transcriber's '[hh:mm:ss]  Name: text' output) into segments.
    .DESCRIPTION
        Speaker names are taken from a leading 'Name: ' or '(speaker N) ' on each line. A transcript without
        timestamps cannot be merged: run transcribe_cli.py with --timestamps start, or use the .srt output.
    .PARAMETER Path
        Transcript file.
    .PARAMETER DefaultSpeaker
        Name used for lines without a speaker label ('' = none).
    .EXAMPLE
        ConvertFrom-TranscriptFile -Path '.\Training Session.srt'
    .OUTPUTS
        Objects with Seconds, End, Speaker and Text.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$DefaultSpeaker = ''
    )
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $toSec = { param($h, $m, $s, $f) [int]$h * 3600 + [int]$m * 60 + [int]$s + $(if ($f) { [double]::Parse("0.$f", $inv) } else { 0 }) }
    $split = {
        param($text)
        $t = ($text -replace '<[^>]+>', '').Trim()
        if ($t -match '^\(speaker (\d+)\)\s+(.*)$') { return @("Speaker $($Matches[1])", $Matches[2]) }
        if ($t -match "^([A-Z][\w .'-]{0,40}):\s+(.+)$") { return @($Matches[1].Trim(), $Matches[2]) }
        @($DefaultSpeaker, $t)
    }
    $data = (Get-Content -LiteralPath $Path -Raw -Encoding UTF8) -replace "`r`n", "`n"
    $segs = New-Object System.Collections.Generic.List[object]
    $cue = '(\d+):(\d{2}):(\d{2})(?:[,.](\d+))?\s*-->\s*(\d+):(\d{2}):(\d{2})(?:[,.](\d+))?'
    if ($data -match $cue) {
        foreach ($block in ($data.Trim() -split "\n\s*\n")) {
            $lines = $block -split "`n"
            for ($i = 0; $i -lt $lines.Count; $i++) {
                if ($lines[$i] -match $cue) {
                    $start = & $toSec $Matches[1] $Matches[2] $Matches[3] $Matches[4]
                    $end = & $toSec $Matches[5] $Matches[6] $Matches[7] $Matches[8]
                    $text = (($lines[($i + 1)..($lines.Count - 1)] | Where-Object { $_.Trim() }) -join ' ')
                    if ($i + 1 -ge $lines.Count -or -not $text.Trim()) { break }
                    $who, $what = & $split $text
                    $segs.Add([pscustomobject]@{ Seconds = $start; End = $end; Speaker = $who; Text = $what })
                    break
                }
            }
        }
    } else {
        foreach ($line in ($data -split "`n")) {
            if ($line -match '^\[(?:(\d+):)?(\d{1,2}):(\d{2})(?:[.,](\d+))?(?:\s*-->[^\]]*)?\]\s*(.+)$') {
                $h = if ($Matches[1]) { $Matches[1] } else { 0 }
                $who, $what = & $split $Matches[5]
                $segs.Add([pscustomobject]@{ Seconds = (& $toSec $h $Matches[2] $Matches[3] $Matches[4]); End = $null; Speaker = $who; Text = $what })
            }
        }
    }
    if ($segs.Count -eq 0) {
        throw "No timestamps found in $Path. Run transcribe_cli.py with --timestamps start, or use the .srt output."
    }
    $segs
}

function Format-TimelineTime {
    <#
    .SYNOPSIS
        Formats seconds as mm:ss, or h:mm:ss from one hour; negative values get a leading '-'.
    .PARAMETER Seconds
        Seconds on the timeline.
    .EXAMPLE
        Format-TimelineTime -Seconds 156.4
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][double]$Seconds)
    $sign = if ($Seconds -lt 0) { '-' } else { '' }
    $t = [TimeSpan]::FromSeconds([math]::Floor([math]::Abs($Seconds)))
    if ($t.TotalHours -ge 1) { return '{0}{1}:{2:D2}:{3:D2}' -f $sign, [int][math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds }
    '{0}{1:D2}:{2:D2}' -f $sign, [int][math]::Floor($t.TotalMinutes), $t.Seconds
}

function Format-ScreenTimelineEntry {
    <#
    .SYNOPSIS
        Turns one screen-log entry into the text of a timeline line (without the time).
    .DESCRIPTION
        '[SCREEN n] app - window title: what changed | "visible text" [KEY id]'. For a sensitive frame only the app
        name is kept (unless -IncludeSensitiveText): the window title, the description and the model's reason can
        carry the same personal or client data as the visible text. The line says the frame must not be attached.
    .PARAMETER Entry
        A screen-log.json entry.
    .PARAMETER IsKey
        Mark the line as a key frame.
    .PARAMETER MaxTextLength
        Longest visible text kept on the line.
    .PARAMETER IncludeSensitiveText
        Keep the title, description, visible text and reason of sensitive frames.
    .EXAMPLE
        Format-ScreenTimelineEntry -Entry $log.entries[0] -IsKey
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Entry,
        [switch]$IsKey,
        [int]$MaxTextLength = 350,
        [switch]$IncludeSensitiveText
    )
    $tag = "[SCREEN $($Entry.screen)]"
    if ($Entry.status -eq 'failed') { return "$tag (caption failed for frame $($Entry.id))" }
    $sens = [bool]$Entry.sensitive.flag
    if ($sens -and -not $IncludeSensitiveText) {
        $app = if ($Entry.app) { "$($Entry.app) " } else { '' }
        $what = if ($IsKey) { "KEY $($Entry.id) uses the pixelated copy" } else { 'do not attach' }
        return "$tag $($app)(sensitive content, details withheld) [SENSITIVE; $what]"
    }
    $name = (@($Entry.app, $Entry.window_title) | Where-Object { $_ } | Select-Object -Unique) -join ' - '
    $line = "$tag $name"
    if ($Entry.what_changed) { $line += ": $($Entry.what_changed.TrimEnd('.'))" }
    $text = [string]$Entry.visible_text
    if ($text) {
        if ($text.Length -gt $MaxTextLength) { $text = $text.Substring(0, $MaxTextLength).TrimEnd() + '...' }
        $line += " | `"$text`""
    }
    $why = if ($Entry.sensitive.reason) { $Entry.sensitive.reason } else { 'sensitive content' }
    if ($sens -and $IsKey) {
        $line += " [SENSITIVE: $why; KEY $($Entry.id) uses the pixelated copy]"
    } elseif ($sens) {
        $line += " [SENSITIVE: $why; do not attach]"
    } elseif ($IsKey) {
        $line += " [KEY $($Entry.id)]"
    }
    $line
}

function Select-KeyFrame {
    <#
    .SYNOPSIS
        Picks a short list of attachable key frames from screen-log entries.
    .DESCRIPTION
        A key frame needs the model's key_frame flag and an attachable file (never a sensitive frame that was not
        explicitly redacted). Loading screens, meeting and video-call views, reminders and the recorder's own window
        (-ExcludePattern, matched against app, window title and what changed) are dropped. Frames are then grouped by screen and window (title, or app when there is none):
        each window is represented once, by its first error frame if it showed an error, otherwise by its last frame
        (the settled state). Error windows come first, then the windows seen most often, up to -MaxKeyFrames.
    .PARAMETER Entries
        screen-log.json entries.
    .PARAMETER MaxKeyFrames
        Longest list returned; 0 = no limit.
    .PARAMETER ExcludePattern
        Regex for app/window titles that are never key frames.
    .PARAMETER ErrorPattern
        Regex that marks error frames (matched against window title, what changed and visible text). The default
        skips "Last error" so ScreenConnect's status panel does not count.
    .EXAMPLE
        Select-KeyFrame -Entries $log.entries -MaxKeyFrames 8
    .OUTPUTS
        The chosen entries with a Priority property ('error' or 'normal'), in time order.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Entries,
        [int]$MaxKeyFrames = 8,
        [string]$ExcludePattern = '(?i)one moment please|loading|please wait|spinner|splash|\bOBS\b|video (call|conference)|participants?\b|share content|recording title|title (slide|screen)|reminder|snooze|new tab\b',
        [string]$ErrorPattern = "(?i)(?<!last )\berror|fail|cannot|can't|unable|denied|invalid|not found|missing|warning|exception"
    )
    $cand = @($Entries | Where-Object {
            $_.key_frame -and -not $_.doNotAttach -and $_.attachFile -and $_.status -ne 'failed' -and
            -not ("$($_.app) | $($_.window_title) | $($_.what_changed)" -match $ExcludePattern)
        } | Sort-Object seconds, screen)
    $groups = @($cand | Group-Object { $w = if ($_.window_title) { $_.window_title } else { $_.app }; "$($_.screen)|$($w.Trim().ToLowerInvariant())" })
    $picks = foreach ($g in $groups) {
        $errs = @($g.Group | Where-Object { "$($_.window_title) | $($_.what_changed) | $($_.visible_text)" -match $ErrorPattern })
        $e = if ($errs.Count) { $errs[0] } else { $g.Group[-1] }
        $e | Add-Member -NotePropertyName Priority -NotePropertyValue $(if ($errs.Count) { 'error' } else { 'normal' }) -Force
        [pscustomobject]@{ Entry = $e; IsError = [bool]$errs.Count; Seen = $g.Count }
    }
    $ranked = @($picks | Sort-Object -Property @{ Expression = 'IsError'; Descending = $true }, @{ Expression = 'Seen'; Descending = $true }, @{ Expression = { $_.Entry.seconds } })
    if ($MaxKeyFrames -gt 0) { $ranked = @($ranked | Select-Object -First $MaxKeyFrames) }
    @($ranked | ForEach-Object Entry | Sort-Object seconds, screen)
}

function Merge-CallTimeline {
    <#
    .SYNOPSIS
        Merges transcript segments and screen-log entries into one time-ordered timeline.txt, plus key-frames.json.
    .DESCRIPTION
        Screen times are moved onto the call timeline with -OffsetSeconds (call seconds = screen seconds + offset).
        Frames outside the call are labelled (before call) / (after call). Consecutive frames of one screen with the
        same app, title and text are collapsed. Frames that were extracted but not captioned (over the caption
        budget) are listed by time at the end so they can still be opened. Without a transcript the result is a
        video-only timeline whose times count from the start of the screen recording.
    .PARAMETER ScreenLogPath
        screen-log.json from Invoke-FrameCaption.
    .PARAMETER TranscriptPath
        Timed transcript (see ConvertFrom-TranscriptFile); optional.
    .PARAMETER OffsetSeconds
        From Get-CallScreenOffset; 0 when screen and audio are already in sync.
    .PARAMETER CallDuration
        Call length in seconds, for the before/after labels; 0 = unknown.
    .PARAMETER CallStart
        Wall-clock time of audio 0:00, for the header.
    .PARAMETER DefaultSpeaker
        Name for transcript lines without a speaker label.
    .PARAMETER OutputPath
        timeline.txt path; default next to the screen log.
    .PARAMETER MaxTextLength
        Longest on-screen text kept per line.
    .PARAMETER MaxKeyFrames
        Longest key-frame list (see Select-KeyFrame); 0 = no limit.
    .PARAMETER IncludeSensitiveText
        Keep on-screen text of frames flagged sensitive (left out by default, since the timeline is shared).
    .EXAMPLE
        Merge-CallTimeline -ScreenLogPath .\screen-log.json -TranscriptPath '.\Training Session.srt'
    .OUTPUTS
        PSCustomObject with TimelinePath, KeyFramesPath, KeyFrames, ReviewFrames, Lines, TranscriptSegments and
        Uncaptioned.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ScreenLogPath,
        [string]$TranscriptPath = '',
        [double]$OffsetSeconds = 0,
        [double]$CallDuration = 0,
        [Nullable[DateTimeOffset]]$CallStart = $null,
        [string]$DefaultSpeaker = '',
        [string]$OutputPath = '',
        [int]$MaxTextLength = 350,
        [int]$MaxKeyFrames = 8,
        [switch]$IncludeSensitiveText
    )
    $folder = Split-Path (Resolve-Path -LiteralPath $ScreenLogPath).Path -Parent
    if (-not $OutputPath) { $OutputPath = Join-Path $folder 'timeline.txt' }
    $log = Get-Content -LiteralPath $ScreenLogPath -Raw | ConvertFrom-Json
    $manifest = if ($log.manifest -and (Test-Path -LiteralPath $log.manifest)) { Get-Content -LiteralPath $log.manifest -Raw | ConvertFrom-Json } else { $null }
    $entries = @($log.entries | Sort-Object seconds, screen)
    $pos = { param($sec) Get-CallTimelinePosition -Seconds $sec -OffsetSeconds $OffsetSeconds -CallDuration $CallDuration }

    $items = New-Object System.Collections.Generic.List[object]
    $segments = @()
    if ($TranscriptPath) {
        $segments = @(ConvertFrom-TranscriptFile -Path $TranscriptPath -DefaultSpeaker $DefaultSpeaker)
        foreach ($s in $segments) {
            $text = if ($s.Speaker) { "$($s.Speaker): $($s.Text)" } else { $s.Text }
            $items.Add([pscustomobject]@{ T = [double]$s.Seconds; Order = 0; Text = $text })
        }
    }

    $keyEntries = @(Select-KeyFrame -Entries $entries -MaxKeyFrames $MaxKeyFrames)
    $keyIds = @{}
    foreach ($k in $keyEntries) { $keyIds[$k.id] = $k.Priority }
    $describe = {
        param($e, $file)
        $p = & $pos $e.seconds
        $hide = ([bool]$e.sensitive.flag -and -not $IncludeSensitiveText)  # same rule as the timeline line
        [pscustomobject][ordered]@{
            id = $e.id; callTime = (Format-TimelineTime -Seconds $p.CallSeconds); callSeconds = $p.CallSeconds; phase = $p.Phase
            clockTime = $e.time; screen = $e.screen; app = $e.app
            window_title = $(if ($hide) { '' } else { $e.window_title }); what_changed = $(if ($hide) { 'sensitive content, details withheld' } else { $e.what_changed })
            file = (Join-Path $folder $file)
        }
    }
    $keys = @($keyEntries | ForEach-Object {
            $d = & $describe $_ $_.attachFile
            $d | Add-Member -NotePropertyName priority -NotePropertyValue $_.Priority
            $d
        } | Sort-Object @{ Expression = { $_.priority -eq 'error' }; Descending = $true }, callSeconds)
    $review = @($entries | Where-Object reviewBeforeAttach | ForEach-Object {
            $d = & $describe $_ $_.redactedFile
            $d | Add-Member -NotePropertyName reason -NotePropertyValue $(if ($IncludeSensitiveText) { $_.sensitive.reason } else { 'sensitive' })
            $d
        })

    $last = @{}
    foreach ($e in $entries) {
        $p = & $pos $e.seconds
        $isKey = $keyIds.ContainsKey($e.id)
        $sig = "$($e.app)|$($e.window_title)|$($e.visible_text)"
        $dup = ($e.status -ne 'failed' -and $last[[string]$e.screen] -eq $sig -and -not $isKey)
        $last[[string]$e.screen] = $sig
        if ($dup) { continue }
        $text = Format-ScreenTimelineEntry -Entry $e -IsKey:$isKey -MaxTextLength $MaxTextLength -IncludeSensitiveText:$IncludeSensitiveText
        if ($p.Phase -ne 'during') { $text += " ($($p.Phase) call)" }
        $items.Add([pscustomobject]@{ T = [double]$p.CallSeconds; Order = 1; Text = $text })
    }

    $captioned = @{}
    foreach ($e in $entries) { $captioned[$e.id] = $true }
    $uncaptioned = @()
    if ($manifest) {
        $uncaptioned = @($manifest.frames | Where-Object { -not $captioned.ContainsKey($_.id) } | Sort-Object seconds, screen | ForEach-Object {
                $p = & $pos $_.seconds
                "$(Format-TimelineTime -Seconds $p.CallSeconds) $($_.id)"
            })
    }

    $hdr = @()
    $name = if ($manifest) { Split-Path $manifest.source -Leaf } else { Split-Path $folder -Leaf }
    $hdr += "# Timeline: $name"
    if ($TranscriptPath) {
        $start = if ($null -ne $CallStart) { ' Audio 0:00 = {0:yyyy-MM-dd HH:mm:ss.f zzz}.' -f $CallStart.Value } else { '' }
        $hdr += "# Times are call time (audio position).$start Screen offset: $('{0:+0.0;-0.0;0.0}' -f $OffsetSeconds) s."
    } else {
        $origin = if ($manifest) { ' Recording start = {0}.' -f ((ConvertTo-DateTimeOffsetValue -Value $manifest.timeWindow.start).ToString('yyyy-MM-dd HH:mm:ss zzz')) } else { '' }
        $hdr += "# Video-only timeline: times count from the start of the screen recording.$origin"
    }
    $sens = @($entries | Where-Object { $_.sensitive.flag }).Count
    $hdr += "# Screen: $($entries.Count) frames captioned locally by $($log.model); $($keys.Count) key frames (key-frames.json); $sens flagged sensitive (details withheld, not attachable)."
    $hdr += '# Frame files: <job folder>\frames\<id>.png. [KEY id] marks frames suitable for the ticket.'
    $hdr += ''
    $body = @($items | Sort-Object T, Order | ForEach-Object { "[$(Format-TimelineTime -Seconds $_.T)] $($_.Text)" })
    $tail = @()
    if ($uncaptioned.Count) {
        $tail += ''
        $tail += "# Other frames on disk, not captioned (over the caption budget). Open one by time if the transcript needs it:"
        for ($i = 0; $i -lt $uncaptioned.Count; $i += 8) { $tail += '# ' + ($uncaptioned[$i..([math]::Min($i + 7, $uncaptioned.Count - 1))] -join ', ') }
    }
    ($hdr + $body + $tail) | Set-Content -LiteralPath $OutputPath -Encoding UTF8

    $keyPath = Join-Path (Split-Path $OutputPath -Parent) 'key-frames.json'
    [ordered]@{ keyFrames = $keys; reviewBeforeAttach = $review } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $keyPath -Encoding UTF8
    [pscustomobject]@{
        TimelinePath       = $OutputPath
        KeyFramesPath      = $keyPath
        KeyFrames          = $keys
        ReviewFrames       = $review
        Lines              = $body.Count
        TranscriptSegments = $segments.Count
        Uncaptioned        = $uncaptioned.Count
    }
}

function Start-OllamaWarmup {
    <#
    .SYNOPSIS
        Loads the vision model and its image encoder in the background while frames are being extracted.
    .PARAMETER OllamaUrl
        Local Ollama base URL (check it with Assert-LocalOllama first).
    .PARAMETER Model
        Vision model.
    .PARAMETER Width
        Width of the blank warm-up image (match the frames).
    .PARAMETER Height
        Height of the blank warm-up image.
    .EXAMPLE
        $job = Start-OllamaWarmup -OllamaUrl 'http://localhost:11434' -Model 'qwen3-vl:8b-instruct'
    .OUTPUTS
        A thread job; Receive-Job returns the warm-up time in seconds.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$OllamaUrl,
        [Parameter(Mandatory)][string]$Model,
        [int]$Width = 1920,
        [int]$Height = 1080
    )
    $img = Join-Path ([System.IO.Path]::GetTempPath()) "ollama-warmup-${Width}x$Height.png"
    if (-not (Test-Path -LiteralPath $img)) {
        Invoke-NativeTool -FilePath 'ffmpeg' -ArgumentList @('-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', "color=c=gray:s=${Width}x$Height", '-frames:v', '1', $img) | Out-Null
    }
    $def = ${function:Invoke-OllamaVisionRequest}.ToString()
    Start-ThreadJob -ArgumentList $def, $OllamaUrl, $Model, $img -ScriptBlock {
        param($def, $url, $model, $img)
        ${function:Invoke-OllamaVisionRequest} = [scriptblock]::Create($def)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Invoke-OllamaVisionRequest -OllamaUrl $url -Model $model -Prompt 'Reply OK.' -ImagePath $img -NumPredict 2 -TimeoutSec 300 | Out-Null
        [math]::Round($sw.Elapsed.TotalSeconds, 1)
    }
}

function Stop-OllamaModel {
    <#
    .SYNOPSIS
        Unloads a model from the local Ollama server, freeing its VRAM and system RAM.
    .DESCRIPTION
        While a vision model is loaded, llama-server holds system RAM besides its VRAM (about 12 GB committed and 2.5
        to 5.6 GB in use for qwen3-vl:8b-instruct, growing with the number of images; use_mmap does not change it).
        Unloading ends the llama-server process and frees both.
    .PARAMETER OllamaUrl
        Local Ollama base URL.
    .PARAMETER Model
        Model to unload.
    .EXAMPLE
        Stop-OllamaModel -OllamaUrl 'http://localhost:11434' -Model 'qwen3-vl:8b-instruct'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$OllamaUrl,
        [Parameter(Mandatory)][string]$Model
    )
    try {
        Invoke-RestMethod -Uri "$($OllamaUrl.TrimEnd('/'))/api/generate" -Method Post -Body (@{ model = $Model; keep_alive = 0 } | ConvertTo-Json) -ContentType 'application/json' -TimeoutSec 30 | Out-Null
        Write-Verbose "Unloaded $Model"
    } catch {
        Write-Verbose "Could not unload $($Model): $($_.Exception.Message)"
    }
}

function Invoke-CallScreenAnalysis {
    <#
    .SYNOPSIS
        Runs the screen-recording pipeline: frames, local captions, call alignment and the merged timeline.
    .DESCRIPTION
        1. Get-ScreenFrames extracts per-monitor frames (the model warms up in the background meanwhile).
        2. Invoke-FrameCaption describes them with the local Ollama vision model.
        3. The screen recording is placed on the call timeline: -OffsetSeconds when given (0 = already in sync),
           otherwise from the call window (-AnsweredAt, or -TicketCreatedAt with -AudioPath/-AudioDuration) and the
           recording's file times. With neither, the timeline is video-only.
        4. Merge-CallTimeline writes timeline.txt and key-frames.json.
        Output goes to <TranscriberPath>\To Transcribe\Screen\<job name>\ (gitignored). Frames never leave this machine.
    .PARAMETER VideoPath
        Screen recording (ScreenConnect .avi or OBS .mp4).
    .PARAMETER TranscriptPath
        Timed transcript (.srt, or transcribe_cli.py --timestamps start output). Optional.
    .PARAMETER JobName
        Output folder name; default the video name.
    .PARAMETER OffsetSeconds
        Seconds to add to screen time to get call time; overrides the computed offset.
    .PARAMETER TicketCreatedAt
        HappyFox ticket created_at (UTC); with the audio duration gives the call answer time.
    .PARAMETER AnsweredAt
        Exact 3CX answered time (UTC unless an offset is given).
    .PARAMETER AudioPath
        Call recording, for its duration.
    .PARAMETER AudioDuration
        Call recording length in seconds.
    .PARAMETER ScreenStartTime
        Screen recording start when the file times are wrong.
    .PARAMETER DefaultSpeaker
        Name for transcript lines without a speaker label.
    .PARAMETER Model
        Local vision model.
    .PARAMETER OllamaUrl
        Local Ollama URL.
    .PARAMETER MaxFrames
        Frame budget (about 3.2 s each with the 8B model). 0 = scale with the recording length; see Get-ScreenFrames.
    .PARAMETER SceneThreshold
        See Get-ScreenFrames.
    .PARAMETER FallbackSeconds
        See Get-ScreenFrames.
    .PARAMETER ScreenCount
        See Get-ScreenFrames.
    .PARAMETER ScreenRect
        See Get-ScreenFrames.
    .PARAMETER NoRedact
        See Invoke-FrameCaption.
    .PARAMETER AttachRedacted
        See Invoke-FrameCaption.
    .PARAMETER IncludeSensitiveText
        See Merge-CallTimeline.
    .PARAMETER KeepModelLoaded
        Leave the vision model loaded afterwards (faster back-to-back runs). By default it is unloaded at the end,
        which frees about 9 GB of VRAM and the system RAM llama-server holds (several GB).
    .PARAMETER TranscriberPath
        Whisper Transcriber folder.
    .EXAMPLE
        . .\tools\Invoke-CallScreenAnalysis.ps1
        Invoke-CallScreenAnalysis -VideoPath 'C:\...\Training Session.mp4' -TranscriptPath 'C:\...\Training Session.srt' -OffsetSeconds 0
    .EXAMPLE
        Invoke-CallScreenAnalysis -VideoPath $avi -TranscriptPath $txt -TicketCreatedAt '2026-12-11 18:18:38' -AudioPath $wav
    .OUTPUTS
        PSCustomObject with the output paths, KeyFrames, ReviewFrames, alignment and summary stats.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VideoPath,
        [string]$TranscriptPath = '',
        [string]$JobName = '',
        [Nullable[double]]$OffsetSeconds = $null,
        $TicketCreatedAt = $null,
        $AnsweredAt = $null,
        [string]$AudioPath = '',
        [double]$AudioDuration = 0,
        [Nullable[DateTimeOffset]]$ScreenStartTime = $null,
        [string]$DefaultSpeaker = '',
        [string]$Model = 'qwen3-vl:8b-instruct',
        [string]$OllamaUrl = 'http://localhost:11434',
        [int]$MaxFrames = 0,
        [double]$SceneThreshold = 0.03,
        [double]$FallbackSeconds = 15,
        [int]$ScreenCount = 0,
        [string[]]$ScreenRect = @(),
        [switch]$NoRedact,
        [switch]$AttachRedacted,
        [switch]$IncludeSensitiveText,
        [switch]$KeepModelLoaded,
        [string]$TranscriberPath = 'C:\Ai\Whisper Transcriber'
    )
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $video = Confirm-LocalFile -Path $VideoPath
    if ($TranscriptPath -and -not (Test-Path -LiteralPath $TranscriptPath)) { throw "Transcript not found: $TranscriptPath" }
    # Check the transcript and call details before minutes of extraction and captioning.
    if ($TranscriptPath) { ConvertFrom-TranscriptFile -Path $TranscriptPath | Out-Null }
    $callWindow = $null
    if ($null -ne $AnsweredAt -or $null -ne $TicketCreatedAt) {
        $callWindow = Get-RecordingTimeWindow -TicketCreatedAt $TicketCreatedAt -AnsweredAt $AnsweredAt -AudioDuration $AudioDuration -AudioPath $AudioPath
    }
    if (-not $JobName) { $JobName = $video.BaseName }
    $folder = Join-Path $TranscriberPath ('To Transcribe\Screen\' + (Get-SafeJobName -Name $JobName))

    Assert-LocalOllama -OllamaUrl $OllamaUrl -Model $Model | Out-Null
    $warm = Start-OllamaWarmup -OllamaUrl $OllamaUrl -Model $Model
    try {
        $frames = Get-ScreenFrames -Path $video.FullName -OutputFolder $folder -MaxFrames $MaxFrames -SceneThreshold $SceneThreshold -FallbackSeconds $FallbackSeconds -ScreenCount $ScreenCount -ScreenRect $ScreenRect -StartTime $ScreenStartTime -TranscriberPath $TranscriberPath
        $warmSec = 0
        $tw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $warmSec = Receive-Job -Job $warm -Wait -AutoRemoveJob -ErrorAction Stop
        } catch {
            Write-Verbose "Model warm-up failed (captioning will load the model): $($_.Exception.Message)"
        }
        $waited = [math]::Round($tw.Elapsed.TotalSeconds, 1)
        Write-Verbose "Model warm-up took $warmSec s ($waited s after extraction finished)"

        $caption = Invoke-FrameCaption -ManifestPath $frames.ManifestPath -Model $Model -OllamaUrl $OllamaUrl -NoRedact:$NoRedact -AttachRedacted:$AttachRedacted
    } finally {
        if ($warm.State -eq 'Running') { Wait-Job -Job $warm -Timeout 300 | Out-Null }
        Remove-Job -Job $warm -Force -ErrorAction SilentlyContinue
        if (-not $KeepModelLoaded) { Stop-OllamaModel -OllamaUrl $OllamaUrl -Model $Model }
    }

    $manifest = Get-Content -LiteralPath $frames.ManifestPath -Raw | ConvertFrom-Json
    $screenWindow = [pscustomobject]@{ Start = (ConvertTo-DateTimeOffsetValue -Value $manifest.timeWindow.start); Duration = [double]$manifest.video.duration }
    $mode = 'video-only'
    $offset = 0.0
    if ($callWindow) {
        $offset = (Get-CallScreenOffset -ScreenWindow $screenWindow -CallWindow $callWindow).OffsetSeconds
        $mode = "call window ($($callWindow.Method))"
    }
    if ($null -ne $OffsetSeconds) {
        $offset = [double]$OffsetSeconds
        $mode = 'offset given'
    } elseif (-not $callWindow -and $TranscriptPath) {
        $mode = 'transcript, no call window (offset 0)'
    }
    $callDuration = if ($callWindow) { $callWindow.Duration } elseif ($AudioDuration -gt 0) { $AudioDuration } elseif ($AudioPath) { Get-MediaDuration -Path $AudioPath } else { 0 }
    $callStart = if ($callWindow) { $callWindow.Start } elseif ($TranscriptPath) { $screenWindow.Start.AddSeconds(-$offset) } else { $null }

    $merge = Merge-CallTimeline -ScreenLogPath $caption.ScreenLogPath -TranscriptPath $TranscriptPath -OffsetSeconds $offset -CallDuration $callDuration -CallStart $callStart -DefaultSpeaker $DefaultSpeaker -IncludeSensitiveText:$IncludeSensitiveText
    $sw.Stop()
    [pscustomobject]@{
        JobFolder     = $folder
        TimelinePath  = $merge.TimelinePath
        ManifestPath  = $frames.ManifestPath
        ScreenLogPath = $caption.ScreenLogPath
        KeyFramesPath = $merge.KeyFramesPath
        KeyFrames     = $merge.KeyFrames
        ReviewFrames  = $merge.ReviewFrames
        Alignment     = [pscustomobject]@{ Mode = $mode; OffsetSeconds = $offset; CallDuration = $callDuration; ScreenStart = $screenWindow.Start; CallStart = $callStart }
        Stats         = [pscustomobject][ordered]@{
            Candidates       = $frames.Candidates
            FramesSelected   = $frames.Selected.Count
            Captioned        = $caption.Stats.captioned
            Failed           = $caption.Stats.failed
            FlaggedSensitive = $caption.Stats.sensitive
            KeyFrames        = $merge.KeyFrames.Count
            Uncaptioned      = $merge.Uncaptioned
            TimelineLines    = $merge.Lines
            ExtractSeconds   = $frames.Seconds
            WarmupWaitSeconds = $waited
            CaptionSeconds   = $caption.Stats.seconds
            RunSeconds       = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        }
    }
}

#endregion Phase 4

#region Ticket workflow helpers

function Find-CallScreenRecording {
    <#
    .SYNOPSIS
        Finds the screen recordings that overlap a call.
    .DESCRIPTION
        Only files whose LastWriteTime (recording end) falls between the call start and -MaxRecordingHours after
        the call end are opened, so old OneDrive cloud-only captures are not downloaded. For those, the recording
        window (LastWriteTime minus duration, see Get-RecordingTimeWindow) is compared with the call window.
        Recordings whose name contains -ComputerName rank first, then by overlap.
    .PARAMETER CallWindow
        Output of Get-RecordingTimeWindow -TicketCreatedAt ... (Kind = Call).
    .PARAMETER Folder
        Capture folder; default <OneDrive for Business>\Documents\ScreenConnect\Captures.
    .PARAMETER ComputerName
        The contact's computer name(s), matched against the file name (ScreenConnect_<session>_<date>_<n>.avi).
    .PARAMETER MaxRecordingHours
        Longest recording expected; bounds how long after the call a recording may end.
    .PARAMETER Extension
        Video file types to consider.
    .EXAMPLE
        $call = Get-RecordingTimeWindow -TicketCreatedAt '2026-12-11 18:18:38' -AudioPath $wav
        Find-CallScreenRecording -CallWindow $call -ComputerName 'PC-01'
    .OUTPUTS
        PSCustomObject per overlapping recording: Path, Start, End, Duration, OverlapSeconds, OffsetSeconds,
        NameMatch; best first. Nothing when no recording overlaps.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$CallWindow,
        [string]$Folder = '',
        [string[]]$ComputerName = @(),
        [double]$MaxRecordingHours = 8,
        [string[]]$Extension = @('.avi', '.mp4', '.mkv')
    )
    if (-not $Folder) {
        $root = if ($env:OneDriveCommercial) { Join-Path $env:OneDriveCommercial 'Documents' } else { [Environment]::GetFolderPath('MyDocuments') }
        $Folder = Join-Path $root 'ScreenConnect\Captures'
    }
    if (-not (Test-Path -LiteralPath $Folder)) { throw "Capture folder not found: $Folder" }
    $from = $CallWindow.Start.UtcDateTime
    $to = $CallWindow.End.UtcDateTime.AddHours($MaxRecordingHours)
    $names = @($ComputerName | Where-Object { $_ } | ForEach-Object { $_.Trim() })
    $files = @(Get-ChildItem -LiteralPath $Folder -File | Where-Object {
            $Extension -contains $_.Extension.ToLowerInvariant() -and $_.LastWriteTimeUtc -ge $from -and $_.LastWriteTimeUtc -le $to
        })
    Write-Verbose "$($files.Count) capture(s) end between the call start and $MaxRecordingHours h after the call"
    $hits = foreach ($f in $files) {
        try {
            $w = Get-RecordingTimeWindow -Path $f.FullName
        } catch {
            Write-Verbose "Skipping $($f.Name): $($_.Exception.Message)"
            continue
        }
        $start = if ($w.Start -gt $CallWindow.Start) { $w.Start } else { $CallWindow.Start }
        $end = if ($w.End -lt $CallWindow.End) { $w.End } else { $CallWindow.End }
        $overlap = ($end - $start).TotalSeconds
        if ($overlap -le 0) { continue }
        $match = [bool](@($names | Where-Object { $f.Name -like "*$_*" }).Count)
        [pscustomobject]@{
            Path           = $f.FullName
            Start          = $w.Start
            End            = $w.End
            Duration       = $w.Duration
            OverlapSeconds = [math]::Round($overlap, 1)
            OffsetSeconds  = [math]::Round(($w.Start - $CallWindow.Start).TotalSeconds, 1)
            NameMatch      = $match
        }
    }
    @($hits | Sort-Object -Property @{ Expression = 'NameMatch'; Descending = $true }, @{ Expression = 'OverlapSeconds'; Descending = $true })
}

function Invoke-TimedCallTranscription {
    <#
    .SYNOPSIS
        Downloads a 3CX recording and transcribes it with a start time on every line, for Merge-CallTimeline.
    .DESCRIPTION
        Same download, channel and naming rules as Invoke-CallTranscription (left channel = caller), but runs
        transcribe_cli.py with --timestamps start, so lines read '[hh:mm:ss]  Name: text'. Invoke-CallTranscription
        itself is left unchanged; its helpers Save-CallRecording and Get-TranscriberPython are reused.
    .PARAMETER RecordingUrl
        3CX recording link.
    .PARAMETER AudioPath
        An already downloaded recording instead of -RecordingUrl.
    .PARAMETER ContactName
        Contact's name for their channel.
    .PARAMETER Direction
        Inbound (contact called) or Outbound.
    .PARAMETER TechName
        Name for the tech's channel.
    .PARAMETER TicketNumber
        Used in the file names.
    .PARAMETER Hint
        Names and jargon for the transcriber.
    .PARAMETER SwapChannels
        Override for an unusual recording whose channels are reversed.
    .PARAMETER TranscriberPath
        Whisper Transcriber folder.
    .EXAMPLE
        Invoke-TimedCallTranscription -RecordingUrl $url -ContactName 'Pat Lee' -Direction Inbound -TicketNumber 22117 -Hint 'Example Co'
    .OUTPUTS
        PSCustomObject with AudioPath, TranscriptPath, AudioSeconds, Seconds and Transcript.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Url')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Url')][string]$RecordingUrl,
        [Parameter(Mandatory, ParameterSetName = 'File')][string]$AudioPath,
        [Parameter(Mandatory)][string]$ContactName,
        [ValidateSet('Inbound', 'Outbound')][string]$Direction = 'Inbound',
        [string]$TechName = 'Ryan',
        [string]$TicketNumber = '',
        [string]$Hint = '',
        [switch]$SwapChannels,
        [string]$TranscriberPath = 'C:\Ai\Whisper Transcriber'
    )
    if (-not (Get-Command Get-TranscriberPython -ErrorAction SilentlyContinue)) {
        . (Join-Path $TranscriberPath 'tools\Invoke-CallTranscription.ps1')
    }
    $cli = Join-Path $TranscriberPath 'transcribe_cli.py'
    if (-not (Test-Path -LiteralPath $cli)) { throw "transcribe_cli.py not found in $TranscriberPath" }
    $folder = Join-Path $TranscriberPath 'To Transcribe\3CX Calls'
    $stem = if ($TicketNumber) { "Ticket$($TicketNumber)_$(Get-Date -Format 'yyyyMMdd-HHmmss')" } else { "Call_$(Get-Date -Format 'yyyyMMdd-HHmmss')" }
    if ($PSCmdlet.ParameterSetName -eq 'Url') {
        $AudioPath = Join-Path $folder "$stem.wav"
        Save-CallRecording -RecordingUrl $RecordingUrl -Destination $AudioPath | Out-Null
    } else {
        $AudioPath = (Resolve-Path -LiteralPath $AudioPath).Path
        $folder = Split-Path $AudioPath -Parent
        $stem = [IO.Path]::GetFileNameWithoutExtension($AudioPath)
    }
    $txt = Join-Path $folder "$stem.timed.txt"

    $callerLeft = ($Direction -eq 'Inbound')
    if ($SwapChannels) { $callerLeft = -not $callerLeft }
    if ($callerLeft) { $left = $ContactName; $right = $TechName } else { $left = $TechName; $right = $ContactName }
    Write-Verbose "Channels: left=$left right=$right"

    $py = @(Get-TranscriberPython -TranscriberPath $TranscriberPath)
    $pyArgs = @()
    if ($py.Count -gt 1) { $pyArgs += $py[1..($py.Count - 1)] }
    $pyArgs += @($cli, '--file', $AudioPath, '--left', $left, '--right', $right, '--out', $txt, '--timestamps', 'start')
    if ($Hint) { $pyArgs += @('--hint', $Hint) }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Invoke-NativeTool -FilePath $py[0] -ArgumentList $pyArgs | Out-Null
    if (-not (Test-Path -LiteralPath $txt)) { throw "Transcription produced no file: $txt" }
    [pscustomobject]@{
        AudioPath      = $AudioPath
        TranscriptPath = $txt
        AudioSeconds   = Get-MediaDuration -Path $AudioPath
        Seconds        = [int]$sw.Elapsed.TotalSeconds
        Transcript     = (Get-Content -LiteralPath $txt -Raw -Encoding UTF8)
    }
}

function Copy-TicketScreenshot {
    <#
    .SYNOPSIS
        Copies chosen key frames into a ticket folder with readable names, ready to drag into the ticket.
    .DESCRIPTION
        Only frames listed in key-frames.json keyFrames can be copied. A frame from reviewBeforeAttach (a pixelated
        copy of a sensitive frame) is copied only with -IncludeReviewed, after a person has looked at it. Sensitive
        frames that were not redacted are never in either list, so they cannot be copied.
    .PARAMETER KeyFramesPath
        key-frames.json from Merge-CallTimeline.
    .PARAMETER Id
        Frame ids to copy, in the order they should appear.
    .PARAMETER Destination
        Folder; default <job folder>\ticket. Screenshots from an earlier copy (NN_*.png) are removed first; other
        files are left alone.
    .PARAMETER IncludeReviewed
        Allow ids from reviewBeforeAttach (their pixelated copy).
    .EXAMPLE
        Copy-TicketScreenshot -KeyFramesPath $r.KeyFramesPath -Id s1_00028, s1_00038
    .OUTPUTS
        PSCustomObject per copied file: Id, Path, CallTime, Title.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$KeyFramesPath,
        [Parameter(Mandatory)][string[]]$Id,
        [string]$Destination = '',
        [switch]$IncludeReviewed
    )
    $kf = Get-Content -LiteralPath $KeyFramesPath -Raw | ConvertFrom-Json
    if (-not $Destination) { $Destination = Join-Path (Split-Path (Resolve-Path -LiteralPath $KeyFramesPath).Path -Parent) 'ticket' }
    if (Test-Path -LiteralPath $Destination) {
        Get-ChildItem -LiteralPath $Destination -File -Filter '*.png' | Where-Object Name -match '^\d{2}_' | Remove-Item -Force  # only screenshots from an earlier copy
    } else {
        New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    }
    $n = 0
    foreach ($i in $Id) {
        $f = @($kf.keyFrames | Where-Object id -eq $i)[0]
        if (-not $f -and $IncludeReviewed) { $f = @($kf.reviewBeforeAttach | Where-Object id -eq $i)[0] }
        if (-not $f) { throw "Frame $i is not an attachable key frame$(if (-not $IncludeReviewed) { ' (use -IncludeReviewed for a checked pixelated copy)' })" }
        $n++
        $title = if ($f.window_title) { $f.window_title } else { $f.app }
        $safe = (($title -replace '[^A-Za-z0-9 ._-]', '') -replace '\s+', ' ').Trim()
        if ($safe.Length -gt 50) { $safe = $safe.Substring(0, 50).Trim() }
        $name = '{0:00}_{1}_{2}.png' -f $n, ($f.callTime -replace ':', '-'), $safe
        $dest = Join-Path $Destination $name
        Copy-Item -LiteralPath $f.file -Destination $dest
        [pscustomobject]@{ Id = $i; Path = $dest; CallTime = $f.callTime; Title = $title }
    }
}

#endregion Ticket workflow helpers
