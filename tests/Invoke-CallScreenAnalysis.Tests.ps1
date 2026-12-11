# Pester tests for tools\Invoke-CallScreenAnalysis.ps1.
# Written to run on the Pester 3.4 built into Windows as well as Pester 5: assertions throw instead of using Should.
# Run: Invoke-Pester .\tests\Invoke-CallScreenAnalysis.Tests.ps1
# Needs ffmpeg/ffprobe on PATH. Nothing here calls Ollama; caption tests feed canned model replies.

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "Assertion failed: $Message" }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ($Expected -ne $Actual) { throw "Assertion failed: $Message. Expected <$Expected>, got <$Actual>" }
}

function Assert-Near {
    param([double]$Expected, [double]$Actual, [double]$Tolerance, [string]$Message)
    if ([math]::Abs($Expected - $Actual) -gt $Tolerance) { throw "Assertion failed: $Message. Expected $Expected +/- $Tolerance, got $Actual" }
}

Describe 'Get-ScreenLayout' {
    BeforeAll { . (Join-Path $PSScriptRoot '..\tools\Invoke-CallScreenAnalysis.ps1') }

    It 'infers two screens from 3840x1080' {
        $s = @(Get-ScreenLayout -Width 3840 -Height 1080)
        Assert-Equal 2 $s.Count 'screen count'
        Assert-Equal 1920 $s[1].X 'second screen offset'
        Assert-Equal 2 $s[1].Index 'second screen index is 1-based'
    }
    It 'keeps 1920x1080, 3840x2160 and a 2560x1080 ultrawide as one screen' {
        Assert-Equal 1 @(Get-ScreenLayout -Width 1920 -Height 1080).Count '1080p'
        Assert-Equal 1 @(Get-ScreenLayout -Width 3840 -Height 2160).Count '4K'
        Assert-Equal 1 @(Get-ScreenLayout -Width 2560 -Height 1080).Count 'ultrawide'
    }
    It 'infers three 16:10 screens from 5760x1200' {
        Assert-Equal 3 @(Get-ScreenLayout -Width 5760 -Height 1200).Count '3 x 1920x1200'
    }
    It 'honours explicit rectangles and rejects ones outside the frame' {
        $s = @(Get-ScreenLayout -Width 4480 -Height 1440 -ScreenRect '2560x1440+0+0', '1920x1080+2560+360')
        Assert-Equal 1080 $s[1].Height 'second rect height'
        $threw = $false
        try { Get-ScreenLayout -Width 1920 -Height 1080 -ScreenRect '1920x1080+100+0' | Out-Null } catch { $threw = $true }
        Assert-True $threw 'out-of-frame rect throws'
    }
}

Describe 'ConvertFrom-FfmpegMetadataLog' {
    BeforeAll { . (Join-Path $PSScriptRoot '..\tools\Invoke-CallScreenAnalysis.ps1') }

    It 'parses frame times and scene scores' {
        $p = Join-Path $TestDrive 'meta.txt'
        "frame:0    pts:1      pts_time:0.5`nframe:1    pts:9      pts_time:4.5`nlavfi.scene_score=0.123400`n" | Set-Content -LiteralPath $p
        $m = @(ConvertFrom-FfmpegMetadataLog -Path $p)
        Assert-Equal 2 $m.Count 'records'
        Assert-Near 4.5 $m[1].Seconds 0.001 'seconds'
        Assert-Near 0.1234 $m[1].SceneScore 0.0001 'score'
        Assert-True ([double]::IsNaN($m[0].SceneScore)) 'missing score is NaN'
    }
}

