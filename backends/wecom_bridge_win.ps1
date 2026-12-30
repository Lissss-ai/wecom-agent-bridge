#Requires -Version 5.1
<#
.SYNOPSIS
  Windows UI Automation + WinRT OCR fallback backend for WeCom (企业微信 / WXWork.exe) — v2.4.0
  Zero third-party dependencies: uses built-in .NET UIAutomationClient + WinForms + Windows.Media.Ocr.
  Supports: doctor, status, stop, read, switch-group, send, send-file, watch, reply-and-watch, optional --webhook.
#>

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Net.Http

Add-Type -ReferencedAssemblies @("System.Drawing") -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;

public class WinInfo {
    public long Hwnd;
    public int Pid;
    public bool Visible;
    public bool Iconic;
    public string ClassName;
    public string Title;
    public int X;
    public int Y;
    public int Width;
    public int Height;
}

public class WeComLayout {
    public int Width;
    public int Height;
    public int ChatLeft;
    public int ChatRight;
    public int HeaderBottom;
    public int MsgBottom;
    public long MsgAreaHash;
    public bool IsBlank;
}

public static class Win32Helper {
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr hWndParent, EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint dwFlags, uint dx, uint dy, uint dwData, UIntPtr dwExtraInfo);
    [DllImport("user32.dll", SetLastError = true)] public static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", SetLastError = true)] public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam, uint fuFlags, uint uTimeout, out IntPtr lpdwResult);
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hwnd, IntPtr hdcBlt, uint nFlags);
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();

    public const uint WM_GETOBJECT = 0x003D;
    public const uint WM_KEYDOWN = 0x0100;
    public const uint WM_KEYUP   = 0x0101;
    public const int  VK_RETURN  = 0x0D;
    public const uint SMTO_ABORTIFHUNG = 0x0002;
    public const uint PW_RENDERFULLCONTENT = 0x00000002;
    public const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
    public const uint MOUSEEVENTF_LEFTUP   = 0x0004;

    public static void EnableDpiAwareness() {
        try {
            if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return;
        } catch {}
        try {
            SetProcessDPIAware();
        } catch {}
    }

    private static bool ContainsPid(int[] pids, int target) {
        if (pids == null) return false;
        for (int i = 0; i < pids.Length; i++) {
            if (pids[i] == target) return true;
        }
        return false;
    }

    private static WinInfo ReadWinInfo(IntPtr hWnd, int pid) {
        StringBuilder cls = new StringBuilder(256);
        GetClassName(hWnd, cls, cls.Capacity);
        StringBuilder txt = new StringBuilder(512);
        GetWindowText(hWnd, txt, txt.Capacity);
        RECT rc;
        int x = 0, y = 0, w = 0, h = 0;
        if (GetWindowRect(hWnd, out rc)) {
            x = rc.Left;
            y = rc.Top;
            w = rc.Right - rc.Left;
            h = rc.Bottom - rc.Top;
        }
        WinInfo info = new WinInfo();
        info.Hwnd = hWnd.ToInt64();
        info.Pid = pid;
        info.Visible = IsWindowVisible(hWnd);
        info.Iconic = IsIconic(hWnd);
        info.ClassName = cls.ToString();
        info.Title = txt.ToString();
        info.X = x;
        info.Y = y;
        info.Width = w;
        info.Height = h;
        return info;
    }

    public static WinInfo[] EnumProcessWindows(int[] pids) {
        List<WinInfo> list = new List<WinInfo>();
        EnumWindows(delegate(IntPtr hWnd, IntPtr lParam) {
            uint wp = 0;
            GetWindowThreadProcessId(hWnd, out wp);
            if (ContainsPid(pids, (int)wp)) {
                list.Add(ReadWinInfo(hWnd, (int)wp));
            }
            return true;
        }, IntPtr.Zero);
        return list.ToArray();
    }

    public static WinInfo[] EnumChildWinInfo(IntPtr parentHwnd) {
        List<WinInfo> list = new List<WinInfo>();
        if (parentHwnd == IntPtr.Zero) return list.ToArray();
        EnumChildWindows(parentHwnd, delegate(IntPtr hWnd, IntPtr lParam) {
            uint wp = 0;
            GetWindowThreadProcessId(hWnd, out wp);
            list.Add(ReadWinInfo(hWnd, (int)wp));
            return list.Count < 64;
        }, IntPtr.Zero);
        return list.ToArray();
    }

    public static void ProbeAccessibility(IntPtr hWnd) {
        if (hWnd == IntPtr.Zero) return;
        IntPtr res = IntPtr.Zero;
        IntPtr objClient = new IntPtr(-4);
        SendMessageTimeout(hWnd, WM_GETOBJECT, IntPtr.Zero, objClient, SMTO_ABORTIFHUNG, 250, out res);
        WinInfo[] children = EnumChildWinInfo(hWnd);
        for (int i = 0; i < children.Length; i++) {
            string cn = children[i].ClassName;
            if (cn == "Chrome_RenderWidgetHostHWND" || cn == "CefBrowserWindow" || cn == "Chrome_WidgetWin_1" || cn == "Qt5QWindowIcon") {
                SendMessageTimeout(new IntPtr(children[i].Hwnd), WM_GETOBJECT, IntPtr.Zero, objClient, SMTO_ABORTIFHUNG, 250, out res);
            }
        }
    }

    private static bool IsBitmapAllBlack(Bitmap bmp) {
        int w = bmp.Width;
        int h = bmp.Height;
        if (w < 40 || h < 40) return true;
        int stepX = Math.Max(1, w / 8);
        int stepY = Math.Max(1, h / 6);
        for (int y = stepY; y < h - stepY; y += stepY) {
            for (int x = stepX; x < w - stepX; x += stepX) {
                Color c = bmp.GetPixel(x, y);
                if (c.R > 3 || c.G > 3 || c.B > 3) return false;
            }
        }
        return true;
    }

    public static Bitmap CaptureWindowBitmap(IntPtr hWnd) {
        if (hWnd == IntPtr.Zero) return null;
        RECT rc;
        if (!GetWindowRect(hWnd, out rc)) return null;
        int w = rc.Right - rc.Left;
        int h = rc.Bottom - rc.Top;
        if (w < 100 || h < 100 || w > 8000 || h > 5000) return null;

        Bitmap bmp = new Bitmap(w, h, PixelFormat.Format32bppArgb);
        bool ok = false;
        using (Graphics g = Graphics.FromImage(bmp)) {
            IntPtr hdc = g.GetHdc();
            try {
                ok = PrintWindow(hWnd, hdc, PW_RENDERFULLCONTENT);
            } finally {
                g.ReleaseHdc(hdc);
            }
        }
        if (!ok || IsBitmapAllBlack(bmp)) {
            using (Graphics g2 = Graphics.FromImage(bmp)) {
                IntPtr hdc2 = g2.GetHdc();
                try {
                    ok = PrintWindow(hWnd, hdc2, 0);
                } finally {
                    g2.ReleaseHdc(hdc2);
                }
            }
        }
        if (!ok || IsBitmapAllBlack(bmp)) {
            bmp.Dispose();
            return null;
        }
        return bmp;
    }

    public static Bitmap CropBitmap(Bitmap src, int x, int y, int w, int h) {
        if (src == null) return null;
        int cx = Math.Max(0, Math.Min(x, src.Width - 1));
        int cy = Math.Max(0, Math.Min(y, src.Height - 1));
        int cw = Math.Max(1, Math.Min(w, src.Width - cx));
        int ch = Math.Max(1, Math.Min(h, src.Height - cy));
        Rectangle rect = new Rectangle(cx, cy, cw, ch);
        return src.Clone(rect, PixelFormat.Format32bppArgb);
    }

    public static Bitmap ScaleBitmap(Bitmap src, double scale) {
        if (src == null || scale <= 1.02) return null;
        int nw = Math.Max(1, (int)Math.Round(src.Width * scale));
        int nh = Math.Max(1, (int)Math.Round(src.Height * scale));
        Bitmap dst = new Bitmap(nw, nh, PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(dst)) {
            g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBicubic;
            g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.HighQuality;
            g.PixelOffsetMode = System.Drawing.Drawing2D.PixelOffsetMode.HighQuality;
            g.CompositingQuality = System.Drawing.Drawing2D.CompositingQuality.HighQuality;
            g.DrawImage(src, new Rectangle(0, 0, nw, nh), new Rectangle(0, 0, src.Width, src.Height), GraphicsUnit.Pixel);
        }
        return dst;
    }

    private static int GetLum(byte[] buf, int stride, int x, int y) {
        int idx = y * stride + x * 4;
        return (buf[idx] + buf[idx + 1] * 2 + buf[idx + 2]) >> 2;
    }

    public static WeComLayout AnalyzeLayout(Bitmap bmp) {
        WeComLayout lay = new WeComLayout();
        if (bmp == null) { lay.IsBlank = true; return lay; }
        int w = bmp.Width;
        int h = bmp.Height;
        lay.Width = w;
        lay.Height = h;

        BitmapData bd = bmp.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        int stride = bd.Stride;
        byte[] buf = new byte[stride * h];
        Marshal.Copy(bd.Scan0, buf, 0, buf.Length);
        bmp.UnlockBits(bd);

        int minLum = 255, maxLum = 0;
        for (int y = h / 6; y < (h * 5) / 6; y += Math.Max(8, h / 12)) {
            for (int x = w / 6; x < (w * 5) / 6; x += Math.Max(8, w / 12)) {
                int l = GetLum(buf, stride, x, y);
                if (l < minLum) minLum = l;
                if (l > maxLum) maxLum = l;
            }
        }
        lay.IsBlank = (maxLum - minLum < 4);

        // 1. Detect vertical divider between left chat sidebar and chat pane
        int chatLeft = (int)(w * 0.28);
        int bestXScore = 0;
        int xStart = Math.Max(180, (int)(w * 0.16));
        int xEnd = Math.Min(w - 300, (int)(w * 0.42));
        int ySampleTop = Math.Max(40, (int)(h * 0.12));
        int ySampleBot = Math.Min(h - 40, (int)(h * 0.88));
        for (int x = xStart; x < xEnd; x++) {
            int uniformHits = 0;
            int total = 0;
            int sumL = 0, sumM = 0, sumR = 0;
            for (int y = ySampleTop; y < ySampleBot; y += 10) {
                int lm = GetLum(buf, stride, x, y);
                int ll = GetLum(buf, stride, x - 3, y);
                int lr = GetLum(buf, stride, x + 3, y);
                sumL += ll; sumM += lm; sumR += lr;
                if (lm + 4 < ll && lm + 4 < lr) uniformHits++;
                total++;
            }
            if (total > 0 && uniformHits * 100 / total >= 65) {
                int score = uniformHits * 10 + Math.Abs((sumL - sumR) / total);
                if (score > bestXScore) {
                    bestXScore = score;
                    chatLeft = x;
                }
            }
        }
        lay.ChatLeft = chatLeft;

        // 2. Detect optional right drawer divider (group members / announcement pane)
        int chatRight = w - 10;
        int bestRScore = 0;
        int rxStart = (int)(w * 0.68);
        int rxEnd = (int)(w * 0.88);
        for (int x = rxStart; x < rxEnd; x++) {
            int hits = 0, total = 0;
            for (int y = ySampleTop; y < ySampleBot; y += 12) {
                int lm = GetLum(buf, stride, x, y);
                int ll = GetLum(buf, stride, x - 3, y);
                int lr = GetLum(buf, stride, x + 3, y);
                if (lm + 4 < ll && lm + 4 < lr) hits++;
                total++;
            }
            if (total > 0 && hits * 100 / total >= 70) {
                if (hits > bestRScore) { bestRScore = hits; chatRight = x - 2; }
            }
        }
        lay.ChatRight = chatRight;

        // 3. Detect header bottom divider
        int headerBot = Math.Max(48, (int)(h * 0.07));
        int bestHScore = 0;
        int hyStart = Math.Max(36, (int)(h * 0.04));
        int hyEnd = Math.Min(120, (int)(h * 0.13));
        int cx1 = Math.Min(w - 16, chatLeft + 24);
        int cx2 = Math.Min(w - 4, Math.Max(cx1 + 10, chatRight - 24));
        for (int y = hyStart; y < hyEnd; y++) {
            int hits = 0, total = 0;
            for (int x = cx1; x < cx2; x += 10) {
                int ym = GetLum(buf, stride, x, y);
                int yu = GetLum(buf, stride, x, y - 3);
                int yd = GetLum(buf, stride, x, y + 3);
                if (ym + 4 < yu && ym + 4 < yd) hits++;
                total++;
            }
            if (total > 0 && hits * 100 / total >= 70) {
                if (hits > bestHScore) { bestHScore = hits; headerBot = y; }
            }
        }
        lay.HeaderBottom = headerBot;

        // 4. Detect input-box top divider (message area bottom)
        int msgBot = (int)(h * 0.78);
        int bestMScore = 0;
        int myStart = (int)(h * 0.56);
        int myEnd = (int)(h * 0.89);
        for (int y = myStart; y < myEnd; y++) {
            int hits = 0, total = 0;
            for (int x = cx1; x < cx2; x += 10) {
                int ym = GetLum(buf, stride, x, y);
                int yu = GetLum(buf, stride, x, y - 3);
                int yd = GetLum(buf, stride, x, y + 3);
                if (ym + 4 < yu && ym + 4 < yd) hits++;
                total++;
            }
            if (total > 0 && hits * 100 / total >= 70) {
                if (hits > bestMScore) { bestMScore = hits; msgBot = y; }
            }
        }
        lay.MsgBottom = msgBot;

        // 5. Fast FNV-1a 64-bit pixel hash over message area for zero-OCR idle polling
        ulong hash = 14695981039346656037UL;
        int hx1 = Math.Max(0, chatLeft + 10);
        int hx2 = Math.Min(w - 1, chatRight - 10);
        int hy1 = Math.Max(0, headerBot + 8);
        int hy2 = Math.Min(h - 1, msgBot - 8);
        for (int y = hy1; y < hy2; y += 6) {
            int rowOff = y * stride;
            for (int x = hx1; x < hx2; x += 6) {
                int idx = rowOff + x * 4;
                // Quantize slightly (>> 2) to ignore minor GPU dithering noise
                ulong px = (ulong)((buf[idx] >> 2) | ((buf[idx + 1] >> 2) << 6) | ((buf[idx + 2] >> 2) << 12));
                hash ^= px;
                hash *= 1099511628211UL;
            }
        }
        lay.MsgAreaHash = unchecked((long)hash);
        return lay;
    }

    public static string ClassifyBubbleBg(Bitmap bmp, int rx, int ry, int rw, int rh) {
        if (bmp == null) return "other";
        int blueHits = 0, whiteHits = 0, bgHits = 0, samples = 0;
        int x1 = Math.Max(1, rx - 4);
        int x2 = Math.Min(bmp.Width - 2, rx + rw + 4);
        int y1 = Math.Max(1, ry - 3);
        int y2 = Math.Min(bmp.Height - 2, ry + rh + 3);
        int stepX = Math.Max(3, (x2 - x1) / 8);
        int[] ys = new int[] { y1, y2, (y1 + y2) / 2 };
        for (int yi = 0; yi < ys.Length; yi++) {
            int yy = ys[yi];
            for (int xx = x1; xx <= x2; xx += stepX) {
                Color c = bmp.GetPixel(xx, yy);
                samples++;
                if ((c.B > c.R + 12 && c.B > 150 && c.G > 120) || (c.B > c.R + 18 && c.B > 85)) {
                    blueHits++;
                } else if (c.R > 247 && c.G > 247 && c.B > 247) {
                    whiteHits++;
                } else if (Math.Abs(c.R - c.G) <= 6 && Math.Abs(c.G - c.B) <= 6 && c.R >= 225 && c.R <= 246) {
                    bgHits++;
                }
            }
        }
        if (samples == 0) return "other";
        if (blueHits * 100 / samples >= 25) return "blue";
        if (whiteHits * 100 / samples >= 30) return "white";
        if (bgHits * 100 / samples >= 35) return "bg";
        return "other";
    }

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

