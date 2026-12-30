#Requires -Version 5.1
<#
.SYNOPSIS
  Windows UI Automation backend for WeCom (企业微信 / WXWork.exe) — v2.1.0
  Zero third-party dependencies: uses built-in .NET UIAutomationClient + WinForms.
  Supports: doctor, status, stop, read, send, send-file, watch, reply-and-watch, optional --webhook.
#>

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Net.Http

Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class Win32Helper {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint dwFlags, uint dx, uint dy, uint dwData, UIntPtr dwExtraInfo);
    [DllImport("user32.dll", SetLastError = true)] public static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    public const uint WM_KEYDOWN = 0x0100;
    public const uint WM_KEYUP   = 0x0101;
    public const int  VK_RETURN  = 0x0D;
    public const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
    public const uint MOUSEEVENTF_LEFTUP   = 0x0004;
    public static void LeftClick(int x, int y) {
        SetCursorPos(x, y);
        System.Threading.Thread.Sleep(30);
        mouse_event(MOUSEEVENTF_LEFTDOWN, 0, 0, 0, UIntPtr.Zero);
        System.Threading.Thread.Sleep(30);
        mouse_event(MOUSEEVENTF_LEFTUP, 0, 0, 0, UIntPtr.Zero);
    }
    public static void PostEnter(IntPtr hWnd) {
        PostMessage(hWnd, WM_KEYDOWN, (IntPtr)VK_RETURN, IntPtr.Zero);
        System.Threading.Thread.Sleep(25);
        PostMessage(hWnd, WM_KEYUP, (IntPtr)VK_RETURN, IntPtr.Zero);
    }
}
"@

$TOOL_VERSION = "2.2.0"
$ScriptArgs = @($args)
$cmd = if ($ScriptArgs.Length -gt 0) { [string]$ScriptArgs[0] } else { "doctor" }

function Get-ArgValue([string]$flag, [string]$defaultVal = "") {
    for ($i = 0; $i -lt $ScriptArgs.Length - 1; $i++) {
        if ($ScriptArgs[$i] -eq $flag) { return [string]$ScriptArgs[$i + 1] }
    }
    return $defaultVal
}

function Get-DefaultPidFile {
    $custom = Get-ArgValue "--pid-file" ""
    if ($custom) { return $custom }
    $baseDir = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
    return (Join-Path $baseDir ".wecom_watcher.pid")
}

function Write-JsonOut($obj) {
    $obj | ConvertTo-Json -Depth 10 -Compress:$false
}

# --- PID Lifecycle Management ---
function Test-PidAlive([int]$targetPid) {
    if ($targetPid -le 0) { return $false }
    return ($null -ne (Get-Process -Id $targetPid -ErrorAction SilentlyContinue))
}

function Read-PidInfo([string]$pidFile) {
    if (-not (Test-Path -LiteralPath $pidFile)) { return $null }
    try {
        return (Get-Content -LiteralPath $pidFile -Raw -Encoding UTF8 | ConvertFrom-Json)
    } catch { return $null }
}

function Stop-ExistingWatcher([string]$pidFile) {
    $info = Read-PidInfo $pidFile
    if (-not $info) {
        Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
        return [ordered]@{ ok = $true; stopped = $false; pid = $null; message = "No active watcher found." }
    }
    $oldPid = [int]$info.pid
    if ($oldPid -eq $PID -or -not (Test-PidAlive $oldPid)) {
        Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
        return [ordered]@{ ok = $true; stopped = $false; pid = $null; message = "Stale PID file cleaned up; no watcher was running." }
    }
    try {
        Stop-Process -Id $oldPid -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 120
    } catch {}
    Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
    return [ordered]@{ ok = $true; stopped = $true; pid = $oldPid; message = "Stopped watcher process $oldPid (group: $($info.group))." }
}

function Get-RuntimeRulesFile {
    $baseDir = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
    return (Join-Path $baseDir ".wecom_runtime_rules.json")
}