Describe 'Get-ScreenFrames on a synthetic dual-monitor clip' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\tools\Invoke-CallScreenAnalysis.ps1')
        # 20 s, 4 fps, 3840x1080 msvideo1 like ScreenConnect. Screen 1 gets a red box at 5 s, screen 2 a blue box at 12 s.
        $script:clip = Join-Path $TestDrive 'synthetic_dual.avi'
        $vf = "drawbox=x=100:y=100:w=600:h=400:color=red:t=fill:enable='gte(t,5)',drawbox=x=2100:y=200:w=600:h=400:color=blue:t=fill:enable='gte(t,12)'"
        & ffmpeg -hide_banner -loglevel error -y -f lavfi -i 'color=c=gray:s=3840x1080:r=4:d=20' -vf $vf -c:v msvideo1 -pix_fmt rgb555le $script:clip
        $script:end = [datetime]'2026-12-11T10:00:20'
        (Get-Item -LiteralPath $script:clip).LastWriteTime = $script:end
        $script:out = Join-Path $TestDrive 'job'
        $script:r = Get-ScreenFrames -Path $script:clip -OutputFolder $script:out -CaptionMaxWidth 960
    }

    It 'splits into two screens and keeps only frames where that screen changed' {
        Assert-Equal 2 $script:r.Screens.Count 'screens'
        $s1 = @($script:r.Frames | Where-Object screen -eq 1)
        $s2 = @($script:r.Frames | Where-Object screen -eq 2)
        Assert-Equal 2 $s1.Count 'screen 1 frames (first + red box)'
        Assert-Equal 2 $s2.Count 'screen 2 frames (first + blue box)'
    }
    It 'timestamps the change frames at the change time' {
        $red = $script:r.Frames | Where-Object { $_.screen -eq 1 -and $_.reason -eq 'scene' }
        $blue = $script:r.Frames | Where-Object { $_.screen -eq 2 -and $_.reason -eq 'scene' }
        Assert-Near 5 $red.seconds 0.5 'red box time'
        Assert-Near 12 $blue.seconds 0.5 'blue box time'
    }
    It 'computes absolute time as LastWriteTime minus duration plus offset' {
        $blue = $script:r.Frames | Where-Object { $_.screen -eq 2 -and $_.reason -eq 'scene' }
        $abs = [DateTimeOffset]::Parse($blue.time)
        $expected = ([DateTimeOffset]$script:end).AddSeconds(-20 + $blue.seconds)
        Assert-Near 0 ($abs - $expected).TotalSeconds 0.01 'absolute time'
    }
    It 'writes full-resolution crops and downscaled caption copies' {
        $f = $script:r.Frames[0]
        $full = Get-VideoInfo -Path (Join-Path $script:out $f.file)
        $cap = Get-VideoInfo -Path (Join-Path $script:out $f.captionFile)
        Assert-Equal 1920 $full.Width 'full width'
        Assert-Equal 960 $cap.Width 'caption width'
    }
    It 'writes a manifest that matches the frame files' {
        $m = Get-Content -LiteralPath $script:r.ManifestPath -Raw | ConvertFrom-Json
        Assert-Equal 4 @($m.frames).Count 'manifest frames'
        Assert-Equal 'LastWriteTime - duration' $m.timeWindow.method 'time method'
        foreach ($f in $m.frames) { Assert-True (Test-Path -LiteralPath (Join-Path $script:out $f.file)) "file $($f.file) exists" }
    }
    It 'selects MaxFrames for captioning, keeps the first frame of every screen, and leaves the rest on disk' {
        $r2 = Get-ScreenFrames -Path $script:clip -OutputFolder (Join-Path $TestDrive 'job2') -MaxFrames 3
        Assert-Equal 3 $r2.Selected.Count 'selected'
        Assert-Equal 2 @($r2.Selected | Where-Object reason -eq 'first').Count 'first frames selected'
        Assert-Equal 4 @(Get-ChildItem -LiteralPath (Join-Path $TestDrive 'job2\frames')).Count 'unselected frame kept on disk'
        $m = Get-Content -LiteralPath $r2.ManifestPath -Raw | ConvertFrom-Json
        Assert-Equal 1 @($m.frames | Where-Object { $_.selected -eq $false }).Count 'manifest marks the unselected frame'
    }
}

Describe 'Get-ScreenFrames drops blank frames' {
    BeforeAll { . (Join-Path $PSScriptRoot '..\tools\Invoke-CallScreenAnalysis.ps1') }

    It 'drops a black frame but keeps the frames around it' {
        # 1920x1080 gray clip that goes black (with a thin taskbar, like a blanked ScreenConnect screen) from 4 s to 8 s.
        $clip = Join-Path $TestDrive 'blank.avi'
        $vf = "drawbox=x=0:y=0:w=1920:h=1032:color=black:t=fill:enable='between(t,4,8)'"
        & ffmpeg -hide_banner -loglevel error -y -f lavfi -i 'color=c=gray:s=1920x1080:r=4:d=12' -vf $vf -c:v msvideo1 -pix_fmt rgb555le $clip
        $r = Get-ScreenFrames -Path $clip -OutputFolder (Join-Path $TestDrive 'blankjob') -CaptionMaxWidth 0
        $m = Get-Content -LiteralPath $r.ManifestPath -Raw | ConvertFrom-Json
        Assert-Equal 1 $m.stats.blackDropped 'black frames dropped'
        Assert-True (@($r.Frames | Where-Object { $_.seconds -ge 4 -and $_.seconds -lt 8 }).Count -eq 0) 'no frame inside the blank stretch'
        Assert-True (@($r.Frames | Where-Object { $_.seconds -ge 8 }).Count -ge 1) 'frame after the screen returns'
    }
}