[Win32Helper]::EnableDpiAwareness()

$TOOL_VERSION = "2.4.1"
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

$EXCLUDED_WIN_CLASSES = @(
    "OpenAPIWebViewWindow",
    "Tencent.WXWork.PreloadHostWindow2",
    "Tencent.WXWork.WedocHostWindow",
    "PerryShadowWnd",
    "Tooltips_class32",
    "IME",
    "MSCTFIME UI",
    "Chrome_WidgetWin_0",
    "Chrome_SystemMessageWindow"
)

function Format-WinInfoSummary($w) {
    if (-not $w) { return $null }
    return [ordered]@{
        hwnd = [long]$w.Hwnd
        pid = [int]$w.Pid
        className = [string]$w.ClassName
        title = [string]$w.Title
        visible = [bool]$w.Visible
        iconic = [bool]$w.Iconic
        rect = "$($w.X),$($w.Y),$($w.Width)x$($w.Height)"
    }
}

function Get-WeComProcesses {
    return @(Get-Process -Name "WXWork" -ErrorAction SilentlyContinue)
}

function Find-WeComMainWindowInfo($procs = $null) {
    if (-not $procs) { $procs = Get-WeComProcesses }
    $procArr = @($procs | Where-Object { $null -ne $_ })
    if ($procArr.Count -eq 0) {
        return [ordered]@{
            found = $false; element = $null; winInfo = $null; pid = $null
            mainWindowHidden = $false; hiddenMainWindow = $null
            popupWindow = $null; candidates = @()
        }
    }

    [int[]]$pidArr = @($procArr | ForEach-Object { [int]$_.Id })
    $allWins = @([Win32Helper]::EnumProcessWindows($pidArr))

    $tier1 = @()
    $tier2 = @()
    $hiddenMains = @()
    $popupWin = $null
    $candidates = @()

    foreach ($w in $allWins) {
        $isExcluded = $EXCLUDED_WIN_CLASSES -contains $w.ClassName
        $isOffscreen = ($w.X -le -10000 -or $w.Y -le -10000)
        $isTiny = ($w.Width -lt 200 -or $w.Height -lt 150)
        $area = [long][Math]::Max(0, $w.Width) * [long][Math]::Max(0, $w.Height)
        $isMainClass = ($w.ClassName -eq "WeWorkWindow")
        $isMainTitle = ($w.Title -eq "企业微信" -or $w.Title -like "企业微信*" -or $w.Title -like "*WeCom*")

        if ($isMainClass -or $w.Visible -or ($w.Title -and $w.Title.Length -gt 0)) {
            if ($candidates.Count -lt 10) {
                $candidates += (Format-WinInfoSummary $w)
            }
        }

        if ($w.ClassName -eq "OpenAPIWebViewWindow" -and -not $popupWin) {
            $popupWin = $w
        }

        if ($isMainClass) {
            if ($w.Visible -and (-not $w.Iconic) -and (-not $isOffscreen) -and (-not $isTiny)) {
                $tier1 += [pscustomobject]@{ win = $w; titleRank = if ($isMainTitle) { 1 } else { 0 }; area = $area }
            } else {
                $hiddenMains += [pscustomobject]@{ win = $w; titleRank = if ($isMainTitle) { 1 } else { 0 }; area = $area }
            }
        } elseif ((-not $isExcluded) -and $isMainTitle -and $w.Visible -and (-not $w.Iconic) -and (-not $isOffscreen) -and $w.Width -ge 400 -and $w.Height -ge 300) {
            $tier2 += [pscustomobject]@{ win = $w; titleRank = 1; area = $area }
        }
    }

    $selected = $null
    if ($tier1.Count -gt 0) {
        $selected = ($tier1 | Sort-Object -Property @{ Expression = "titleRank"; Descending = $true }, @{ Expression = "area"; Descending = $true } | Select-Object -First 1).win
    } elseif ($tier2.Count -gt 0) {
        $selected = ($tier2 | Sort-Object -Property @{ Expression = "area"; Descending = $true } | Select-Object -First 1).win
    }

    $hiddenMain = $null
    if (-not $selected -and $hiddenMains.Count -gt 0) {
        $hiddenMain = ($hiddenMains | Sort-Object -Property @{ Expression = "titleRank"; Descending = $true }, @{ Expression = "area"; Descending = $true } | Select-Object -First 1).win
    }

    $uiaEl = $null
    if ($selected) {
        try {
            $hwndPtr = New-Object System.IntPtr($selected.Hwnd)
            $uiaEl = [System.Windows.Automation.AutomationElement]::FromHandle($hwndPtr)
        } catch { $uiaEl = $null }
        if (-not $uiaEl) {
            try {
                $root = [System.Windows.Automation.AutomationElement]::RootElement
                $cond = New-Object System.Windows.Automation.PropertyCondition(
                    [System.Windows.Automation.AutomationElement]::ProcessIdProperty,
                    [int]$selected.Pid
                )
                $uWins = $root.FindAll([System.Windows.Automation.TreeScope]::Children, $cond)
                for ($i = 0; $i -lt $uWins.Count; $i++) {
                    if ([long]$uWins.Item($i).Current.NativeWindowHandle -eq [long]$selected.Hwnd) {
                        $uiaEl = $uWins.Item($i)
                        break
                    }
                }
            } catch {}
        }
    }

    $ownerPid = if ($selected) { [int]$selected.Pid } elseif ($hiddenMain) { [int]$hiddenMain.Pid } else { [int]$procArr[0].Id }
    return [ordered]@{
        found = ($null -ne $uiaEl)
        element = $uiaEl
        winInfo = $selected
        pid = $ownerPid
        mainWindowHidden = ($null -eq $selected -and $null -ne $hiddenMain)
        hiddenMainWindow = $hiddenMain
        popupWindow = $popupWin
        candidates = [object[]]@($candidates)
    }
}