function Write-WatcherPid([string]$pidFile, $groups, $mentions, [string]$selfName, [string]$triggerMode, [bool]$dmRequireMentions, [string]$startedAt) {
    $gArr = [object[]]@($groups)
    $info = [ordered]@{
        pid = $PID
        group = if ($gArr.Count -gt 0) { [string]$gArr[0] } else { "" }
        groups = $gArr
        mentions = [object[]]@($mentions)
        selfName = $selfName
        triggerMode = $triggerMode
        dmRequireMentions = $dmRequireMentions
        startedAt = $startedAt
    }
    ($info | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath $pidFile -Encoding UTF8
}

function Register-WatcherPid([string]$pidFile, $groups, $mentions, [string]$selfName, [string]$triggerMode, [bool]$dmRequireMentions) {
    $null = Stop-ExistingWatcher $pidFile
    $startedAt = (Get-Date).ToString("o")
    Write-WatcherPid $pidFile $groups $mentions $selfName $triggerMode $dmRequireMentions $startedAt
    return $startedAt
}

function Clear-OwnPidFile([string]$pidFile) {
    $info = Read-PidInfo $pidFile
    if ($info -and ([int]$info.pid -eq $PID)) {
        Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
    }
}

# --- Optional Webhook HTTP Transport (100% Background, Zero GUI) ---
function Send-ViaWebhookText([string]$webhookUrl, [string]$text) {
    try {
        $payload = @{ msgtype = "text"; text = @{ content = $text } } | ConvertTo-Json -Depth 4 -Compress
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
        $resp = Invoke-RestMethod -Uri $webhookUrl -Method Post -Body $bytes -ContentType "application/json; charset=utf-8" -TimeoutSec 15
        if ($null -ne $resp.errcode -and [int]$resp.errcode -ne 0) {
            return [ordered]@{ ok = $false; method = $null; error = "Webhook API error: $($resp.errmsg)" }
        }
        return [ordered]@{ ok = $true; method = "webhook_http_text"; error = $null }
    } catch {
        return [ordered]@{ ok = $false; method = $null; error = "Webhook error: $($_.Exception.Message)" }
    }
}

function Send-ViaWebhookFile([string]$webhookUrl, [string]$filePath) {
    if (-not (Test-Path -LiteralPath $filePath)) {
        return [ordered]@{ ok = $false; method = $null; error = "File not found: $filePath" }
    }
    if ($webhookUrl -notmatch '[?&]key=([^&]+)') {
        return [ordered]@{ ok = $false; method = $null; error = "Could not extract 'key' from webhook URL" }
    }
    $key = $Matches[1]
    $uploadUrl = "https://qyapi.weixin.qq.com/cgi-bin/webhook/upload_media?key=$key&type=file"
    try {
        $fullPath = (Resolve-Path -LiteralPath $filePath).Path
        $fileName = [System.IO.Path]::GetFileName($fullPath)
        $client = New-Object System.Net.Http.HttpClient
        $content = New-Object System.Net.Http.MultipartFormDataContent
        $fileBytes = [System.IO.File]::ReadAllBytes($fullPath)
        $byteContent = New-Object System.Net.Http.ByteArrayContent(,$fileBytes)
        $byteContent.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse("application/octet-stream")
        $content.Add($byteContent, "media", $fileName)
        $uploadResp = $client.PostAsync($uploadUrl, $content).Result
        $uploadJson = $uploadResp.Content.ReadAsStringAsync().Result | ConvertFrom-Json
        $client.Dispose()
        if (-not $uploadJson.media_id) {
            return [ordered]@{ ok = $false; method = $null; error = "upload_media failed: $($uploadJson.errmsg)" }
        }
        $sendPayload = @{ msgtype = "file"; file = @{ media_id = $uploadJson.media_id } } | ConvertTo-Json -Depth 4 -Compress
        $sendBytes = [System.Text.Encoding]::UTF8.GetBytes($sendPayload)
        $sendResp = Invoke-RestMethod -Uri $webhookUrl -Method Post -Body $sendBytes -ContentType "application/json; charset=utf-8" -TimeoutSec 15
        if ($null -ne $sendResp.errcode -and [int]$sendResp.errcode -ne 0) {
            return [ordered]@{ ok = $false; method = $null; error = "Webhook file send failed: $($sendResp.errmsg)" }
        }
        return [ordered]@{ ok = $true; method = "webhook_http_file"; error = $null }
    } catch {
        return [ordered]@{ ok = $false; method = $null; error = "Webhook file error: $($_.Exception.Message)" }
    }
}

# --- Windows UIA Helpers ---
function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-WeComProcess {
    $procs = Get-Process -Name "WXWork" -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 }
    if (-not $procs) {
        $procs = Get-Process -Name "WXWork" -ErrorAction SilentlyContinue
    }
    return ($procs | Select-Object -First 1)
}

function Get-WeComMainWindow([System.Diagnostics.Process]$proc) {
    if (-not $proc) { return $null }
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $cond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty,
        [int]$proc.Id
    )
    $wins = $root.FindAll([System.Windows.Automation.TreeScope]::Children, $cond)
    if ($wins.Count -eq 0 -and $proc.MainWindowHandle -ne 0) {
        try { return [System.Windows.Automation.AutomationElement]::FromHandle($proc.MainWindowHandle) } catch { return $null }
    }
    $best = $null
    $bestArea = -1.0
    foreach ($w in $wins) {
        $name = $w.Current.Name
        if ($name -eq "企业微信" -or $name -like "*WeCom*") { return $w }
        $r = $w.Current.BoundingRectangle
        $area = if ([double]::IsInfinity($r.Width) -or [double]::IsInfinity($r.Height)) { 0 } else { $r.Width * $r.Height }
        if ($area -gt $bestArea) { $bestArea = $area; $best = $w }
    }
    return $best
}

function Get-ElementText([System.Windows.Automation.AutomationElement]$el) {
    if (-not $el) { return "" }
    try {
        $vp = $null
        if ($el.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$vp)) {
            $v = $vp.Current.Value
            if ($v) { return [string]$v }
        }
    } catch {}
    try {
        $tp = $null
        if ($el.TryGetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern, [ref]$tp)) {
            $t = $tp.DocumentRange.GetText(-1)
            if ($t) { return [string]$t }
        }
    } catch {}
    return [string]$el.Current.Name
}

function Find-ChatElements([System.Windows.Automation.AutomationElement]$win) {
    $result = [ordered]@{ found = $false; headerText = ""; messageList = $null; inputBox = $null; uiaNodeCount = 0 }
    if (-not $win) { return $result }

    $winRect = $win.Current.BoundingRectangle
    $all = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
    $result.uiaNodeCount = $all.Count

    $edits = @()
    $lists = @()
    $texts = @()

    for ($i = 0; $i -lt $all.Count; $i++) {
        $el = $all.Item($i)
        try {
            $ct = $el.Current.ControlType
            $rect = $el.Current.BoundingRectangle
            if ([double]::IsInfinity($rect.Width) -or $rect.Width -le 0 -or $rect.Height -le 0) { continue }

            if ($ct -eq [System.Windows.Automation.ControlType]::Edit -or $ct -eq [System.Windows.Automation.ControlType]::Document) {
                if ($rect.Width -gt 140 -and $rect.Height -gt 35 -and $el.Current.IsEnabled) {
                    $edits += [pscustomobject]@{ el = $el; rect = $rect }
                }
            } elseif ($ct -eq [System.Windows.Automation.ControlType]::List) {
                if ($rect.Width -gt 150 -and $rect.Height -gt 120) {
                    $lists += [pscustomobject]@{ el = $el; rect = $rect }
                }
            } elseif ($ct -eq [System.Windows.Automation.ControlType]::Text) {
                $nm = ([string]$el.Current.Name).Trim()
                if ($nm.Length -gt 0 -and $nm.Length -lt 80) {
                    $texts += [pscustomobject]@{ el = $el; name = $nm; rect = $rect }
                }
            }
        } catch {}
    }

    $inputEntry = $edits | Sort-Object { $_.rect.Y }, { $_.rect.Width * $_.rect.Height } -Descending | Select-Object -First 1
    if (-not $inputEntry) { return $result }
    $result.inputBox = $inputEntry.el
    $inputCenterX = $inputEntry.rect.X + ($inputEntry.rect.Width / 2.0)

    $msgListEntry = $lists | Where-Object {
        $cx = $_.rect.X + ($_.rect.Width / 2.0)
        ([Math]::Abs($cx - $inputCenterX) -lt [Math]::Max($inputEntry.rect.Width * 0.65, 180)) -and ($_.rect.Y -lt $inputEntry.rect.Y)
    } | Sort-Object { $_.rect.Width * $_.rect.Height } -Descending | Select-Object -First 1

    if ($msgListEntry) {
        $result.messageList = $msgListEntry.el
        $headerEntry = $texts | Where-Object {
            ($_.rect.X -ge $inputEntry.rect.X - 40) -and
            ($_.rect.X -le $inputEntry.rect.X + $inputEntry.rect.Width) -and
            ($_.rect.Y -lt $inputEntry.rect.Y) -and
            ($_.rect.Y -ge $winRect.Y)
        } | Sort-Object { $_.rect.Y }, { $_.rect.X } | Select-Object -First 1

        if ($headerEntry) {
            $hdr = $headerEntry.name -replace '\s*[\(（]\d+[\)）]\s*$', ''
            $result.headerText = $hdr.Trim()
        }
        $result.found = $true
    }
    return $result
}