Describe 'Phase 2 time windows with a real call' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\tools\Invoke-CallScreenAnalysis.ps1')
        # Inbound call answered 2026-12-11 10:52:52.7 MST, ended 11:18:38.0 MST, HappyFox ticket created 18:18:38 UTC,
        # recording 1545.3 s.
        $script:mst = [TimeSpan]::FromHours(-7)
        $script:answered = [DateTimeOffset]::new(2026, 12, 11, 10, 52, 52, 700, $script:mst)
        $script:ended = [DateTimeOffset]::new(2026, 12, 11, 11, 18, 38, 0, $script:mst)
        $script:call = Get-RecordingTimeWindow -TicketCreatedAt '2026-12-11 18:18:38' -AudioDuration 1545.3
    }

    It 'derives the answer time from ticket created_at (UTC) minus the audio duration' {
        Assert-Near 0 ($script:call.Start - $script:answered).TotalSeconds 0.001 'answer time'
        Assert-Near 0 ($script:call.End - $script:ended).TotalSeconds 0.001 'call end'
        Assert-Equal 'ticket created_at - audio duration' $script:call.Method 'method'
    }
    It 'prefers an exact 3CX answered_at' {
        $c = Get-RecordingTimeWindow -AnsweredAt '2026-12-11 17:52:52.7' -TicketCreatedAt '2026-12-11 18:18:38' -AudioDuration 1545.3
        Assert-Equal '3CX answered_at' $c.Method 'method'
        Assert-Near 0 ($c.Start - $script:answered).TotalSeconds 0.001 'answered_at taken as UTC'
        $c2 = Get-RecordingTimeWindow -AnsweredAt '2026-12-11T10:52:53.2-07:00' -AudioDuration 1545.3
        Assert-Near 0.5 ($c2.Start - $script:answered).TotalSeconds 0.001 'explicit offset kept'
    }
    It 'reads the audio duration from the file when not given' {
        $wav = Join-Path $TestDrive 'call.wav'
        & ffmpeg -hide_banner -loglevel error -y -f lavfi -i 'anullsrc=r=8000:cl=stereo' -t 12.5 $wav
        $c = Get-RecordingTimeWindow -TicketCreatedAt '2026-12-11 18:18:38' -AudioPath $wav
        Assert-Near 12.5 $c.Duration 0.05 'duration from ffprobe'
    }
    It 'throws without enough call information' {
        $threw = $false
        try { Get-RecordingTimeWindow -TicketCreatedAt '2026-12-11 18:18:38' | Out-Null } catch { $threw = $true }
        Assert-True $threw 'created_at alone is not enough'
    }
    It 'computes the offset for a screen recording that started after the call was answered' {
        $screen = [pscustomobject]@{ Start = [DateTimeOffset]::new(2026, 12, 11, 10, 55, 0, 0, $script:mst); Duration = 1200 }
        $o = Get-CallScreenOffset -ScreenWindow $screen -CallWindow $script:call
        Assert-Near 127.3 $o.OffsetSeconds 0.001 'offset'
        Assert-Near 1200 $o.OverlapSeconds 0.001 'overlap'
        $p = Get-CallTimelinePosition -Seconds 60 -OffsetSeconds $o.OffsetSeconds -CallDuration $o.CallDuration
        Assert-Near 187.3 $p.CallSeconds 0.001 'call seconds'
        Assert-Equal 'during' $p.Phase 'phase'
    }
    It 'labels frames before and after the call' {
        $screen = [pscustomobject]@{ Start = [DateTimeOffset]::new(2026, 12, 11, 10, 50, 0, 0, $script:mst); Duration = 2000 }
        $o = Get-CallScreenOffset -ScreenWindow $screen -CallWindow $script:call
        Assert-Near -172.7 $o.OffsetSeconds 0.001 'negative offset'
        Assert-Equal 'before' (Get-CallTimelinePosition -Seconds 30 -OffsetSeconds $o.OffsetSeconds -CallDuration $o.CallDuration).Phase 'before'
        Assert-Equal 'during' (Get-CallTimelinePosition -Seconds 172.7 -OffsetSeconds $o.OffsetSeconds -CallDuration $o.CallDuration).Phase 'at answer'
        Assert-Equal 'after' (Get-CallTimelinePosition -Seconds 1800 -OffsetSeconds $o.OffsetSeconds -CallDuration $o.CallDuration).Phase 'after'
        Assert-Near 1827.3 $o.ScreenEndsAt 0.001 'screen end on call timeline'
        Assert-Near 1545.3 $o.OverlapSeconds 0.001 'overlap is the whole call'
    }
}