function Get-WeComProcess {
    $procs = Get-WeComProcesses
    if ($procs.Count -eq 0) { return $null }
    $info = Find-WeComMainWindowInfo $procs
    if ($info.pid) {
        $matched = $procs | Where-Object { $_.Id -eq $info.pid } | Select-Object -First 1
        if ($matched) { return $matched }
    }
    $withHandle = $procs | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
    if ($withHandle) { return $withHandle }
    return ($procs | Select-Object -First 1)
}

function Get-WeComMainWindow([System.Diagnostics.Process]$proc = $null) {
    $info = Find-WeComMainWindowInfo
    return $info.element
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

function Find-ChatElements([System.Windows.Automation.AutomationElement]$win, [long]$hwndLong = 0, [bool]$probeA11y = $false) {
    $result = [ordered]@{
        found = $false; headerText = ""; messageList = $null; inputBox = $null
        uiaNodeCount = 0; controlTypeCounts = [ordered]@{}; hasCefNode = $false
        editCount = 0; listCount = 0; textCount = 0
    }
    if (-not $win) { return $result }

    $winRect = $win.Current.BoundingRectangle
    $winMinY = if ([double]::IsInfinity($winRect.Y)) { -10000.0 } else { $winRect.Y }
    $all = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
    if ($probeA11y -and $all.Count -le 10) {
        $probeHwnd = if ($hwndLong -ne 0) { $hwndLong } else { [long]$win.Current.NativeWindowHandle }
        if ($probeHwnd -ne 0) {
            try {
                [Win32Helper]::ProbeAccessibility((New-Object System.IntPtr($probeHwnd)))
                Start-Sleep -Milliseconds 180
                $all = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
            } catch {}
        }
    }
    $result.uiaNodeCount = $all.Count

    $edits = @()
    $lists = @()
    $fallbackLists = @()
    $texts = @()
    $ctCounts = [ordered]@{}
    $cefClasses = @("Chrome_RenderWidgetHostHWND", "CefBrowserWindow", "Chrome_WidgetWin_1", "WXWorkWebViewHostWindow")

    for ($i = 0; $i -lt $all.Count; $i++) {
        $el = $all.Item($i)
        try {
            $ct = $el.Current.ControlType
            $ctName = ([string]$ct.ProgrammaticName) -replace '^ControlType\.', ''
            if ($ctName) {
                if ($ctCounts.Contains($ctName)) { $ctCounts[$ctName] = $ctCounts[$ctName] + 1 } else { $ctCounts[$ctName] = 1 }
            }
            $cn = [string]$el.Current.ClassName
            if ($cefClasses -contains $cn) { $result.hasCefNode = $true }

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
            } elseif ($ct -eq [System.Windows.Automation.ControlType]::Tree -or $ct -eq [System.Windows.Automation.ControlType]::Table -or $ct -eq [System.Windows.Automation.ControlType]::DataGrid) {
                if ($rect.Width -gt 150 -and $rect.Height -gt 120) {
                    $fallbackLists += [pscustomobject]@{ el = $el; rect = $rect }
                }
            } elseif ($ct -eq [System.Windows.Automation.ControlType]::Text) {
                $nm = ([string]$el.Current.Name).Trim()
                if ($nm.Length -gt 0 -and $nm.Length -lt 80) {
                    $texts += [pscustomobject]@{ el = $el; name = $nm; rect = $rect }
                }
            }
        } catch {}
    }

    $result.controlTypeCounts = $ctCounts
    $result.editCount = $edits.Count
    $result.listCount = $lists.Count + $fallbackLists.Count
    $result.textCount = $texts.Count

    $inputEntry = $edits | Sort-Object { $_.rect.Y }, { $_.rect.Width * $_.rect.Height } -Descending | Select-Object -First 1
    if (-not $inputEntry) { return $result }
    $result.inputBox = $inputEntry.el
    $inputCenterX = $inputEntry.rect.X + ($inputEntry.rect.Width / 2.0)

    $listPool = if ($lists.Count -gt 0) { $lists } else { $fallbackLists }
    $msgListEntry = $listPool | Where-Object {
        $cx = $_.rect.X + ($_.rect.Width / 2.0)
        ([Math]::Abs($cx - $inputCenterX) -lt [Math]::Max($inputEntry.rect.Width * 0.65, 180)) -and ($_.rect.Y -lt $inputEntry.rect.Y)
    } | Sort-Object { $_.rect.Width * $_.rect.Height } -Descending | Select-Object -First 1

    if ($msgListEntry) {
        $result.messageList = $msgListEntry.el
        $headerEntry = $texts | Where-Object {
            ($_.rect.X -ge $inputEntry.rect.X - 40) -and
            ($_.rect.X -le $inputEntry.rect.X + $inputEntry.rect.Width) -and
            ($_.rect.Y -lt $inputEntry.rect.Y) -and
            ($_.rect.Y -ge $winMinY)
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

# --- WinRT Native Offline OCR Fallback (Windows 10/11 built-in, zero third-party deps) ---
$script:OcrInitialized = $false
$script:OcrEngine = $null
$script:OcrLanguage = $null
$script:OcrInitError = $null
$script:WinRtAsTaskGeneric = $null

function Initialize-WinRtOcr {
    if ($script:OcrInitialized) {
        return [ordered]@{ ok = ($null -ne $script:OcrEngine); language = $script:OcrLanguage; error = $script:OcrInitError }
    }
    $script:OcrInitialized = $true
    try {
        Add-Type -AssemblyName System.Runtime.WindowsRuntime
        $null = [Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime]
        $null = [Windows.Media.Ocr.OcrResult, Windows.Foundation, ContentType = WindowsRuntime]
        $null = [Windows.Graphics.Imaging.BitmapDecoder, Windows.Foundation, ContentType = WindowsRuntime]
        $null = [Windows.Graphics.Imaging.SoftwareBitmap, Windows.Foundation, ContentType = WindowsRuntime]
        $null = [Windows.Graphics.Imaging.BitmapPixelFormat, Windows.Foundation, ContentType = WindowsRuntime]
        $null = [Windows.Graphics.Imaging.BitmapAlphaMode, Windows.Foundation, ContentType = WindowsRuntime]
        $null = [Windows.Globalization.Language, Windows.Foundation, ContentType = WindowsRuntime]
        $null = [Windows.Storage.Streams.IRandomAccessStream, Windows.Foundation, ContentType = WindowsRuntime]

        $script:WinRtAsTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
            $_.Name -eq 'AsTask' -and
            $_.IsGenericMethodDefinition -and
            $_.GetParameters().Count -eq 1 -and
            $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
        } | Select-Object -First 1)

        if (-not $script:WinRtAsTaskGeneric) {
            throw "Could not locate WindowsRuntimeSystemExtensions.AsTask generic method."
        }

        $engine = $null
        $langTag = $null
        foreach ($code in @("zh-Hans-CN", "zh-CN", "zh-Hans")) {
            try {
                $lang = New-Object Windows.Globalization.Language($code)
                if ([Windows.Media.Ocr.OcrEngine]::IsLanguageSupported($lang)) {
                    $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage($lang)
                    if ($engine) { $langTag = [string]$engine.RecognizerLanguage.LanguageTag; break }
                }
            } catch {}
        }
        if (-not $engine) {
            $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
            if ($engine) { $langTag = [string]$engine.RecognizerLanguage.LanguageTag }
        }
        if (-not $engine) {
            throw "Windows built-in OCR engine unavailable (no OCR language pack installed)."
        }
        $script:OcrEngine = $engine
        $script:OcrLanguage = $langTag
        return [ordered]@{ ok = $true; language = $langTag; error = $null }
    } catch {
        $script:OcrInitError = $_.Exception.Message
        return [ordered]@{ ok = $false; language = $null; error = $script:OcrInitError }
    }
}

function Invoke-WinRTAsync($asyncOp, [Type]$resultType) {
    $task = $script:WinRtAsTaskGeneric.MakeGenericMethod($resultType).Invoke($null, @($asyncOp))
    return $task.GetAwaiter().GetResult()
}

function Normalize-OcrText([string]$raw) {
    if (-not $raw) { return "" }
    $s = $raw.Trim()
    $s = [regex]::Replace($s, '(?<=[\u4e00-\u9fff\u3000-\u303f\uff00-\uffef@＠])\s+(?=[\u4e00-\u9fff\u3000-\u303f\uff00-\uffef])', '')
    $s = [regex]::Replace($s, '(?<=[\u4e00-\u9fff])\s+(?=[\(\)（）\[【\]】,:：，。！？!?、])', '')
    $s = [regex]::Replace($s, '(?<=[\(\)（）\[【\]】,:：，。！？!?、])\s+(?=[\u4e00-\u9fff])', '')
    return $s.Trim()
}

function Normalize-ChatNameKey([string]$name) {
    if (-not $name) { return "" }
    $s = $name -replace '[\s\(\)（）\[【\]】·\.\-_]+', ''
    return $s.Trim().ToLowerInvariant()
}

function Test-ChatNameMatch([string]$actual, [string]$target) {
    if (-not $actual -or -not $target) { return $false }
    if ($actual -eq $target) { return $true }
    $a = Normalize-ChatNameKey $actual
    $t = Normalize-ChatNameKey $target
    if (-not $a -or -not $t) { return $false }
    if ($a -eq $t -or $a.Contains($t) -or $t.Contains($a)) { return $true }
    # OCR resilience: allow 1-2 dropped/swapped chars when leading prefix matches (e.g. 李响大猫 vs 李响大熊猫)
    $minLen = [Math]::Min($a.Length, $t.Length)
    $maxLen = [Math]::Max($a.Length, $t.Length)
    if ($minLen -ge 3 -and $a.Substring(0, 2) -eq $t.Substring(0, 2)) {
        $common = 0
        $tChars = @($t.ToCharArray())
        $used = @{}
        for ($i = 0; $i -lt $a.Length; $i++) {
            $ch = $a[$i]
            for ($j = 0; $j -lt $tChars.Length; $j++) {
                if (-not $used.ContainsKey($j) -and $tChars[$j] -eq $ch) {
                    $used[$j] = $true
                    $common++
                    break
                }
            }
        }
        if (($common / [double]$maxLen) -ge 0.70) { return $true }
    }
    return $false
}

function Invoke-OcrOnBitmap([System.Drawing.Bitmap]$bmp) {
    $lines = @()
    if (-not $bmp -or -not $script:OcrEngine) { return $lines }
    $ms = $null; $ras = $null; $sb = $null; $scaledBmp = $null
    try {
        # 2x HighQualityBicubic upscaling dramatically improves WinRT OCR accuracy on small Chinese/code UI fonts
        $maxDim = [Math]::Max($bmp.Width, $bmp.Height)
        $scale = if ($maxDim -lt 1200) { 2.0 } elseif ($maxDim -lt 1800) { [Math]::Min(2.0, 2400.0 / [double]$maxDim) } else { 1.0 }
        $ocrBmp = $bmp
        if ($scale -gt 1.05) {
            $scaledBmp = [Win32Helper]::ScaleBitmap($bmp, $scale)
            if ($scaledBmp) { $ocrBmp = $scaledBmp } else { $scale = 1.0 }
        } else {
            $scale = 1.0
        }

        $ms = New-Object System.IO.MemoryStream
        $ocrBmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Bmp)
        $ms.Position = 0
        $ras = [System.IO.WindowsRuntimeStreamExtensions]::AsRandomAccessStream($ms)
        $dec = Invoke-WinRTAsync ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($ras)) ([Windows.Graphics.Imaging.BitmapDecoder])
        $sb = Invoke-WinRTAsync ($dec.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
        if ($sb.BitmapPixelFormat -ne [Windows.Graphics.Imaging.BitmapPixelFormat]::Bgra8) {
            $conv = [Windows.Graphics.Imaging.SoftwareBitmap]::Convert(
                $sb,
                [Windows.Graphics.Imaging.BitmapPixelFormat]::Bgra8,
                [Windows.Graphics.Imaging.BitmapAlphaMode]::Premultiplied
            )
            $sb.Dispose()
            $sb = $conv
        }
        $ocrRes = Invoke-WinRTAsync ($script:OcrEngine.RecognizeAsync($sb)) ([Windows.Media.Ocr.OcrResult])
        if ($ocrRes -and $ocrRes.Lines) {
            foreach ($ln in $ocrRes.Lines) {
                $txt = Normalize-OcrText ([string]$ln.Text)
                if (-not $txt) { continue }
                $minX = [double]::PositiveInfinity; $minY = [double]::PositiveInfinity
                $maxX = 0.0; $maxY = 0.0
                foreach ($wd in $ln.Words) {
                    $br = $wd.BoundingRect
                    if ($br.X -lt $minX) { $minX = $br.X }
                    if ($br.Y -lt $minY) { $minY = $br.Y }
                    if (($br.X + $br.Width) -gt $maxX) { $maxX = $br.X + $br.Width }
                    if (($br.Y + $br.Height) -gt $maxY) { $maxY = $br.Y + $br.Height }
                }
                if ([double]::IsInfinity($minX)) { continue }
                $lines += [pscustomobject]@{
                    text = $txt
                    x = [int][Math]::Round($minX / $scale)
                    y = [int][Math]::Round($minY / $scale)
                    w = [int][Math]::Max(1, [Math]::Round(($maxX - $minX) / $scale))
                    h = [int][Math]::Max(1, [Math]::Round(($maxY - $minY) / $scale))
                }
            }
        }
    } finally {
        if ($sb) { try { $sb.Dispose() } catch {} }
        if ($ras) { try { $ras.Dispose() } catch {} }
        if ($ms) { try { $ms.Dispose() } catch {} }
        if ($scaledBmp) { try { $scaledBmp.Dispose() } catch {} }
    }
    return @($lines | Sort-Object y, x)
}