function Find-LeftChatList([System.Windows.Automation.AutomationElement]$win) {
    if (-not $win) { return $null }
    $listCond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::List
    )
    $lists = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, $listCond)
    $leftMost = $null
    $minX = [double]::PositiveInfinity
    for ($i = 0; $i -lt $lists.Count; $i++) {
        $l = $lists.Item($i)
        try {
            $r = $l.Current.BoundingRectangle
            if (-not [double]::IsInfinity($r.Width) -and $r.Width -gt 120 -and $r.Height -gt 150 -and $r.X -lt $minX) {
                $minX = $r.X
                $leftMost = $l
            }
        } catch {}
    }
    return $leftMost
}

function Get-ChatListNames([System.Windows.Automation.AutomationElement]$win) {
    $names = @()
    $list = Find-LeftChatList $win
    if (-not $list) { return $names }
    $itemCond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::ListItem
    )
    $items = $list.FindAll([System.Windows.Automation.TreeScope]::Children, $itemCond)
    $seen = @{}
    for ($i = 0; $i -lt [Math]::Min($items.Count, 25); $i++) {
        $nm = ([string]$items.Item($i).Current.Name).Trim()
        if ($nm.Length -gt 0 -and $nm.Length -lt 50 -and -not $seen.ContainsKey($nm)) {
            $seen[$nm] = $true
            $names += $nm
        }
    }
    return $names
}

function Invoke-SwitchGroup([System.Diagnostics.Process]$proc, [string]$targetGroup) {
    $win = Get-WeComMainWindow $proc
    $list = Find-LeftChatList $win
    if (-not $list) {
        return [ordered]@{ ok = $false; activeGroup = $null; matchedRow = $null; error = "Could not locate WeCom chat list" }
    }
    $itemCond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::ListItem
    )
    $items = $list.FindAll([System.Windows.Automation.TreeScope]::Children, $itemCond)
    $exact = $null; $partial = $null
    for ($i = 0; $i -lt $items.Count; $i++) {
        $it = $items.Item($i)
        $nm = ([string]$it.Current.Name).Trim()
        if ($nm -eq $targetGroup) { $exact = $it; break }
        if (-not $partial -and $nm.ToLowerInvariant().Contains($targetGroup.ToLowerInvariant())) { $partial = $it }
    }
    $chosen = if ($exact) { $exact } else { $partial }
    if (-not $chosen) {
        return [ordered]@{ ok = $false; activeGroup = (Find-ChatElements $win).headerText; matchedRow = $null; error = "在左侧会话列表中未找到「$targetGroup」" }
    }
    $matchedName = ([string]$chosen.Current.Name).Trim()
    function Wait-Switched([int]$maxMs) {
        $steps = [Math]::Max(1, [int]($maxMs / 60))
        for ($s = 0; $s -lt $steps; $s++) {
            Start-Sleep -Milliseconds 60
            $e = Find-ChatElements $win
            if ($e.found -and $e.headerText -and ($e.headerText -eq $matchedName -or $e.headerText -eq $targetGroup -or $e.headerText.ToLowerInvariant().Contains($targetGroup.ToLowerInvariant()))) {
                return $e.headerText
            }
        }
        return $null
    }

    try {
        # Ensure visible via ScrollItemPattern if available
        $scrollP = $null
        if ($chosen.TryGetCurrentPattern([System.Windows.Automation.ScrollItemPattern]::Pattern, [ref]$scrollP)) {
            try { $scrollP.ScrollIntoView() } catch {}
        }

        # Tier 1: silent SelectionItemPattern.Select()
        $sp = $null
        if ($chosen.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$sp)) {
            try { $sp.Select() } catch {}
            $okHdr = Wait-Switched 360
            if ($okHdr) { return [ordered]@{ ok = $true; activeGroup = $okHdr; matchedRow = $matchedName; error = $null } }
        }

        # Tier 2: silent InvokePattern.Invoke()
        $ip = $null
        if ($chosen.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$ip)) {
            try { $ip.Invoke() } catch {}
            $okHdr = Wait-Switched 300
            if ($okHdr) { return [ordered]@{ ok = $true; activeGroup = $okHdr; matchedRow = $matchedName; error = $null } }
        }

        # Tier 3: brief foreground click fallback + restore previous window
        $prevHwnd = [Win32Helper]::GetForegroundWindow()
        $hwnd = [IntPtr]$win.Current.NativeWindowHandle
        if ([Win32Helper]::IsIconic($hwnd)) { [Win32Helper]::ShowWindow($hwnd, 9) | Out-Null }
        [Win32Helper]::SetForegroundWindow($hwnd) | Out-Null
        Start-Sleep -Milliseconds 140
        $r = $chosen.Current.BoundingRectangle
        if (-not [double]::IsInfinity($r.Width) -and $r.Width -gt 10 -and $r.Height -gt 10) {
            [Win32Helper]::LeftClick([int]($r.X + $r.Width / 2), [int]($r.Y + $r.Height / 2))
        }
        $okHdr = Wait-Switched 420
        if ($prevHwnd -ne [IntPtr]::Zero -and $prevHwnd -ne $hwnd) {
            Start-Sleep -Milliseconds 60
            [Win32Helper]::SetForegroundWindow($prevHwnd) | Out-Null
        }
        if ($okHdr) {
            return [ordered]@{ ok = $true; activeGroup = $okHdr; matchedRow = $matchedName; error = $null }
        }
        $els = Find-ChatElements $win
        return [ordered]@{ ok = $false; activeGroup = $els.headerText; matchedRow = $matchedName; error = "已定位到「$matchedName」但未能切换右侧聊天窗口" }
    } catch {
        return [ordered]@{ ok = $false; activeGroup = $null; matchedRow = $null; error = $_.Exception.Message }
    }
}