Describe 'ConvertFrom-CaptionJson' {
    BeforeAll { . (Join-Path $PSScriptRoot '..\tools\Invoke-CallScreenAnalysis.ps1') }

    It 'parses a valid reply' {
        $t = '{"app":"Adobe Acrobat","window_title":"Advanced Print Setup","visible_text":"Print As Image | checked","what_changed":"Advanced print dialog open","sensitive":{"flag":false,"reason":"","boxes":[]},"key_frame":true}'
        $p = ConvertFrom-CaptionJson -Text $t
        Assert-Equal 'ok' $p.Status 'status'
        Assert-Equal 'Advanced Print Setup' $p.Caption.window_title 'title'
        Assert-True $p.Caption.key_frame 'key frame'
        Assert-True (-not $p.Caption.sensitive.flag) 'not sensitive'
    }
    It 'strips code fences and chatter and coerces types' {
        $t = "Here you go:`n``````json`n{`"app`":`"Outlook`",`"window_title`":`"Inbox`",`"visible_text`":[`"Error 0x800CCC0E`",`"Send/Receive`"],`"what_changed`":`"x`",`"sensitive`":`"true`",`"key_frame`":`"yes`"}`n```````n"
        $p = ConvertFrom-CaptionJson -Text $t
        Assert-Equal 'ok' $p.Status 'status'
        Assert-Equal 'Error 0x800CCC0E | Send/Receive' $p.Caption.visible_text 'list joined'
        Assert-True $p.Caption.sensitive.flag 'string bool for sensitive'
        Assert-True $p.Caption.key_frame 'string bool for key frame'
    }
    It 'marks valid JSON with missing keys as partial and fills defaults' {
        $p = ConvertFrom-CaptionJson -Text '{"app":"Teams","visible_text":"Meeting ended"}'
        Assert-Equal 'partial' $p.Status 'status'
        Assert-True ($p.Missing -contains 'sensitive') 'sensitive reported missing'
        Assert-Equal '' $p.Caption.window_title 'default title'
        Assert-True (-not $p.Caption.key_frame) 'default key frame false'
    }
    It 'reports truncated, empty and non-JSON replies as invalid without throwing' {
        Assert-Equal 'invalid' (ConvertFrom-CaptionJson -Text '{"app":"Outlook","window_title":"Inb').Status 'truncated'
        Assert-Equal 'invalid' (ConvertFrom-CaptionJson -Text '').Status 'empty'
        Assert-Equal 'invalid' (ConvertFrom-CaptionJson -Text 'The screenshot shows Outlook.').Status 'prose'
        Assert-Equal 'invalid' (ConvertFrom-CaptionJson -Text '{"app": "x", }}').Status 'malformed'
    }
    It 'keeps only well-formed sensitive boxes' {
        $t = '{"app":"a","window_title":"","visible_text":"","what_changed":"","sensitive":{"flag":true,"reason":"password","boxes":[[100,200,400,260],[5,5,5,5],[0,0,2000,10],"x",[1,2,3]]},"key_frame":true}'
        $p = ConvertFrom-CaptionJson -Text $t
        Assert-Equal 1 @($p.Caption.sensitive.boxes).Count 'valid boxes'
        Assert-Equal 400 $p.Caption.sensitive.boxes[0][2] 'box kept intact'
    }
}

Describe 'Sensitive frames and key frames' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\tools\Invoke-CallScreenAnalysis.ps1')
        # A fake job with three frames; Invoke-OllamaVisionRequest and Assert-LocalOllama are replaced with canned replies.
        $script:job = Join-Path $TestDrive 'capjob'
        New-Item -ItemType Directory -Path (Join-Path $script:job 'frames') -Force | Out-Null
        $frames = @()
        foreach ($id in 'f_box', 'f_nobox', 'f_clean', 'f_bad') {
            & ffmpeg -hide_banner -loglevel error -y -f lavfi -i 'color=c=white:s=640x360' -frames:v 1 (Join-Path $script:job "frames\$id.png")
            $frames += [ordered]@{ id = $id; file = "frames\$id.png"; captionFile = "frames\$id.png"; screen = 1; seconds = 1; time = '2026-12-11T10:00:01-07:00' }
        }
        [ordered]@{ frames = $frames } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $script:job 'manifest.json')
        function Assert-LocalOllama { param($OllamaUrl, $Model) }
        $script:calls = @{}
        function Invoke-OllamaVisionRequest {
            param($OllamaUrl, $Model, $Prompt, $ImagePath, $SchemaJson, $NumPredict, $TimeoutSec, $KeepAlive)
            $id = [System.IO.Path]::GetFileNameWithoutExtension($ImagePath)
            $script:calls[$id] = 1 + [int]$script:calls[$id]
            $c = switch ($id) {
                'f_box' { '{"app":"Browser","window_title":"Sign in","visible_text":"Password","what_changed":"login","sensitive":{"flag":true,"reason":"password field","boxes":[[300,400,700,480]]},"key_frame":true}' }
                'f_nobox' { '{"app":"Word","window_title":"Client letter","visible_text":"","what_changed":"","sensitive":{"flag":true,"reason":"client document","boxes":[]},"key_frame":true}' }
                'f_clean' { '{"app":"Settings","window_title":"Printers","visible_text":"Default printer","what_changed":"","sensitive":{"flag":false,"reason":"","boxes":[]},"key_frame":true}' }
                'f_bad' { 'I cannot produce JSON for this image.' }
            }
            [pscustomobject]@{ Content = $c; Ms = 10; PromptTokens = 1; OutputTokens = 1; DoneReason = 'stop' }
        }
        $script:r = Invoke-FrameCaption -ManifestPath (Join-Path $script:job 'manifest.json')
        $script:e = @{}
        foreach ($x in $script:r.Entries) { $script:e[$x.id] = $x }
    }

    It 'never lists a sensitive frame without confident boxes as a key frame' {
        Assert-True $script:e['f_nobox'].doNotAttach 'do not attach'
        Assert-True (-not $script:e['f_nobox'].key_frame) 'not a key frame'
        Assert-Equal '' $script:e['f_nobox'].attachFile 'no attach file'
    }
    It 'withholds a sensitive frame with confident boxes and offers its redacted copy for review' {
        Assert-True (-not $script:e['f_box'].key_frame) 'not a key frame by default'
        Assert-True $script:e['f_box'].doNotAttach 'do not attach'
        Assert-True $script:e['f_box'].reviewBeforeAttach 'review flag'
        Assert-Equal 'redacted\f_box.png' $script:e['f_box'].redactedFile 'redacted copy recorded'
        Assert-True (Test-Path -LiteralPath (Join-Path $script:job 'redacted\f_box.png')) 'redacted file written'
    }
    It 'attaches only the redacted copy with -AttachRedacted' {
        $saved = $script:calls.Clone()
        $r2 = Invoke-FrameCaption -ManifestPath (Join-Path $script:job 'manifest.json') -AttachRedacted -LogName 'log2.json'
        $script:calls = $saved
        $box = $r2.Entries | Where-Object id -eq 'f_box'
        $nobox = $r2.Entries | Where-Object id -eq 'f_nobox'
        Assert-True $box.key_frame 'key frame via redacted copy'
        Assert-Equal 'redacted\f_box.png' $box.attachFile 'attach file is the redacted copy'
        Assert-True (-not $nobox.key_frame) 'no-box frame still withheld'
    }
    It 'keeps clean frames as key frames' {
        Assert-True $script:e['f_clean'].key_frame 'clean key frame'
        Assert-Equal 'frames\f_clean.png' $script:e['f_clean'].attachFile 'attach original'
    }
    It 'retries a bad reply once, then records the failure and carries on' {
        Assert-Equal 2 $script:calls['f_bad'] 'two attempts'
        Assert-Equal 1 $script:calls['f_clean'] 'good frame not retried'
        Assert-Equal 'failed' $script:e['f_bad'].status 'status'
        Assert-True ($script:e['f_bad'].raw -like 'I cannot*') 'raw reply kept'
        Assert-True (-not $script:e['f_bad'].key_frame) 'failed frame not a key frame'
        Assert-Equal 3 $script:r.Stats.captioned 'others captioned'
    }
    It 'treats boxes covering most of the screen as not confident' {
        Assert-True (-not (Test-ConfidentSensitiveBox -Boxes @(, @(0, 0, 1000, 900)))) 'huge box'
        Assert-True (Test-ConfidentSensitiveBox -Boxes @(, @(100, 100, 300, 200))) 'small box'
        Assert-True (-not (Test-ConfidentSensitiveBox -Boxes @())) 'no boxes'
    }
}

Describe 'ConvertFrom-TranscriptFile' {
    BeforeAll { . (Join-Path $PSScriptRoot '..\tools\Invoke-CallScreenAnalysis.ps1') }

    It 'reads SRT with and without speaker labels' {
        $p = Join-Path $TestDrive 't.srt'
        "1`r`n00:02:36,250 --> 00:02:39,000`r`nRyan: Let me go into advanced.`r`n`r`n2`r`n00:02:40,000 --> 00:02:42,500`r`n Okay, that worked.`r`n" | Set-Content -LiteralPath $p
        $s = @(ConvertFrom-TranscriptFile -Path $p -DefaultSpeaker 'Tech')
        Assert-Equal 2 $s.Count 'segments'
        Assert-Near 156.25 $s[0].Seconds 0.001 'start'
        Assert-Equal 'Ryan' $s[0].Speaker 'labelled speaker'
        Assert-Equal 'Tech' $s[1].Speaker 'default speaker'
        Assert-Equal 'Okay, that worked.' $s[1].Text 'text'
    }
    It 'reads the transcriber text output with start timestamps' {
        $p = Join-Path $TestDrive 't.txt'
        "[00:00:05]  Chiara Williams: My printer is offline.`n[01:02:03]  Ryan: Restarting the spooler.`n" | Set-Content -LiteralPath $p
        $s = @(ConvertFrom-TranscriptFile -Path $p)
        Assert-Equal 'Chiara Williams' $s[0].Speaker 'speaker'
        Assert-Near 3723 $s[1].Seconds 0.001 'hours'
    }
    It 'refuses a transcript without timestamps' {
        $p = Join-Path $TestDrive 'plain.txt'
        "Ryan: Hello`nChiara: Hi`n" | Set-Content -LiteralPath $p
        $threw = $false
        try { ConvertFrom-TranscriptFile -Path $p | Out-Null } catch { $threw = $_.Exception.Message -like '*timestamps*' }
        Assert-True $threw 'helpful error'
    }
    It 'formats timeline times' {
        Assert-Equal '02:36' (Format-TimelineTime -Seconds 156.9) 'mm:ss'
        Assert-Equal '1:02:03' (Format-TimelineTime -Seconds 3723) 'h:mm:ss'
        Assert-Equal '-00:05' (Format-TimelineTime -Seconds -5.2) 'negative'
    }
}

Describe 'Merge-CallTimeline' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\tools\Invoke-CallScreenAnalysis.ps1')
        $script:dir = Join-Path $TestDrive 'merge'
        New-Item -ItemType Directory -Path $script:dir -Force | Out-Null
        $none = [ordered]@{ flag = $false; reason = ''; boxes = @() }
        $entry = {
            param($id, $sec, $app, $title, $text, $key, $sens, $reason)
            [ordered]@{ id = $id; file = "frames\$id.png"; screen = 1; seconds = $sec; time = '2026-12-11T10:55:00-07:00'; status = 'ok'; app = $app; window_title = $title
                visible_text = $text; what_changed = ''; sensitive = $(if ($sens) { [ordered]@{ flag = $true; reason = $reason; boxes = @() } } else { $none })
                key_frame = $key; doNotAttach = $sens; attachFile = $(if ($sens) { '' } else { "frames\$id.png" }); redactedFile = ''; reviewBeforeAttach = $false }
        }
        $entries = @(
            (& $entry 'a' 0 'Desktop' '' '' $false $false ''),
            (& $entry 'b' 30 'Adobe Acrobat' 'Advanced Print Setup' 'Print As Image | checked' $true $false ''),
            (& $entry 'c' 45 'Adobe Acrobat' 'Advanced Print Setup' 'Print As Image | checked' $false $false ''),
            (& $entry 'd' 60 'Browser' 'Sign in' 'Password: hunter2' $true $true 'password field')
        )
        [ordered]@{ model = 'test-model'; manifest = ''; entries = $entries } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $script:dir 'screen-log.json')
        $srt = Join-Path $script:dir 'call.srt'
        "1`n00:00:05,000 --> 00:00:07,000`nCaller: It will not print.`n`n2`n00:02:36,000 --> 00:02:38,000`nRyan: Let me go into advanced.`n" | Set-Content -LiteralPath $srt
        # Screen recording started 2 minutes after the call was answered.
        $script:m = Merge-CallTimeline -ScreenLogPath (Join-Path $script:dir 'screen-log.json') -TranscriptPath $srt -OffsetSeconds 120 -CallDuration 170
        $script:lines = @(Get-Content -LiteralPath $script:m.TimelinePath | Where-Object { $_ -like '`[*' })
    }

    It 'orders transcript and screen lines on the call timeline' {
        Assert-Equal '[00:05] Caller: It will not print.' $script:lines[0] 'first line'
        Assert-True ($script:lines[1] -like '`[02:00`] `[SCREEN 1`] Desktop*') 'screen frame at 0 s moved to 02:00'
        Assert-True ($script:lines[2] -like '`[02:30`] `[SCREEN 1`] Adobe Acrobat - Advanced Print Setup | "Print As Image | checked" `[KEY b`]') 'key frame line'
        Assert-Equal '[02:36] Ryan: Let me go into advanced.' $script:lines[3] 'transcript after screen'
    }
    It 'collapses a repeated identical screen' {
        Assert-True (@($script:lines | Where-Object { $_ -like '`[02:45`]*' }).Count -eq 0) 'duplicate at 02:45 removed'
    }
    It 'withholds the text of sensitive frames and labels frames after the call' {
        $d = $script:lines | Where-Object { $_ -like '`[03:00`]*' }
        Assert-True ($d -notlike '*hunter2*') 'password text withheld'
        Assert-True ($d -notlike '*Sign in*' -and $d -notlike '*password field*') 'title and reason withheld'
        Assert-True ($d -like '*Browser (sensitive content, details withheld) `[SENSITIVE; do not attach`]*') 'sensitive label'
        Assert-True ($d -like '*(after call)') 'after-call label'
    }
    It 'lists only attachable key frames in key-frames.json' {
        $k = Get-Content -LiteralPath $script:m.KeyFramesPath -Raw | ConvertFrom-Json
        Assert-Equal 1 @($k.keyFrames).Count 'key frames'
        Assert-Equal 'b' $k.keyFrames[0].id 'key frame id'
        Assert-Equal '02:30' $k.keyFrames[0].callTime 'call time'
    }
    It 'writes a video-only timeline without a transcript' {
        $v = Merge-CallTimeline -ScreenLogPath (Join-Path $script:dir 'screen-log.json') -OutputPath (Join-Path $script:dir 'video.txt')
        $txt = Get-Content -LiteralPath $v.TimelinePath -Raw
        Assert-True ($txt -like '*Video-only timeline*') 'header'
        Assert-True ($txt -like '*`[00:30`] `[SCREEN 1`] Adobe Acrobat*') 'screen time from video start'
    }
}

Describe 'Select-KeyFrame' {
    BeforeAll { . (Join-Path $PSScriptRoot '..\tools\Invoke-CallScreenAnalysis.ps1') }

    It 'drops loading screens and the recorder, collapses repeats of a window, and flags errors' {
        $mk = { param($id, $sec, $app, $title, $text) [pscustomobject]@{ id = $id; screen = 1; seconds = $sec; status = 'ok'; app = $app; window_title = $title; visible_text = $text; key_frame = $true; doNotAttach = $false; attachFile = "frames\$id.png" } }
        $e = @(
            (& $mk 'obs' 0 'OBS Studio' 'OBS 32.1.2 - Profile: Training' ''),
            (& $mk 'load' 5 'One moment please...' '' ''),
            (& $mk 'form1' 10 'Practice App' 'Intake (Details Pending)' 'Client'),
            (& $mk 'form2' 20 'Practice App' 'Intake (Details Pending)' 'Client | Office'),
            (& $mk 'err' 30 'Practice App' 'Conflicts Error' 'No criteria found for conflicts')
        )
        $k = @(Select-KeyFrame -Entries $e)
        Assert-Equal 'form2,err' (($k | ForEach-Object id) -join ',') 'kept frames'
        Assert-Equal 'error' ($k | Where-Object id -eq 'err').Priority 'error priority'
        Assert-Equal 'normal' ($k | Where-Object id -eq 'form2').Priority 'normal priority'
    }

    It 'represents each window once when the user switches back and forth, and caps the list with errors first' {
        $mk = { param($id, $sec, $title, $text) [pscustomobject]@{ id = $id; screen = 1; seconds = $sec; status = 'ok'; app = 'ProLaw'; window_title = $title; visible_text = $text; key_frame = $true; doNotAttach = $false; attachFile = "frames\$id.png" } }
        $e = @(
            (& $mk 'ev1' 10 'Events' 'grid'), (& $mk 'q1' 20 'Query' 'filter'), (& $mk 'ev2' 30 'Events' 'grid'),
            (& $mk 'q2' 40 'Query' 'filter'), (& $mk 'ev3' 50 'Events' "Cannot locate resource 'images'"),
            (& $mk 'ev4' 60 'Events' "Cannot locate resource 'images'"), (& $mk 'm1' 70 'Matter' 'docs')
        )
        Assert-Equal 'q2,ev3,m1' ((@(Select-KeyFrame -Entries $e) | ForEach-Object id) -join ',') 'one per window'
        Assert-Equal 'q2,ev3' ((@(Select-KeyFrame -Entries $e -MaxKeyFrames 2) | ForEach-Object id) -join ',') 'capped, error first'
    }
}

Describe 'Find-CallScreenRecording' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\tools\Invoke-CallScreenAnalysis.ps1')
        $script:cap = Join-Path $TestDrive 'Captures'
        New-Item -ItemType Directory -Path $script:cap -Force | Out-Null
        $src = Join-Path $TestDrive 'src.avi'
        & ffmpeg -v error -y -f lavfi -i 'color=c=gray:s=320x180:r=4:d=60' -c:v msvideo1 $src 2>$null
        # call 10:00:00-10:05:00; screen A 09:59:30-10:00:30 (other PC), B 10:03:00-10:04:00 (contact PC), C ended 09:50
        $mk = { param($name, $end) $p = Join-Path $script:cap $name; Copy-Item $src $p; (Get-Item $p).LastWriteTime = [datetime]$end; $p }
        & $mk 'ScreenConnect_OTHER-PC_2026-12-11_1.avi' '2026-12-11T10:00:30' | Out-Null
        & $mk 'ScreenConnect_PC-01_2026-12-11_1.avi' '2026-12-11T10:04:00' | Out-Null
        & $mk 'ScreenConnect_PC-01_2026-12-11_0.avi' '2026-12-11T09:50:00' | Out-Null
        $off = [DateTimeOffset]::new([datetime]'2026-12-11T10:00:00').Offset
        $script:call = [pscustomobject]@{ Kind = 'Call'; Start = [DateTimeOffset]::new([datetime]'2026-12-11T10:00:00', $off); End = [DateTimeOffset]::new([datetime]'2026-12-11T10:05:00', $off); Duration = 300 }
    }

    It 'returns only overlapping recordings, the contact computer first' {
        $r = @(Find-CallScreenRecording -CallWindow $script:call -Folder $script:cap -ComputerName 'PC-01')
        Assert-Equal 2 $r.Count 'overlapping recordings'
        Assert-True ($r[0].Path -like '*PC-01_2026-12-11_1.avi') 'contact PC first'
        Assert-Near 60 $r[0].OverlapSeconds 0.6 'overlap'
        Assert-Near 180 $r[0].OffsetSeconds 0.6 'screen starts 3 min into the call'
        Assert-Near 30 $r[1].OverlapSeconds 0.6 'other PC overlap'
    }

    It 'returns nothing when no recording overlaps the call' {
        $late = [pscustomobject]@{ Kind = 'Call'; Start = $script:call.Start.AddHours(-3); End = $script:call.Start.AddHours(-2.9); Duration = 360 }
        Assert-Equal 0 @(Find-CallScreenRecording -CallWindow $late -Folder $script:cap -MaxRecordingHours 1).Count 'no hits'
    }
}