function Read-WeComViaOcrFromBitmap([System.Drawing.Bitmap]$bmp, $layout, [bool]$includeSidebar = $false) {
    $init = Initialize-WinRtOcr
    if (-not $init.ok) {
        return [ordered]@{ ok = $false; headerText = ""; messages = @(); chatList = @(); layout = $layout; msgHash = 0; ocrLanguage = $null; error = $init.error }
    }
    if (-not $bmp -or -not $layout -or $layout.IsBlank) {
        return [ordered]@{ ok = $false; headerText = ""; messages = @(); chatList = @(); layout = $layout; msgHash = 0; ocrLanguage = $script:OcrLanguage; error = "Captured WeCom window image was blank." }
    }

    $hdrBmp = $null; $msgBmp = $null; $sbBmp = $null
    try {
        # 1. Header crop
        $hdrX = $layout.ChatLeft + 8
        $hdrY = 4
        $hdrW = [Math]::Max(80, ($layout.ChatRight - $layout.ChatLeft) - 70)
        $hdrH = [Math]::Max(30, $layout.HeaderBottom - 4)
        $hdrBmp = [Win32Helper]::CropBitmap($bmp, $hdrX, $hdrY, $hdrW, $hdrH)
        $hdrLines = @(Invoke-OcrOnBitmap $hdrBmp)
        $headerText = ""
        foreach ($hl in $hdrLines) {
            if ($hl.x -le ($hdrW * 0.55) -and $hl.text.Length -gt 0 -and $hl.text.Length -lt 60) {
                $cand = ($hl.text -replace '\s*[\(（]\d+[\)）]\s*$', '').Trim()
                if ($cand -and $cand -notmatch '^[\.\·\-\+\s]+$') {
                    $headerText = $cand
                    break
                }
            }
        }

        # 2. Message area crop
        $msgX = $layout.ChatLeft + 6
        $msgY = $layout.HeaderBottom + 4
        $msgW = [Math]::Max(120, ($layout.ChatRight - $layout.ChatLeft) - 12)
        $msgH = [Math]::Max(80, ($layout.MsgBottom - $layout.HeaderBottom) - 8)
        $msgBmp = [Win32Helper]::CropBitmap($bmp, $msgX, $msgY, $msgW, $msgH)
        $rawLines = @(Invoke-OcrOnBitmap $msgBmp)

        $annotated = @()
        foreach ($ln in $rawLines) {
            $bg = [Win32Helper]::ClassifyBubbleBg($bmp, ($msgX + $ln.x), ($msgY + $ln.y), $ln.w, $ln.h)
            $leftMargin = $ln.x
            $rightMargin = [Math]::Max(0, $msgW - ($ln.x + $ln.w))
            $isCentered = ([Math]::Abs($leftMargin - $rightMargin) -lt 90 -and $ln.w -lt ($msgW * 0.45))
            $isTime = ($isCentered -and ($ln.text -match '^\d{1,2}:\d{2}$' -or $ln.text -match '昨天|星期|刚刚|\d+月\d+日'))
            $isMe = ($bg -eq "blue") -or (($bg -ne "white") -and ($leftMargin -gt $rightMargin + 36))
            if ($bg -eq "white" -and $leftMargin -gt $rightMargin + 60) { $isMe = $true }
            $annotated += [pscustomobject]@{
                text = $ln.text; x = $ln.x; y = $ln.y; w = $ln.w; h = $ln.h
                bg = $bg; isTime = $isTime; isMe = $isMe; leftMargin = $leftMargin; rightMargin = $rightMargin
            }
        }

        $msgs = @()
        $lastTs = ""
        $pendingSender = ""
        $cur = $null
        for ($i = 0; $i -lt $annotated.Count; $i++) {
            $a = $annotated[$i]
            if ($a.isTime) {
                $lastTs = $a.text
                if ($cur) { $msgs += $cur; $cur = $null }
                $pendingSender = ""
                continue
            }
            # Detect group sender name sitting on gray background directly above a white incoming bubble
            if ((-not $a.isMe) -and $a.bg -eq "bg" -and $a.text.Length -lt 28 -and ($i + 1) -lt $annotated.Count) {
                $nxt = $annotated[$i + 1]
                $gapNext = $nxt.y - ($a.y + $a.h)
                if ((-not $nxt.isMe) -and (-not $nxt.isTime) -and $gapNext -ge -4 -and $gapNext -le 42 -and ($nxt.bg -eq "white" -or $nxt.bg -eq "other")) {
                    if ($cur) { $msgs += $cur; $cur = $null }
                    $pendingSender = $a.text
                    continue
                }
            }
            # Merge multi-line text inside the same bubble
            if ($cur -and ($cur.isMe -eq $a.isMe)) {
                $vGap = $a.y - $cur._bottomY
                $sameCol = ([Math]::Abs($a.x - $cur._x) -lt 90) -or $a.isMe
                if ($vGap -ge -6 -and $vGap -le 26 -and $sameCol) {
                    $cur.text = ($cur.text + " " + $a.text).Trim()
                    $cur._bottomY = $a.y + $a.h
                    continue
                }
            }
            if ($cur) { $msgs += $cur; $cur = $null }
            $senderName = if ($a.isMe) { "" } elseif ($pendingSender) { $pendingSender } else { $headerText }
            $pendingSender = ""
            $cur = [ordered]@{
                sender = $senderName
                isMe = [bool]$a.isMe
                quoted = ""
                text = $a.text
                timestamp = $lastTs
                _x = $a.x
                _bottomY = ($a.y + $a.h)
            }
        }
        if ($cur) { $msgs += $cur }

        $cleanMsgs = @()
        foreach ($m in $msgs) {
            $cleanMsgs += [ordered]@{
                sender = [string]$m.sender
                isMe = [bool]$m.isMe
                quoted = [string]$m.quoted
                text = [string]$m.text
                timestamp = [string]$m.timestamp
            }
        }

        # 3. Optional sidebar chat list OCR (used by doctor)
        $chatList = @()
        if ($includeSidebar -and $layout.ChatLeft -gt 140) {
            $railX = [Math]::Max(48, [int]($layout.Width * 0.045))
            $sbW = [Math]::Max(80, ($layout.ChatLeft - $railX) - 6)
            $sbH = [Math]::Max(120, ($layout.Height - $layout.HeaderBottom) - 16)
            $sbBmp = [Win32Helper]::CropBitmap($bmp, $railX, $layout.HeaderBottom, $sbW, $sbH)
            $sbLines = @(Invoke-OcrOnBitmap $sbBmp)
            $seenNames = @{}
            $lastKeptY = -999
            foreach ($sl in $sbLines) {
                if ($sl.x -gt ($sbW * 0.58)) { continue }
                if ($sl.text -match '^\d{1,2}:\d{2}$|^(刚刚|昨天|星期|搜索|置顶)$|分钟前|秒前|^\d+/\d+$') { continue }
                if (($sl.y - $lastKeptY) -lt 36) { continue }
                $cn = ($sl.text -replace '^\[?\d+条\]?\s*', '').Trim()
                if ($cn.Length -ge 1 -and $cn.Length -le 28 -and -not $seenNames.ContainsKey($cn)) {
                    $seenNames[$cn] = $true
                    $chatList += $cn
                    $lastKeptY = $sl.y
                    if ($chatList.Count -ge 15) { break }
                }
            }
        }

        return [ordered]@{
            ok = $true
            headerText = $headerText
            messages = [object[]]@($cleanMsgs)
            chatList = [object[]]@($chatList)
            layout = $layout
            msgHash = [long]$layout.MsgAreaHash
            ocrLanguage = $script:OcrLanguage
            error = $null
        }
    } finally {
        if ($hdrBmp) { try { $hdrBmp.Dispose() } catch {} }
        if ($msgBmp) { try { $msgBmp.Dispose() } catch {} }
        if ($sbBmp) { try { $sbBmp.Dispose() } catch {} }
    }
}