function Parse-Messages($msgList, [string]$chatName = "") {
    $msgs = @()
    if (-not $msgList) { return $msgs }

    $listRect = $msgList.Current.BoundingRectangle
    $itemCond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::ListItem
    )
    $items = $msgList.FindAll([System.Windows.Automation.TreeScope]::Children, $itemCond)

    $lastTs = ""
    for ($i = 0; $i -lt $items.Count; $i++) {
        $item = $items.Item($i)
        try {
            $desc = $item.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
            $sender = ""
            $textParts = @()
            $bubbleRect = $null

            for ($j = 0; $j -lt $desc.Count; $j++) {
                $c = $desc.Item($j)
                $ct = $c.Current.ControlType
                $nm = ([string]$c.Current.Name).Trim()
                if ($ct -eq [System.Windows.Automation.ControlType]::Button -and $nm.Length -gt 0 -and $nm -ne "更多") {
                    if (-not $sender) { $sender = $nm }
                } elseif ($ct -eq [System.Windows.Automation.ControlType]::Text -or $ct -eq [System.Windows.Automation.ControlType]::Edit) {
                    $val = (Get-ElementText $c).Trim()
                    if ($val.Length -gt 0) {
                        $textParts += $val
                        $r = $c.Current.BoundingRectangle
                        if (-not [double]::IsInfinity($r.Width) -and $r.Width -gt 0) { $bubbleRect = $r }
                    }
                }
            }

            if ($textParts.Count -eq 0) {
                $fallbackName = ([string]$item.Current.Name).Trim()
                if ($fallbackName.Length -gt 0) { $textParts += $fallbackName }
            }

            if ($textParts.Count -eq 0) { continue }
            $mainText = $textParts[$textParts.Count - 1]
            $quoted = if ($textParts.Count -ge 2) { $textParts[0] } else { "" }

            if (-not $sender -and ($mainText -match '^\d{1,2}:\d{2}$' -or $mainText -match '昨天|星期')) {
                $lastTs = $mainText
                continue
            }

            # Geometry-based isMe supports both groups and 1-on-1 DMs
            $isMe = [string]::IsNullOrEmpty($sender)
            if ($bubbleRect -and $listRect.Width -gt 0 -and $bubbleRect.Width -gt 0) {
                $leftMargin = $bubbleRect.X - $listRect.X
                $rightMargin = ($listRect.X + $listRect.Width) - ($bubbleRect.X + $bubbleRect.Width)
                $isMe = ($leftMargin -gt $rightMargin + 25)
            }
            if (-not $isMe -and [string]::IsNullOrEmpty($sender) -and $chatName) {
                $sender = $chatName
            }

            $msgs += [ordered]@{
                sender = $sender
                isMe = $isMe
                quoted = $quoted
                text = $mainText
                timestamp = $lastTs
            }
        } catch {}
    }
    return $msgs
}

function Get-Signature($m) { return "$($m.sender)||$($m.isMe)||$($m.text)" }

function Get-CountMap($msgs) {
    $map = @{}
    foreach ($m in $msgs) {
        $sig = Get-Signature $m
        if ($map.ContainsKey($sig)) { $map[$sig] = $map[$sig] + 1 } else { $map[$sig] = 1 }
    }
    return $map
}

function Invoke-SendText([System.Diagnostics.Process]$proc, [string]$targetGroup, [string]$text) {
    $webhook = Get-ArgValue "--webhook" ""
    if ($webhook) { return (Send-ViaWebhookText $webhook $text) }

    $win = Get-WeComMainWindow $proc
    $els = Find-ChatElements $win
    if ($els.found -and $els.headerText -and $els.headerText -ne $targetGroup) {
        $sw = Invoke-SwitchGroup $proc $targetGroup
        if ($sw.ok) { $els = Find-ChatElements $win }
    }
    if (-not $els.found -or -not $els.inputBox) {
        return [ordered]@{ ok = $false; method = $null; error = "Could not locate WeCom chat window or input box" }
    }
    if ($els.headerText -and $els.headerText -ne $targetGroup) {
        return [ordered]@{ ok = $false; method = $null; error = "Active group is '$($els.headerText)', expected '$targetGroup'. Aborted for safety." }
    }

    # 1. Try silent background ValuePattern + PostMessage(VK_RETURN) first (zero focus/mouse steal!)
    try {
        $vp = $null
        if ($els.inputBox.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$vp) -and -not $vp.Current.IsReadOnly) {
            $vp.SetValue($text)
            Start-Sleep -Milliseconds 60
            $inputHwnd = [IntPtr]$els.inputBox.Current.NativeWindowHandle
            if ($inputHwnd -eq [IntPtr]::Zero) { $inputHwnd = [IntPtr]$win.Current.NativeWindowHandle }
            if ($inputHwnd -ne [IntPtr]::Zero) {
                [Win32Helper]::PostEnter($inputHwnd)
                Start-Sleep -Milliseconds 220
                $remBg = (Get-ElementText $els.inputBox).Trim()
                if ($remBg.Length -eq 0) {
                    return [ordered]@{ ok = $true; method = "win_background_value_postmessage"; error = $null }
                }
            }
        }
    } catch {}

    # 2. Fallback: brief foreground paste + Enter, then restore previous window
    $prevHwnd = [Win32Helper]::GetForegroundWindow()
    $hwnd = [IntPtr]$win.Current.NativeWindowHandle
    if ([Win32Helper]::IsIconic($hwnd)) { [Win32Helper]::ShowWindow($hwnd, 9) | Out-Null }
    [Win32Helper]::SetForegroundWindow($hwnd) | Out-Null
    Start-Sleep -Milliseconds 160

    $rect = $els.inputBox.Current.BoundingRectangle
    [Win32Helper]::LeftClick([int]($rect.X + $rect.Width / 2), [int]($rect.Y + $rect.Height / 2))
    Start-Sleep -Milliseconds 80

    # Select all & replace in case background attempt left text
    [System.Windows.Forms.SendKeys]::SendWait("^a")
    Start-Sleep -Milliseconds 30
    try { [System.Windows.Forms.Clipboard]::SetText($text) } catch { Set-Clipboard -Value $text }
    Start-Sleep -Milliseconds 50
    [System.Windows.Forms.SendKeys]::SendWait("^v")
    Start-Sleep -Milliseconds 120
    [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
    Start-Sleep -Milliseconds 220

    $method = "win_uia_paste_enter"
    $rem = (Get-ElementText $els.inputBox).Trim()
    if ($rem.Length -gt 0) {
        [System.Windows.Forms.SendKeys]::SendWait("^{ENTER}")
        Start-Sleep -Milliseconds 220
        $method = "win_uia_paste_ctrl_enter"
    }

    if ($prevHwnd -ne [IntPtr]::Zero -and $prevHwnd -ne $hwnd) {
        Start-Sleep -Milliseconds 60
        [Win32Helper]::SetForegroundWindow($prevHwnd) | Out-Null
    }
    return [ordered]@{ ok = $true; method = $method; error = $null }
}