Describe 'Copy-TicketScreenshot' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\tools\Invoke-CallScreenAnalysis.ps1')
        $job = Join-Path $TestDrive 'job'
        New-Item -ItemType Directory -Path (Join-Path $job 'frames'), (Join-Path $job 'redacted') -Force | Out-Null
        foreach ($f in 'frames\s1_00001.png', 'frames\s1_00002.png', 'redacted\s1_00003.png') { Set-Content -LiteralPath (Join-Path $job $f) -Value 'png' }
        $kf = [ordered]@{
            keyFrames          = @(
                [ordered]@{ id = 's1_00001'; callTime = '01:05'; app = 'ProLaw'; window_title = 'Events: Query?'; file = (Join-Path $job 'frames\s1_00001.png') },
                [ordered]@{ id = 's1_00002'; callTime = '02:38'; app = 'ProLaw'; window_title = ''; file = (Join-Path $job 'frames\s1_00002.png') }
            )
            reviewBeforeAttach = @([ordered]@{ id = 's1_00003'; callTime = '03:00'; app = 'Outlook'; window_title = 'Inbox'; file = (Join-Path $job 'redacted\s1_00003.png') })
        }
        $script:kfPath = Join-Path $job 'key-frames.json'
        $kf | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $script:kfPath
    }

    It 'copies key frames in the given order with readable names' {
        $r = @(Copy-TicketScreenshot -KeyFramesPath $script:kfPath -Id s1_00002, s1_00001)
        Assert-Equal '01_02-38_ProLaw.png' (Split-Path $r[0].Path -Leaf) 'first name'
        Assert-Equal '02_01-05_Events Query.png' (Split-Path $r[1].Path -Leaf) 'second name'
    }

    It 'refuses a review frame unless -IncludeReviewed, and any frame not in the lists' {
        $threw = $false
        try { Copy-TicketScreenshot -KeyFramesPath $script:kfPath -Id s1_00003 } catch { $threw = $true }
        Assert-True $threw 'review frame refused'
        $r = @(Copy-TicketScreenshot -KeyFramesPath $script:kfPath -Id s1_00003 -IncludeReviewed)
        Assert-Equal 1 $r.Count 'review frame copied when allowed'
        $threw = $false
        try { Copy-TicketScreenshot -KeyFramesPath $script:kfPath -Id s1_00099 -IncludeReviewed } catch { $threw = $true }
        Assert-True $threw 'unknown frame refused'
    }
}