function Read-WeComViaOcr($winInfo, [bool]$includeSidebar = $false) {
    if (-not $winInfo) {
        return [ordered]@{ ok = $false; headerText = ""; messages = @(); chatList = @(); layout = $null; msgHash = 0; ocrLanguage = $null; error = "No visible WeCom main window." }
    }
    $bmp = $null
    try {
        $bmp = [Win32Helper]::CaptureWindowBitmap((New-Object System.IntPtr($winInfo.Hwnd)))
        if (-not $bmp) {
            return [ordered]@{ ok = $false; headerText = ""; messages = @(); chatList = @(); layout = $null; msgHash = 0; ocrLanguage = $null; error = "PrintWindow returned null/blank for WeWorkWindow." }
        }
        $layout = [Win32Helper]::AnalyzeLayout($bmp)
        return (Read-WeComViaOcrFromBitmap $bmp $layout $includeSidebar)
    } finally {
        if ($bmp) { try { $bmp.Dispose() } catch {} }
    }
}

function Invoke-SwitchGroupVisual($winInfo, [string]$targetGroup) {
    if (-not $winInfo) {
        return [ordered]@{ ok = $false; activeGroup = $null; matchedRow = $null; error = "No visible WeCom main window." }
    }
    $hwnd = New-Object System.IntPtr($winInfo.Hwnd)
    $prevHwnd = [Win32Helper]::GetForegroundWindow()
    try {
        if ([Win32Helper]::IsIconic($hwnd)) { [Win32Helper]::ShowWindow($hwnd, 9) | Out-Null }
        [Win32Helper]::SetForegroundWindow($hwnd) | Out-Null
        Start-Sleep -Milliseconds 140
        [System.Windows.Forms.SendKeys]::SendWait("^f")
        Start-Sleep -Milliseconds 180
        try { [System.Windows.Forms.Clipboard]::SetText($targetGroup) } catch { Set-Clipboard -Value $targetGroup }
        Start-Sleep -Milliseconds 40
        [System.Windows.Forms.SendKeys]::SendWait("^a")
        Start-Sleep -Milliseconds 30
        [System.Windows.Forms.SendKeys]::SendWait("^v")
        Start-Sleep -Milliseconds 450
        [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
        Start-Sleep -Milliseconds 320
    } finally {
        if ($prevHwnd -ne [IntPtr]::Zero -and $prevHwnd -ne $hwnd) {
            Start-Sleep -Milliseconds 50
            [Win32Helper]::SetForegroundWindow($prevHwnd) | Out-Null
        }
    }
    $ocr = Read-WeComViaOcr $winInfo $false
    if ($ocr.ok -and (Test-ChatNameMatch $ocr.headerText $targetGroup)) {
        return [ordered]@{ ok = $true; activeGroup = $ocr.headerText; matchedRow = $targetGroup; error = $null }
    }
    return [ordered]@{ ok = $false; activeGroup = $ocr.headerText; matchedRow = $null; error = "视觉快捷键切群后当前标题为「$($ocr.headerText)」，未匹配「$targetGroup」" }
}

function Invoke-SendTextVisual($winInfo, [string]$targetGroup, [string]$text) {
    $ocr = Read-WeComViaOcr $winInfo $false
    if (-not $ocr.ok -or -not $ocr.layout) {
        return [ordered]@{ ok = $false; method = $null; error = "Visual OCR fallback failed: $($ocr.error)" }
    }
    if ($ocr.headerText -and -not (Test-ChatNameMatch $ocr.headerText $targetGroup)) {
        $sw = Invoke-SwitchGroupVisual $winInfo $targetGroup
        if ($sw.ok) { $ocr = Read-WeComViaOcr $winInfo $false }
    }
    if ($ocr.headerText -and -not (Test-ChatNameMatch $ocr.headerText $targetGroup)) {
        return [ordered]@{ ok = $false; method = $null; error = "Active group is '$($ocr.headerText)', expected '$targetGroup'. Aborted for safety." }
    }

    $lay = $ocr.layout
    $clickX = [int]($winInfo.X + ($lay.ChatLeft + $lay.ChatRight) / 2)
    $clickY = [int]($winInfo.Y + $lay.MsgBottom + (($lay.Height - $lay.MsgBottom) * 0.48))

    $hwnd = New-Object System.IntPtr($winInfo.Hwnd)
    $prevHwnd = [Win32Helper]::GetForegroundWindow()
    try {
        if ([Win32Helper]::IsIconic($hwnd)) { [Win32Helper]::ShowWindow($hwnd, 9) | Out-Null }
        [Win32Helper]::SetForegroundWindow($hwnd) | Out-Null
        Start-Sleep -Milliseconds 130
        [Win32Helper]::LeftClick($clickX, $clickY)
        Start-Sleep -Milliseconds 70
        try { [System.Windows.Forms.Clipboard]::SetText($text) } catch { Set-Clipboard -Value $text }
        Start-Sleep -Milliseconds 40
        [System.Windows.Forms.SendKeys]::SendWait("^v")
        Start-Sleep -Milliseconds 100
        [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
        Start-Sleep -Milliseconds 180
    } finally {
        if ($prevHwnd -ne [IntPtr]::Zero -and $prevHwnd -ne $hwnd) {
            Start-Sleep -Milliseconds 50
            [Win32Helper]::SetForegroundWindow($prevHwnd) | Out-Null
        }
    }
    return [ordered]@{ ok = $true; method = "win_ocr_click_paste_enter"; error = $null }
}

function Invoke-SendFileVisual($winInfo, [string]$targetGroup, [string]$fullPath) {
    $ocr = Read-WeComViaOcr $winInfo $false
    if (-not $ocr.ok -or -not $ocr.layout) {
        return [ordered]@{ ok = $false; method = $null; error = "Visual OCR fallback failed: $($ocr.error)" }
    }
    if ($ocr.headerText -and -not (Test-ChatNameMatch $ocr.headerText $targetGroup)) {
        $sw = Invoke-SwitchGroupVisual $winInfo $targetGroup
        if ($sw.ok) { $ocr = Read-WeComViaOcr $winInfo $false }
    }
    if ($ocr.headerText -and -not (Test-ChatNameMatch $ocr.headerText $targetGroup)) {
        return [ordered]@{ ok = $false; method = $null; error = "Active group is '$($ocr.headerText)', expected '$targetGroup'. Aborted for safety." }
    }

    $lay = $ocr.layout
    $clickX = [int]($winInfo.X + ($lay.ChatLeft + $lay.ChatRight) / 2)
    $clickY = [int]($winInfo.Y + $lay.MsgBottom + (($lay.Height - $lay.MsgBottom) * 0.48))

    $col = New-Object System.Collections.Specialized.StringCollection
    $col.Add($fullPath) | Out-Null
    [System.Windows.Forms.Clipboard]::SetFileDropList($col)

    $hwnd = New-Object System.IntPtr($winInfo.Hwnd)
    $prevHwnd = [Win32Helper]::GetForegroundWindow()
    try {
        if ([Win32Helper]::IsIconic($hwnd)) { [Win32Helper]::ShowWindow($hwnd, 9) | Out-Null }
        [Win32Helper]::SetForegroundWindow($hwnd) | Out-Null
        Start-Sleep -Milliseconds 150
        [Win32Helper]::LeftClick($clickX, $clickY)
        Start-Sleep -Milliseconds 80
        [System.Windows.Forms.SendKeys]::SendWait("^v")
        Start-Sleep -Milliseconds 350
        [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
        Start-Sleep -Milliseconds 250
    } finally {
        if ($prevHwnd -ne [IntPtr]::Zero -and $prevHwnd -ne $hwnd) {
            Start-Sleep -Milliseconds 50
            [Win32Helper]::SetForegroundWindow($prevHwnd) | Out-Null
        }
    }
    return [ordered]@{ ok = $true; method = "win_ocr_filedrop_paste_enter"; error = $null }
}

function Invoke-SwitchGroup([System.Diagnostics.Process]$proc, [string]$targetGroup) {
    $winSearch = Find-WeComMainWindowInfo
    $win = $winSearch.element
    $list = Find-LeftChatList $win
    if (-not $list) {
        if ($winSearch.winInfo) {
            return (Invoke-SwitchGroupVisual $winSearch.winInfo $targetGroup)
        }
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

    $winSearch = Find-WeComMainWindowInfo
    $win = $winSearch.element
    $els = Find-ChatElements $win
    if (-not $els.found -and $winSearch.winInfo) {
        return (Invoke-SendTextVisual $winSearch.winInfo $targetGroup $text)
    }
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
    $winSearch = Find-WeComMainWindowInfo
    $win = $winSearch.element
    $els = Find-ChatElements $win
    if (-not $els.found -and $winSearch.winInfo) {
        return (Invoke-SendFileVisual $winSearch.winInfo $targetGroup $fullPath)
    }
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

    $lastOcrHash = $null
    $isOcrBackend = $false

    function Find-MatchedTarget([string]$actualName) {
        foreach ($tg in $targetGroups) {
            if (Test-ChatNameMatch $actualName $tg) { return $tg }
        }
        return $null
    }

    function Check-ChatMessages([string]$chat, $msgs, [bool]$fromSidebar, [bool]$ocrMode = $false) {
        $msgArr = @($msgs)
        $incoming = @($msgArr | Where-Object { -not $_.isMe })
        $isDM = ($incoming.Count -gt 0 -and -not ($incoming | Where-Object { $_.sender -and -not (Test-ChatNameMatch $_.sender $chat) }))
        $curCounts = Get-CountMap $msgArr

        if (-not $seededChats.ContainsKey($chat)) {
            $seededChats[$chat] = $true
            if ($fromSidebar -and $msgArr.Count -gt 1) {
                $histCounts = Get-CountMap @($msgArr[0..($msgArr.Count - 2)])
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

        $minCheckIdx = if ($ocrMode -and $msgArr.Count -gt 4) { $msgArr.Count - 4 } else { 0 }
        $newMsgs = @()
        for ($idx = $msgArr.Count - 1; $idx -ge $minCheckIdx; $idx--) {
            $m = $msgArr[$idx]; $sig = Get-Signature $m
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
            if ($selfName -and (Test-ChatNameMatch $m.sender $selfName)) { continue }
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
            $startIdx = [Math]::Max(0, $msgArr.Count - 8)
            $recent = @($msgArr[$startIdx..($msgArr.Count - 1)])
            return [ordered]@{ ok = $true; mode = if ($ocrMode) { "win_ocr" } else { "uia" }; chat = $chat; isDirectMessage = $isDM; triggered = [object[]]@($triggered); recent = [object[]]@($recent); error = $null }
        }
        return $null
    }

    function Check-ActiveChat($els, [bool]$fromSidebar) {
        $chat = $els.headerText
        $msgs = @(Parse-Messages $els.messageList $chat)
        return (Check-ChatMessages $chat $msgs $fromSidebar $false)
    }

    $winSearch0 = Find-WeComMainWindowInfo
    if ($winSearch0.element) {
        $win0 = $winSearch0.element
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
        } elseif (-not $els0.found -and $winSearch0.winInfo) {
            $ocr0 = Read-WeComViaOcr $winSearch0.winInfo $false
            if ($ocr0.ok) {
                $isOcrBackend = $true
                $lastOcrHash = $ocr0.msgHash
                $matched0 = Find-MatchedTarget $ocr0.headerText
                if ($matched0 -and -not $seededChats.ContainsKey($matched0)) {
                    $c0 = Get-CountMap @($ocr0.messages)
                    foreach ($sig in $c0.Keys) { $knownCounts["$matched0@@$sig"] = $c0[$sig] }
                    $seededChats[$matched0] = $true
                    Save-WatchState
                }
            }
        }
    }

    try {
        while ($true) {
            $sleepMs = if ($isOcrBackend) { [Math]::Max($pollMs, 800) } else { $pollMs }
            Start-Sleep -Milliseconds $sleepMs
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
            $winSearch = Find-WeComMainWindowInfo
            if (-not $winSearch.element -and -not $winSearch.winInfo) { continue }

            $els = if (-not $isOcrBackend -and $winSearch.element) { Find-ChatElements $winSearch.element } else { [ordered]@{ found = $false; headerText = ""; inputBox = $null } }
            if ($els.found) {
                $win = $winSearch.element
                if ($targetGroups -contains $els.headerText) {
                    $hit = Check-ActiveChat $els $false
                    if ($hit) { Clear-OwnPidFile $pidFile; Write-JsonOut $hit; exit 0 }
                }

                $curOpen = $els.headerText
                $sb = Get-SidebarSignatures $win
                $proc = Get-WeComProcess
                foreach ($name in $sb.Keys) {
                    if (-not ($targetGroups -contains $name)) { continue }
                    if ($name -eq $curOpen) { $knownSidebar[$name] = $sb[$name]; continue }
                    if (-not $knownSidebar.ContainsKey($name)) { $knownSidebar[$name] = $sb[$name]; continue }
                    if ($knownSidebar[$name] -ne $sb[$name]) {
                        $knownSidebar[$name] = $sb[$name]
                        if ($els.inputBox -and ((Get-ElementText $els.inputBox).Trim().Length -gt 0)) { continue }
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
            } elseif ($winSearch.winInfo) {
                # Zero-OCR idle polling via fast pixel-hash diff; runs WinRT OCR only when message pixels change
                $isOcrBackend = $true
                $bmp = $null
                try {
                    $bmp = [Win32Helper]::CaptureWindowBitmap((New-Object System.IntPtr($winSearch.winInfo.Hwnd)))
                    if (-not $bmp) { continue }
                    $lay = [Win32Helper]::AnalyzeLayout($bmp)
                    if ($lay.IsBlank) { continue }
                    if ($null -ne $lastOcrHash -and $lay.MsgAreaHash -eq $lastOcrHash) { continue }
                    $lastOcrHash = $lay.MsgAreaHash
                    $ocr = Read-WeComViaOcrFromBitmap $bmp $lay $false
                    if ($ocr.ok -and $ocr.headerText) {
                        $matchedChat = Find-MatchedTarget $ocr.headerText
                        if ($matchedChat) {
                            $hitOcr = Check-ChatMessages $matchedChat $ocr.messages $false $true
                            if ($hitOcr) { Clear-OwnPidFile $pidFile; Write-JsonOut $hitOcr; exit 0 }
                        }
                    }
                } finally {
                    if ($bmp) { try { $bmp.Dispose() } catch {} }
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
    $fastMode = $ScriptArgs -contains "--fast"
    $issues = @()
    $fixSteps = @()
    $failureReason = $null
    $isAdmin = Test-IsAdmin
    $procs = Get-WeComProcesses
    $running = ($procs.Count -gt 0)
    $winSearch = if ($running) { Find-WeComMainWindowInfo $procs } else { [ordered]@{ found = $false; element = $null; winInfo = $null; pid = $null; mainWindowHidden = $false; hiddenMainWindow = $null; popupWindow = $null; candidates = @() } }
    $pidVal = $winSearch.pid
    $ownerProc = if ($running) {
        $m = $procs | Where-Object { $_.Id -eq $pidVal } | Select-Object -First 1
        if ($m) { $m } else { $procs[0] }
    } else { $null }

    $uacMismatch = $false
    $wecomExePath = $null
    $wecomCmdLine = $null
    $hasForceA11yFlag = $false
    $launchedMinimized = $false

    if ($running -and $ownerProc) {
        try {
            $wecomExePath = [string]$ownerProc.MainModule.FileName
        } catch {
            $uacMismatch = $true
            $failureReason = "uac_mismatch"
            $issues += "Permission mismatch: WXWork.exe appears elevated (Administrator), but current shell is not elevated."
            $fixSteps += "请用「以管理员身份运行」打开终端/Agent，或取消企业微信的「以管理员身份运行」设置，确保两者权限级别一致。"
        }
        if (-not $fastMode -and -not $uacMismatch) {
            try {
                $wecomCmdLine = [string](Get-CimInstance Win32_Process -Filter "ProcessId = $($ownerProc.Id)" -ErrorAction Stop).CommandLine
            } catch {
                try {
                    $wecomCmdLine = [string](Get-WmiObject Win32_Process -Filter "ProcessId = $($ownerProc.Id)" -ErrorAction Stop).CommandLine
                } catch {}
            }
            if ($wecomCmdLine) {
                $hasForceA11yFlag = ($wecomCmdLine -like "*--force-renderer-accessibility*")
                $launchedMinimized = ($wecomCmdLine -like "*-min*")
            }
        }
    } else {
        $failureReason = "wecom_not_running"
        $issues += "WeCom (WXWork.exe) is not running."
        $fixSteps += "请先启动 Windows 端「企业微信」并登录，打开需要监听的群聊窗口。"
    }

    $win = if ($running -and -not $uacMismatch) { $winSearch.element } else { $null }
    $mainWinFound = ($null -ne $win)
    $selectedHwnd = if ($winSearch.winInfo) { [long]$winSearch.winInfo.Hwnd } else { 0 }
    $els = if ($mainWinFound) {
        Find-ChatElements $win $selectedHwnd (-not $fastMode)
    } else {
        [ordered]@{ found = $false; headerText = ""; messageList = $null; inputBox = $null; uiaNodeCount = 0; controlTypeCounts = [ordered]@{}; hasCefNode = $false; editCount = 0; listCount = 0; textCount = 0 }
    }

    $childClasses = @()
    $hasCefChild = [bool]$els.hasCefNode
    if ($mainWinFound -and -not $els.found -and -not $fastMode -and $selectedHwnd -ne 0) {
        try {
            $chWins = @([Win32Helper]::EnumChildWinInfo((New-Object System.IntPtr($selectedHwnd))))
            $seenCls = @{}
            foreach ($cw in $chWins) {
                $cn = [string]$cw.ClassName
                if ($cn -and -not $seenCls.ContainsKey($cn)) {
                    $seenCls[$cn] = $true
                    $childClasses += $cn
                    if ($cn -eq "Chrome_RenderWidgetHostHWND" -or $cn -eq "CefBrowserWindow" -or $cn -eq "Chrome_WidgetWin_1" -or $cn -eq "WXWorkWebViewHostWindow") {
                        $hasCefChild = $true
                    }
                }
            }
        } catch {}
    }

    $backendMode = "uia"
    $ocrFallback = $null
    $ocrError = $null
    $activeGroupVal = if ($els.headerText) { $els.headerText } else { $null }
    $chatElementsReady = [bool]$els.found
    $inputWritableVal = ($null -ne $els.inputBox)
    $chatListVal = @(if ($els.found) { Get-ChatListNames $win } else { @() })
    $sample = @(if ($els.messageList) { Parse-Messages $els.messageList $els.headerText })

    # Automatic WinRT Offline OCR Fallback for DirectUI / WeCom 5.x when UIA exposes 0 chat controls
    if ($mainWinFound -and -not $els.found -and $winSearch.winInfo) {
        $noChatControls = ($els.editCount -eq 0 -and $els.listCount -eq 0 -and $els.textCount -eq 0)
        if ($noChatControls) {
            $ocrFallback = Read-WeComViaOcr $winSearch.winInfo (-not $fastMode)
            if ($ocrFallback.ok -and ($ocrFallback.headerText -or $ocrFallback.messages.Count -gt 0 -or $ocrFallback.chatList.Count -gt 0)) {
                $backendMode = "win_ocr"
                $chatElementsReady = $true
                $inputWritableVal = $true
                $activeGroupVal = if ($ocrFallback.headerText) { $ocrFallback.headerText } else { $null }
                $sample = @($ocrFallback.messages)
                $chatListVal = @($ocrFallback.chatList)
            } else {
                $ocrError = if ($ocrFallback) { $ocrFallback.error } else { "OCR fallback failed" }
            }
        }
    }

    $msgCount = $sample.Count
    $incoming = @($sample | Where-Object { -not $_.isMe })
    $directChat = $null
    if ($incoming.Count -gt 0 -and $activeGroupVal) {
        $directChat = -not ($incoming | Where-Object { $_.sender -and -not (Test-ChatNameMatch $_.sender $activeGroupVal) })
    }

    $exeDisplay = if ($wecomExePath) { $wecomExePath } else { "WXWork.exe" }
    if ($running -and -not $uacMismatch -and -not $mainWinFound) {
        if ($winSearch.mainWindowHidden) {
            $failureReason = "main_window_hidden"
            $hm = $winSearch.hiddenMainWindow
            $popupNote = if ($winSearch.popupWindow) { " (popup '$($winSearch.popupWindow.Title)'/$($winSearch.popupWindow.ClassName) was present)" } else { "" }
            $issues += "WeCom main window (WeWorkWindow, hwnd=$($hm.Hwnd), pid=$($hm.Pid)) exists but is hidden/minimized (Visible=$($hm.Visible), Iconic=$($hm.Iconic))$popupNote."
            $fixSteps += "企业微信主窗口当前被隐藏或最小化在系统托盘（不是未点群聊，常见于开机 -min 自启、关窗口到托盘或公告弹窗抢占句柄）。请点击屏幕右下角任务栏托盘中的企业微信图标，把主聊天窗口显示到桌面上，再重新运行 doctor。"
        } else {
            $failureReason = "main_window_not_found"
            $issues += "WeCom process is running, but no main chat window (WeWorkWindow) was found."
            $fixSteps += "请确认企业微信已完成扫码登录并进入主聊天界面（不要停留在登录窗口或最小化到托盘），再重新运行 doctor。"
        }
    } elseif ($mainWinFound -and -not $chatElementsReady) {
        $noChatControls = ($els.editCount -eq 0 -and $els.listCount -eq 0 -and $els.textCount -eq 0)
        if ($noChatControls -and $ocrError) {
            $failureReason = "ocr_fallback_failed"
            $issues += "WeCom 5.x DirectUI exposes 0 UIA chat controls, and Windows native OCR fallback failed: $ocrError"
            $fixSteps += "1) 确保企业微信主窗口正常显示在桌面上并点开具体聊天页；2) 若提示缺少 OCR 语言包，请在 Windows 设置 → 时间和语言 → 语言 中确认已安装「中文(简体)」，再重新运行 doctor。"
        } elseif ($noChatControls -and $hasCefChild) {
            $failureReason = "cef_accessibility_disabled"
            $issues += "Visible WeCom main window (WeWorkWindow, hwnd=$selectedHwnd) found, but its CEF/Chromium view only exposes Pane nodes (UIA nodes: $($els.uiaNodeCount), Edit/List/Text: 0)."
            $fixSteps += "企业微信主窗口已找到，但 CEF 渲染层未开启无障碍树。请先彻底退出企业微信（右键托盘退出），再用命令重启：`"$exeDisplay`" --force-renderer-accessibility ，登录后点开目标会话，再重新运行 doctor。"
        } elseif ($noChatControls) {
            $failureReason = "directui_no_uia_tree"
            $issues += "Visible WeCom main window (WeWorkWindow, hwnd=$selectedHwnd) found, but UIA exposes only $($els.uiaNodeCount) nodes with 0 Edit/List/Text controls (DirectUI/self-drawn UI not exposing UIA tree)."
            $fixSteps += "企业微信主窗口已定位，但当前 Windows 客户端未向 UIA 暴露内部聊天控件树，且未能从画面中读取到聊天内容。请点进任意具体聊天页后重试 doctor。"
        } else {
            $failureReason = "chat_not_selected"
            $issues += "WeCom main window is readable (UIA nodes: $($els.uiaNodeCount)), but no active chat message list or input box was found."
            $fixSteps += "请切到企业微信左侧「消息」页签，并点击进入任意一个具体群聊或私聊窗口，再重新运行 doctor。"
        }
    }

    $pinfo = Read-PidInfo (Get-DefaultPidFile)
    $watcherRunning = ($null -ne $pinfo -and (Test-PidAlive ([int]$pinfo.pid)))

    $ready = $running -and (-not $uacMismatch) -and $mainWinFound -and $chatElementsReady
    if ($openSettings -and -not $ready -and $mainWinFound -and -not $chatElementsReady) {
        try { Start-Process "ms-settings:easeofaccess" } catch {}
    }

    $outObj = [ordered]@{
        ok = $true
        ready = $ready
        mode = $backendMode
        failureReason = $failureReason
        os = "Windows $([System.Environment]::OSVersion.VersionString)"
        powershell = $PSVersionTable.PSVersion.ToString()
        version = $TOOL_VERSION
        isElevated = $isAdmin
        uacMismatch = $uacMismatch
        wecomRunning = $running
        wecomPid = $pidVal
        wecomExePath = $wecomExePath
        hasForceA11yFlag = $hasForceA11yFlag
        mainWindowFound = $mainWinFound
        mainWindowHidden = [bool]$winSearch.mainWindowHidden
        windowInfo = Format-WinInfoSummary $winSearch.winInfo
        hiddenMainWindow = Format-WinInfoSummary $winSearch.hiddenMainWindow
        uiaNodeCount = $els.uiaNodeCount
        chatElementsFound = $chatElementsReady
        activeGroup = $activeGroupVal
        isDirectMessage = $directChat
        messageCount = $msgCount
        inputWritable = $inputWritableVal
        chatList = [object[]]@($chatListVal)
        watcherRunning = $watcherRunning
        issues = [object[]]@($issues)
        fixSteps = [object[]]@($fixSteps)
    }
    if ($backendMode -eq "win_ocr" -and $ocrFallback) {
        $outObj["ocrLanguage"] = $ocrFallback.ocrLanguage
        if ($ocrFallback.layout) {
            $outObj["layout"] = [ordered]@{
                width = $ocrFallback.layout.Width
                height = $ocrFallback.layout.Height
                chatLeft = $ocrFallback.layout.ChatLeft
                chatRight = $ocrFallback.layout.ChatRight
                headerBottom = $ocrFallback.layout.HeaderBottom
                msgBottom = $ocrFallback.layout.MsgBottom
            }
        }
    }
    if (-not $ready -and -not $fastMode) {
        if ($ocrError) { $outObj["ocrError"] = $ocrError }
        $outObj["controlTypeCounts"] = $els.controlTypeCounts
        $outObj["childWindowClasses"] = [object[]]@($childClasses)
        $outObj["candidateWindows"] = [object[]]@($winSearch.candidates)
    }
    Write-JsonOut $outObj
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
        $winSearch = Find-WeComMainWindowInfo
        $win = $winSearch.element
        $els = Find-ChatElements $win
        if (-not $els.found) {
            if ($winSearch.winInfo) {
                $ocr = Read-WeComViaOcr $winSearch.winInfo $false
                if ($ocr.ok) {
                    Write-JsonOut ([ordered]@{ ok = $true; mode = "win_ocr"; activeGroup = $ocr.headerText; messages = [object[]]@($ocr.messages); inputValue = ""; error = $null })
                    exit 0
                }
                Write-JsonOut ([ordered]@{ ok = $false; activeGroup = $null; messages = @(); inputValue = $null; error = "UIA failed and OCR fallback failed: $($ocr.error)" })
                exit 1
            }
            Write-JsonOut ([ordered]@{ ok = $false; activeGroup = $null; messages = @(); inputValue = $null; error = "Could not locate chat elements. Run doctor first." })
            exit 1
        }
        $msgs = @(Parse-Messages $els.messageList $els.headerText)
        $inp = Get-ElementText $els.inputBox
        Write-JsonOut ([ordered]@{ ok = $true; mode = "uia"; activeGroup = $els.headerText; messages = [object[]]@($msgs); inputValue = $inp; error = $null })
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