function Invoke-SendFile([System.Diagnostics.Process]$proc, [string]$targetGroup, [string]$filePath) {
    $webhook = Get-ArgValue "--webhook" ""
    if ($webhook) { return (Send-ViaWebhookFile $webhook $filePath) }

    if (-not (Test-Path -LiteralPath $filePath)) {
        return [ordered]@{ ok = $false; method = $null; error = "File not found: $filePath" }
    }
    $fullPath = (Resolve-Path -LiteralPath $filePath).Path
    $win = Get-WeComMainWindow $proc
    $els = Find-ChatElements $win
    if ($els.found -and $els.headerText -and $els.headerText -ne $targetGroup) {
        $sw = Invoke-SwitchGroup $proc $targetGroup
        if ($sw.ok) { $els = Find-ChatElements $win }
    }
    if (-not $els.found -or -not $els.inputBox) {
        return [ordered]@{ ok = $false; method = $null; error = "Could not locate WeCom chat window or input box" }
    }
    if ($els.headerText -and $els.headerText -ne $targetGroup) {
        return [ordered]@{ ok = $false; method = $null; error = "Active group is '$($els.headerText)', expected '$targetGroup'. Aborted for safety." }
    }

    $col = New-Object System.Collections.Specialized.StringCollection
    $col.Add($fullPath) | Out-Null
    [System.Windows.Forms.Clipboard]::SetFileDropList($col)

    $prevHwnd = [Win32Helper]::GetForegroundWindow()
    $hwnd = [IntPtr]$win.Current.NativeWindowHandle
    if ([Win32Helper]::IsIconic($hwnd)) { [Win32Helper]::ShowWindow($hwnd, 9) | Out-Null }
    [Win32Helper]::SetForegroundWindow($hwnd) | Out-Null
    Start-Sleep -Milliseconds 180

    $rect = $els.inputBox.Current.BoundingRectangle
    [Win32Helper]::LeftClick([int]($rect.X + $rect.Width / 2), [int]($rect.Y + $rect.Height / 2))
    Start-Sleep -Milliseconds 100

    [System.Windows.Forms.SendKeys]::SendWait("^v")
    Start-Sleep -Milliseconds 350
    [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
    Start-Sleep -Milliseconds 300

    if ($prevHwnd -ne [IntPtr]::Zero -and $prevHwnd -ne $hwnd) {
        Start-Sleep -Milliseconds 60
        [Win32Helper]::SetForegroundWindow($prevHwnd) | Out-Null
    }
    return [ordered]@{ ok = $true; method = "win_filedrop_paste_enter"; error = $null }
}

function Get-SidebarSignatures([System.Windows.Automation.AutomationElement]$win) {
    $map = @{}
    $list = Find-LeftChatList $win
    if (-not $list) { return $map }
    $itemCond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::ListItem
    )
    $items = $list.FindAll([System.Windows.Automation.TreeScope]::Children, $itemCond)
    for ($i = 0; $i -lt [Math]::Min($items.Count, 30); $i++) {
        $it = $items.Item($i)
        $nm = ([string]$it.Current.Name).Trim()
        if (-not $nm) { continue }
        $descTexts = @()
        try {
            $tCond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Text)
            $ts = $it.FindAll([System.Windows.Automation.TreeScope]::Descendants, $tCond)
            for ($j = 0; $j -lt $ts.Count; $j++) {
                $tVal = ([string]$ts.Item($j).Current.Name).Trim()
                if ($tVal -eq "刚刚" -or $tVal -like "*分钟前*" -or $tVal -like "*秒前*") { continue }
                $descTexts += $tVal
            }
        } catch {}
        $map[$nm] = ($descTexts -join "||")
    }
    return $map
}