Describe 'Review fixes' {
    BeforeAll { . (Join-Path $PSScriptRoot '..\tools\Invoke-CallScreenAnalysis.ps1') }

    It 'keeps fractional seconds of a time that ConvertFrom-Json turned into a DateTime' {
        $j = '{"t":"2026-12-11T13:12:11.5-07:00"}' | ConvertFrom-Json
        $v = ConvertTo-DateTimeOffsetValue -Value $j.t
        Assert-Equal ([DateTimeOffset]'2026-12-11T13:12:11.5-07:00').UtcTicks $v.UtcTicks 'same instant, sub-second kept'
    }

    It 'explains what is missing for a call window from -AnsweredAt alone' {
        $msg = ''
        try { Get-RecordingTimeWindow -AnsweredAt '2026-12-11 17:52:52' } catch { $msg = $_.Exception.Message }
        Assert-True ($msg -like '*needs its length*') "message: $msg"
    }

    It 'rejects an untimed transcript before any frame work starts' {
        $dir = Join-Path $TestDrive 'early'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $video = Join-Path $dir 'not-a-video.avi'
        Set-Content -LiteralPath $video -Value 'x'
        $txt = Join-Path $dir 'untimed.txt'
        Set-Content -LiteralPath $txt -Value "Ryan: IT, this is Ryan.`nContact: Hi."
        $msg = ''
        try { Invoke-CallScreenAnalysis -VideoPath $video -TranscriptPath $txt -OllamaUrl 'http://localhost:1' -TranscriberPath $dir } catch { $msg = $_.Exception.Message }
        Assert-True ($msg -like 'No timestamps found*') "message: $msg"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $dir 'To Transcribe'))) 'no job folder created'
    }

    It 'leaves other files in a given screenshot folder alone' {
        $job = Join-Path $TestDrive 'shots'
        New-Item -ItemType Directory -Path (Join-Path $job 'frames'), (Join-Path $job 'out') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $job 'frames\s1_00001.png') -Value 'png'
        Set-Content -LiteralPath (Join-Path $job 'out\keep-me.txt') -Value 'mine'
        Set-Content -LiteralPath (Join-Path $job 'out\07_old.png') -Value 'old'
        $kf = Join-Path $job 'key-frames.json'
        @{ keyFrames = @(@{ id = 's1_00001'; callTime = '00:10'; app = 'App'; window_title = 'Win'; file = (Join-Path $job 'frames\s1_00001.png') }); reviewBeforeAttach = @() } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $kf
        Copy-TicketScreenshot -KeyFramesPath $kf -Id s1_00001 -Destination (Join-Path $job 'out') | Out-Null
        Assert-True (Test-Path -LiteralPath (Join-Path $job 'out\keep-me.txt')) 'unrelated file kept'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $job 'out\07_old.png'))) 'old screenshot removed'
    }
}