function Invoke-Watch($targetGroups) {
    $mentionsRaw = Get-ArgValue "--mentions" ""
    $mentions = @($mentionsRaw -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })
    $selfName = Get-ArgValue "--self-name" ""
    $selfPattern = if ($selfName) { '[@＠]' + [regex]::Escape($selfName) + '(?=$|[\s\p{P}\u200B])' } else { "" }
    $stateFile = Get-ArgValue "--state-file" ""
    $pollMs = [int](Get-ArgValue "--poll-ms" "400")
    $dmRequireMentions = $ScriptArgs -contains "--dm-require-mentions"
    $triggerMode = Get-ArgValue "--trigger-mode" (if ($dmRequireMentions) { "keywords" } else { "default" })
    $pidFile = Get-DefaultPidFile
    $rulesFile = Get-RuntimeRulesFile

    $startedAt = Register-WatcherPid $pidFile $targetGroups $mentions $selfName $triggerMode $dmRequireMentions
    ([ordered]@{ triggerMode = $triggerMode; mentions = [object[]]@($mentions); selfName = $selfName; dmRequireMentions = $dmRequireMentions; updatedAt = $startedAt } | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath $rulesFile -Encoding UTF8
    $lastRulesWrite = if (Test-Path -LiteralPath $rulesFile) { (Get-Item -LiteralPath $rulesFile).LastWriteTimeUtc } else { [DateTime]::MinValue }

    $knownCounts = @{}
    $seededChats = @{}
    $knownSidebar = @{}

    if ($stateFile -and (Test-Path -LiteralPath $stateFile)) {
        try {
            $parsed = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($prop in $parsed.counts.PSObject.Properties) { $knownCounts[$prop.Name] = [int]$prop.Value }
            if ($parsed.seededChats) {
                foreach ($sc in $parsed.seededChats) { $seededChats[[string]$sc] = $true }
            }
        } catch {}
    }

    function Save-WatchState {
        if ($stateFile) {
            ([ordered]@{ counts = $knownCounts; seededChats = [object[]]@($seededChats.Keys) } | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $stateFile -Encoding UTF8
        }
    }

    $proc0 = Get-WeComProcess
    $win0 = Get-WeComMainWindow $proc0
    if ($win0) {
        $sb0 = Get-SidebarSignatures $win0
        foreach ($k in $sb0.Keys) {
            if ($targetGroups -contains $k) { $knownSidebar[$k] = $sb0[$k] }
        }
        $els0 = Find-ChatElements $win0
        if ($els0.found -and ($targetGroups -contains $els0.headerText) -and -not $seededChats.ContainsKey($els0.headerText)) {
            $c0 = Get-CountMap @(Parse-Messages $els0.messageList $els0.headerText)
            foreach ($sig in $c0.Keys) { $knownCounts["$($els0.headerText)@@$sig"] = $c0[$sig] }
            $seededChats[$els0.headerText] = $true
            Save-WatchState
        }
    }

    function Check-ActiveChat($els, [bool]$fromSidebar) {
        $chat = $els.headerText
        $msgs = @(Parse-Messages $els.messageList $chat)
        $incoming = @($msgs | Where-Object { -not $_.isMe })
        $isDM = ($incoming.Count -gt 0 -and -not ($incoming | Where-Object { $_.sender -and $_.sender -ne $chat }))
        $curCounts = Get-CountMap $msgs

        if (-not $seededChats.ContainsKey($chat)) {
            $seededChats[$chat] = $true
            if ($fromSidebar -and $msgs.Count -gt 1) {
                $histCounts = Get-CountMap @($msgs[0..($msgs.Count - 2)])
                foreach ($k in $histCounts.Keys) {
                    $sk = "$chat@@$k"
                    $prev = if ($knownCounts.ContainsKey($sk)) { $knownCounts[$sk] } else { 0 }
                    $knownCounts[$sk] = [Math]::Max($prev, $histCounts[$k])
                }
            } elseif (-not $fromSidebar) {
                foreach ($k in $curCounts.Keys) {
                    $sk = "$chat@@$k"
                    $prev = if ($knownCounts.ContainsKey($sk)) { $knownCounts[$sk] } else { 0 }
                    $knownCounts[$sk] = [Math]::Max($prev, $curCounts[$k])
                }
                Save-WatchState
                return $null
            }
        }

        $deltaNeeded = @{}
        foreach ($k in $curCounts.Keys) {
            $sk = "$chat@@$k"
            $prev = if ($knownCounts.ContainsKey($sk)) { $knownCounts[$sk] } else { 0 }
            if ($curCounts[$k] -gt $prev) { $deltaNeeded[$k] = $curCounts[$k] - $prev }
        }
        if ($deltaNeeded.Count -eq 0) { Save-WatchState; return $null }

        $newMsgs = @()
        for ($idx = $msgs.Count - 1; $idx -ge 0; $idx--) {
            $m = $msgs[$idx]; $sig = Get-Signature $m
            if ($deltaNeeded.ContainsKey($sig) -and $deltaNeeded[$sig] -gt 0) {
                $deltaNeeded[$sig] = $deltaNeeded[$sig] - 1
                $newMsgs += $m
            }
        }
        [Array]::Reverse($newMsgs)

        foreach ($k in $curCounts.Keys) {
            $sk = "$chat@@$k"
            $prev = if ($knownCounts.ContainsKey($sk)) { $knownCounts[$sk] } else { 0 }
            $knownCounts[$sk] = [Math]::Max($prev, $curCounts[$k])
        }
        Save-WatchState

        $triggered = @()
        foreach ($m in $newMsgs) {
            if ($m.isMe) { continue }
            if ($selfName -and $m.sender -eq $selfName) { continue }
            $txt = ([string]$m.text).Trim()
            if (-not $txt) { continue }
            $lower = $txt.ToLowerInvariant()
            if ($triggerMode -eq "all") {
                $matched = $true
            } elseif ($triggerMode -eq "keywords") {
                $matched = $txt.Contains("库库")
                if (-not $matched) {
                    foreach ($kw in $mentions) {
                        if ($lower.Contains($kw.ToLowerInvariant())) { $matched = $true; break }
                    }
                }
            } else {
                $matched = ($isDM -and ((-not $dmRequireMentions) -or ($mentions.Count -eq 0))) -or ((-not $isDM) -and ($txt.Contains("库库") -or ($selfName -and ($txt -match $selfPattern))))
                if (-not $matched) {
                    foreach ($kw in $mentions) {
                        if ($lower.Contains($kw.ToLowerInvariant())) { $matched = $true; break }
                    }
                }
            }
            if ($matched) { $triggered += $m }
        }

        if ($triggered.Count -gt 0) {
            $startIdx = [Math]::Max(0, $msgs.Count - 8)
            $recent = @($msgs[$startIdx..($msgs.Count - 1)])
            return [ordered]@{ ok = $true; chat = $chat; isDirectMessage = $isDM; triggered = [object[]]@($triggered); recent = [object[]]@($recent); error = $null }
        }
        return $null
    }

    try {
        while ($true) {
            Start-Sleep -Milliseconds $pollMs
            if (Test-Path -LiteralPath $rulesFile) {
                $curWrite = (Get-Item -LiteralPath $rulesFile).LastWriteTimeUtc
                if ($curWrite -ne $lastRulesWrite) {
                    $lastRulesWrite = $curWrite
                    try {
                        $rr = Get-Content -LiteralPath $rulesFile -Raw -Encoding UTF8 | ConvertFrom-Json
                        if ($rr.triggerMode) { $triggerMode = [string]$rr.triggerMode }
                        $mentions = @($rr.mentions | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_.Length -gt 0 })
                        $selfName = if ($null -ne $rr.selfName) { ([string]$rr.selfName).Trim() } else { "" }
                        $dmRequireMentions = [bool]$rr.dmRequireMentions
                        $selfPattern = if ($selfName) { '[@＠]' + [regex]::Escape($selfName) + '(?=$|[\s\p{P}\u200B])' } else { "" }
                        Write-WatcherPid $pidFile $targetGroups $mentions $selfName $triggerMode $dmRequireMentions $startedAt
                    } catch {}
                }
            }
            $proc = Get-WeComProcess
            if (-not $proc) { continue }
            $win = Get-WeComMainWindow $proc
            if (-not $win) { continue }

            $els = Find-ChatElements $win
            if ($els.found -and ($targetGroups -contains $els.headerText)) {
                $hit = Check-ActiveChat $els $false
                if ($hit) { Clear-OwnPidFile $pidFile; Write-JsonOut $hit; exit 0 }
            }

            $curOpen = if ($els.found) { $els.headerText } else { "" }
            $sb = Get-SidebarSignatures $win
            foreach ($name in $sb.Keys) {
                if (-not ($targetGroups -contains $name)) { continue }
                if ($name -eq $curOpen) { $knownSidebar[$name] = $sb[$name]; continue }
                if (-not $knownSidebar.ContainsKey($name)) { $knownSidebar[$name] = $sb[$name]; continue }
                if ($knownSidebar[$name] -ne $sb[$name]) {
                    $knownSidebar[$name] = $sb[$name]
                    if ($els.found -and $els.inputBox -and ((Get-ElementText $els.inputBox).Trim().Length -gt 0)) { continue }
                    $restoreChat = $curOpen
                    $sw = Invoke-SwitchGroup $proc $name
                    if ($sw.ok) {
                        $els2 = Find-ChatElements $win
                        if ($els2.found -and $els2.headerText -eq $name) {
                            $hit2 = Check-ActiveChat $els2 $true
                            if ($hit2) { Clear-OwnPidFile $pidFile; Write-JsonOut $hit2; exit 0 }
                        }
                        if ($restoreChat -and $restoreChat -ne $name) { $null = Invoke-SwitchGroup $proc $restoreChat }
                    }
                }
            }
        }
    } finally {
        Clear-OwnPidFile $pidFile
    }
}

# --- Command Dispatch ---
if ($cmd -eq "version" -or $cmd -eq "--version") {
    Write-Output $TOOL_VERSION
    exit 0
}

if ($cmd -eq "status") {
    $pf = Get-DefaultPidFile
    $info = Read-PidInfo $pf
    if ($info -and (Test-PidAlive ([int]$info.pid))) {
        $gs = if ($info.groups) { [object[]]@($info.groups) } else { [object[]]@($info.group) }
        Write-JsonOut ([ordered]@{
            ok = $true; running = $true; pid = [int]$info.pid
            group = $info.group; groups = $gs; mentions = [object[]]@($info.mentions)
            selfName = $info.selfName; triggerMode = $info.triggerMode; dmRequireMentions = $info.dmRequireMentions
            startedAt = $info.startedAt
        })
    } else {
        Remove-Item -LiteralPath $pf -Force -ErrorAction SilentlyContinue
        Write-JsonOut ([ordered]@{ ok = $true; running = $false; pid = $null; group = $null; groups = @(); mentions = @(); selfName = $null; triggerMode = $null; dmRequireMentions = $null; startedAt = $null })
    }
    exit 0
}

if ($cmd -eq "stop") {
    Write-JsonOut (Stop-ExistingWatcher (Get-DefaultPidFile))
    exit 0
}