Describe 'Key-frame list of a redacted sensitive frame' {
    BeforeAll { . (Join-Path $PSScriptRoot '..\tools\Invoke-CallScreenAnalysis.ps1') }

    It 'withholds its title and description in key-frames.json' {
        $dir = Join-Path $TestDrive 'kfsens'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $e = [ordered]@{ id = 'r'; file = 'frames\r.png'; screen = 1; seconds = 10; time = '2026-12-11T10:55:00-07:00'; status = 'ok'; app = 'Outlook'
            window_title = 'Re: Client Name subject'; visible_text = 'body'; what_changed = 'Email from Pat Lee'
            sensitive = [ordered]@{ flag = $true; reason = 'Pat Lee address'; boxes = @() }; key_frame = $true; doNotAttach = $false
            attachFile = 'redacted\r.png'; redactedFile = 'redacted\r.png'; reviewBeforeAttach = $false }
        [ordered]@{ model = 'm'; manifest = ''; entries = @($e) } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $dir 'screen-log.json')
        $m = Merge-CallTimeline -ScreenLogPath (Join-Path $dir 'screen-log.json')
        $raw = Get-Content -LiteralPath $m.KeyFramesPath -Raw
        Assert-Equal 1 @($m.KeyFrames).Count 'redacted frame is a key frame'
        Assert-True ($raw -notlike '*Pat Lee*' -and $raw -notlike '*Client Name*') 'no personal data in key-frames.json'
    }
}