if ($cmd -eq "doctor") {
    $openSettings = $ScriptArgs -contains "--open-settings"
    $issues = @()
    $fixSteps = @()
    $isAdmin = Test-IsAdmin
    $proc = Get-WeComProcess
    $running = ($null -ne $proc)
    $pidVal = if ($running) { [int]$proc.Id } else { $null }

    $uacMismatch = $false
    if ($running) {
        try { $null = $proc.MainModule.FileName } catch {
            $uacMismatch = $true
            $issues += "Permission mismatch: WXWork.exe appears elevated (Administrator), but current shell is not elevated."
            $fixSteps += "请用「以管理员身份运行」打开终端/Agent，或取消企业微信的「以管理员身份运行」设置，确保两者权限级别一致。"
        }
    } else {
        $issues += "WeCom (WXWork.exe) is not running."
        $fixSteps += "请先启动 Windows 端「企业微信」并登录，打开需要监听的群聊窗口。"
    }

    $win = if ($running -and -not $uacMismatch) { Get-WeComMainWindow $proc } else { $null }
    $mainWinFound = ($null -ne $win)
    $els = if ($mainWinFound) { Find-ChatElements $win } else { [ordered]@{ found = $false; headerText = ""; messageList = $null; inputBox = $null; uiaNodeCount = 0 } }
    $sample = @(if ($els.messageList) { Parse-Messages $els.messageList $els.headerText })
    $msgCount = $sample.Count
    $incoming = @($sample | Where-Object { -not $_.isMe })
    $directChat = $null
    if ($incoming.Count -gt 0) {
        $directChat = -not ($incoming | Where-Object { $_.sender -and $_.sender -ne $els.headerText })
    }

    if ($running -and -not $uacMismatch -and -not $mainWinFound) {
        $issues += "WeCom process is running, but no visible main window was found."
        $fixSteps += "请从系统托盘点击打开企业微信主窗口（不要最小化到托盘），并停留在目标群聊界面。"
    } elseif ($mainWinFound -and -not $els.found) {
        $issues += "WeCom window found (UIA nodes: $($els.uiaNodeCount)), but chat list or input box could not be read."
        $fixSteps += "1) 确保企业微信已点进具体群聊页且未最小化；2) 若企业微信未开启辅助功能树，请彻底退出企业微信后，用命令启动：WXWork.exe --force-renderer-accessibility，或开启 Windows 设置 → 辅助功能。"
    }

    $pinfo = Read-PidInfo (Get-DefaultPidFile)
    $watcherRunning = ($null -ne $pinfo -and (Test-PidAlive ([int]$pinfo.pid)))

    $ready = $running -and (-not $uacMismatch) -and $mainWinFound -and $els.found
    if ($openSettings -and -not $ready -and $mainWinFound -and -not $els.found) {
        try { Start-Process "ms-settings:easeofaccess" } catch {}
    }
    Write-JsonOut ([ordered]@{
        ok = $true
        ready = $ready
        os = "Windows $([System.Environment]::OSVersion.VersionString)"
        powershell = $PSVersionTable.PSVersion.ToString()
        version = $TOOL_VERSION
        isElevated = $isAdmin
        uacMismatch = $uacMismatch
        wecomRunning = $running
        wecomPid = $pidVal
        mainWindowFound = $mainWinFound
        uiaNodeCount = $els.uiaNodeCount
        chatElementsFound = $els.found
        activeGroup = if ($els.headerText) { $els.headerText } else { $null }
        isDirectMessage = $directChat
        messageCount = $msgCount
        inputWritable = ($null -ne $els.inputBox)
        chatList = [object[]]@(Get-ChatListNames $win)
        watcherRunning = $watcherRunning
        issues = [object[]]@($issues)
        fixSteps = [object[]]@($fixSteps)
    })
    if ($ready) { exit 0 } else { exit 2 }
}

# Pure webhook send/send-file does not require WeCom window
$webhookArg = Get-ArgValue "--webhook" ""
if ($cmd -eq "send" -and $webhookArg) {
    $text = Get-ArgValue "--text" ""
    if (-not $text) { Write-JsonOut ([ordered]@{ ok = $false; error = "Missing --text" }); exit 1 }
    $res = Send-ViaWebhookText $webhookArg $text
    Write-JsonOut $res
    if ($res.ok) { exit 0 } else { exit 1 }
}
if ($cmd -eq "send-file" -and $webhookArg) {
    $file = Get-ArgValue "--file" ""
    if (-not $file) { Write-JsonOut ([ordered]@{ ok = $false; error = "Missing --file" }); exit 1 }
    $res = Send-ViaWebhookFile $webhookArg $file
    Write-JsonOut $res
    if ($res.ok) { exit 0 } else { exit 1 }
}

$targetGroup = Get-ArgValue "--group" ""
$groupsRaw = Get-ArgValue "--groups" ""
$targetGroups = @($groupsRaw -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })
if ($targetGroups.Count -eq 0 -and $targetGroup) {
    $targetGroups = @($targetGroup -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })
}
$proc = Get-WeComProcess
if (-not $proc) {
    Write-JsonOut ([ordered]@{ ok = $false; error = "WeCom (WXWork.exe) is not running" })
    exit 1
}

switch ($cmd) {
    "read" {
        $win = Get-WeComMainWindow $proc
        $els = Find-ChatElements $win
        if (-not $els.found) {
            Write-JsonOut ([ordered]@{ ok = $false; activeGroup = $null; messages = @(); inputValue = $null; error = "Could not locate chat elements. Run doctor first." })
            exit 1
        }
        $msgs = @(Parse-Messages $els.messageList)
        $inp = Get-ElementText $els.inputBox
        Write-JsonOut ([ordered]@{ ok = $true; activeGroup = $els.headerText; messages = [object[]]@($msgs); inputValue = $inp; error = $null })
    }
    "switch-group" {
        if (-not $targetGroup) { Write-JsonOut ([ordered]@{ ok = $false; error = "Missing --group" }); exit 1 }
        $res = Invoke-SwitchGroup $proc $targetGroup
        Write-JsonOut $res
        if (-not $res.ok) { exit 1 }
    }
    "send" {
        $text = Get-ArgValue "--text" ""
        if (-not $targetGroup -or -not $text) { Write-JsonOut ([ordered]@{ ok = $false; error = "Missing --group or --text" }); exit 1 }
        $res = Invoke-SendText $proc $targetGroup $text
        Write-JsonOut $res
        if (-not $res.ok) { exit 1 }
    }
    "send-file" {
        $file = Get-ArgValue "--file" ""
        if (-not $targetGroup -or -not $file) { Write-JsonOut ([ordered]@{ ok = $false; error = "Missing --group or --file" }); exit 1 }
        $res = Invoke-SendFile $proc $targetGroup $file
        Write-JsonOut $res
        if (-not $res.ok) { exit 1 }
    }
    "watch" {
        if ($targetGroups.Count -eq 0) { Write-JsonOut ([ordered]@{ ok = $false; error = "Missing --group or --groups" }); exit 1 }
        Invoke-Watch $targetGroups
    }
    "reply-and-watch" {
        $text = Get-ArgValue "--text" ""
        if (-not $targetGroup -or -not $text) { Write-JsonOut ([ordered]@{ ok = $false; error = "Missing --group or --text" }); exit 1 }
        $res = Invoke-SendText $proc $targetGroup $text
        if (-not $res.ok) { Write-JsonOut $res; exit 1 }
        $wTargets = if ($targetGroups.Count -gt 0) { $targetGroups } else { @($targetGroup) }
        Invoke-Watch $wTargets
    }
    default {
        Write-Output "Unknown command: $cmd. Valid commands: doctor, status, stop, read, send, send-file, watch, reply-and-watch"
        exit 1
    }
}
