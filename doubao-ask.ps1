param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string]$Prompt,

    [int]$TimeoutSec = 180,
    [int]$StableMs = 3500,
    [switch]$NoRestoreFocus,
    [switch]$DebugTrace
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms

if (-not ('DoubaoAsk.Native' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace DoubaoAsk {
    public static class Native {
        [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
        [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
        [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
        [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
        [DllImport("user32.dll")] public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);
        [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
        [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
        [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, IntPtr lpdwProcessId);
        public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
        [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, System.Text.StringBuilder text, int count);
        [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
        [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
        public static uint WindowPid(IntPtr hWnd) { uint pid; GetWindowThreadProcessId(hWnd, out pid); return pid; }
        public static IntPtr FindMainWindow(int[] pids) {
            IntPtr found = IntPtr.Zero; int bestScore = 0;
            EnumWindows(delegate(IntPtr hWnd, IntPtr lParam) {
                if (!IsWindowVisible(hWnd)) return true;
                uint pid; GetWindowThreadProcessId(hWnd, out pid);
                if (Array.IndexOf(pids, (int)pid) < 0) return true;
                var sb = new System.Text.StringBuilder(512);
                GetWindowText(hWnd, sb, sb.Capacity);
                string title = sb.ToString();
                if (string.IsNullOrWhiteSpace(title)) return true;
                int score = title.Contains("豆包") ? 100 + title.Length : 10 + title.Length;
                if (score > bestScore) { bestScore = score; found = hWnd; }
                return true;
            }, IntPtr.Zero);
            return found;
        }
    }
}
'@
}

$pttModule = Join-Path $PSScriptRoot 'GamepadPttBridge.psm1'
if (-not (Test-Path -LiteralPath $pttModule)) { throw "Doubao UIA helper module missing: $pttModule" }
Import-Module $pttModule -Force -DisableNameChecking

[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$script:TraceEnabled = [bool]$DebugTrace
function Trace([string]$Message) {
    if ($script:TraceEnabled) { [Console]::Error.WriteLine('[doubao-ask] ' + $Message) }
}

function Get-DoubaoProcess {
    $all = @(Get-Process -Name 'Doubao' -ErrorAction SilentlyContinue)
    if ($all.Count -eq 0) { throw 'Doubao.exe is not running. Start and sign in to the Doubao client first.' }
    [int[]]$pids = @($all | ForEach-Object { [int]$_.Id })
    $mainHwnd = [DoubaoAsk.Native]::FindMainWindow($pids)
    if ($mainHwnd -eq [IntPtr]::Zero) { throw 'Doubao desktop main window was not found. Start and sign in to the Doubao client first.' }
    $ownerPid = [int][DoubaoAsk.Native]::WindowPid($mainHwnd)
    return [pscustomobject]@{ Id = $ownerPid; MainWindowHandle = $mainHwnd }
}

function Get-RootElement([IntPtr]$Hwnd) {
    $el = [System.Windows.Automation.AutomationElement]::FromHandle($Hwnd)
    if (-not $el) { throw 'Could not attach to the Doubao window through UI Automation.' }
    return $el
}

function Get-DoubaoTranscript($Root) {
    $docCond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Document)
    $doc = $Root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $docCond)
    if (-not $doc) { return $null }
    $tp = $null
    if ($doc.TryGetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern, [ref]$tp)) {
        return [string]$tp.DocumentRange.GetText(-1)
    }
    return $null
}

function Test-Generating($Root) {
    try {
        $btnCond = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Button)
        $buttons = $Root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $btnCond)
        for ($i = 0; $i -lt $buttons.Count; $i++) {
            $b = $buttons.Item($i)
            try {
                $name = ([string]$b.Current.Name).Trim()
                if ($name -match '停止|Stop generating' -and -not $b.Current.IsOffscreen) { return $true }
            } catch { }
        }
    } catch { }
    return $false
}

function Set-TargetForeground([IntPtr]$Hwnd, [int]$ProcessId) {
    if ([DoubaoAsk.Native]::IsIconic($Hwnd)) { [void][DoubaoAsk.Native]::ShowWindow($Hwnd, 9) }
    if ([DoubaoAsk.Native]::GetForegroundWindow() -eq $Hwnd) { return $true }
    [void][DoubaoAsk.Native]::BringWindowToTop($Hwnd)
    [void][DoubaoAsk.Native]::SetForegroundWindow($Hwnd)
    Start-Sleep -Milliseconds 180
    if ([DoubaoAsk.Native]::GetForegroundWindow() -eq $Hwnd) { return $true }

    try {
        $shell = New-Object -ComObject WScript.Shell
        [void]$shell.AppActivate($ProcessId)
        Start-Sleep -Milliseconds 250
        if ([DoubaoAsk.Native]::GetForegroundWindow() -eq $Hwnd) { return $true }
    } catch { }

    $foreground = [DoubaoAsk.Native]::GetForegroundWindow()
    $currentThread = [DoubaoAsk.Native]::GetCurrentThreadId()
    $foregroundThread = [DoubaoAsk.Native]::GetWindowThreadProcessId($foreground, [IntPtr]::Zero)
    [void][DoubaoAsk.Native]::AttachThreadInput($currentThread, $foregroundThread, $true)
    try {
        [void][DoubaoAsk.Native]::BringWindowToTop($Hwnd)
        [void][DoubaoAsk.Native]::SetForegroundWindow($Hwnd)
        Start-Sleep -Milliseconds 200
    } finally {
        [void][DoubaoAsk.Native]::AttachThreadInput($currentThread, $foregroundThread, $false)
    }
    return ([DoubaoAsk.Native]::GetForegroundWindow() -eq $Hwnd)
}

function Send-KeyChord([byte]$Modifier, [byte]$Key) {
    [DoubaoAsk.Native]::keybd_event($Modifier, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 25
    [DoubaoAsk.Native]::keybd_event($Key, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 30
    [DoubaoAsk.Native]::keybd_event($Key, 0, 2, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 25
    [DoubaoAsk.Native]::keybd_event($Modifier, 0, 2, [UIntPtr]::Zero)
}

function Normalize-ForCompare([string]$Text) {
    if ($null -eq $Text) { return '' }
    return (($Text -replace '\r|\n', ' ') -replace '\s+', ' ').Trim()
}

function Clean-ResponseText([string]$Raw) {
    if ($null -eq $Raw) { return '' }
    $nl = [string][char]10
    $s = $Raw -replace '\r', ''
    $s = $s -replace ([string][char]0xFFFC), ''
    $s = $s -replace ([string][char]0x200B), ''
    $lines = @($s -split '\n')
    $kept = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        $t = $line.Trim()
        if (-not $t) { continue }
        if ($t -match '^(共用时|用时|耗时|思考用时|搜索用时)\s+[\d.]+\s*秒$') { continue }
        if ($t -match '^已(思考|用时|完成)\s+[\d.]+\s*秒$') { continue }
        if ($t -match '^(正在工作中|正在工作|正在思考|正在搜索|正在生成|正在分析|正在执行|正在处理|搜索中|思考中|生成中|Working|Thinking|Searching)$') { continue }
        if ($t -match '^(消耗|本次消耗|共用消耗)\s+[¥￥]?\s*[\d.,]+\s*元?$') { break }
        # 新版客户端在回答尾部追加操作栏/猜你想问/底部技能入口；只在确认后方还有这些界面文字时截断，
        # 避免把回答正文里恰好单独成行的“免费”误删。
        if ($t -eq '免费') {
            $tailHasChrome = $false
            for ($k = $i + 1; $k -lt $lines.Count; $k++) {
                $later = $lines[$k].Trim()
                if ($later -match '^(对话|快速|PPT 生成|图片生成|帮我写作|视频生成|录音转写|音乐生成|更多技能|Notifications alt\+T)$') { $tailHasChrome = $true; break }
            }
            if ($tailHasChrome) { break }
        }
        if ($t -match '^(AI 生成可能有误.*|内容由AI生成.*|Notifications alt\+T)$') { break }
        if ($t -eq '工作' -or $t -eq '本地运行') {
            $next = @()
            for ($j = $i + 1; $j -lt $lines.Count; $j++) { $u = $lines[$j].Trim(); if ($u) { $next += $u; if ($next.Count -ge 3) { break } } }
            if ($next.Count -ge 2 -and $next[0] -eq '本地运行' -and $next[1] -eq '项目') { break }
            if ($t -eq '工作' -and $next.Count -ge 2 -and $next[0] -eq '项目' -and $next[1] -eq '技能·插件') { break }
        }
        [void]$kept.Add($line.TrimEnd())
    }
    return (($kept -join $nl).Trim())
}

$proc = Get-DoubaoProcess
$hwnd = [IntPtr]$proc.MainWindowHandle
Trace "target pid=$($proc.Id) hwnd=$hwnd"
$previousForeground = [DoubaoAsk.Native]::GetForegroundWindow()
$clipboardBackup = $null
$clipboardTouched = $false
$exitCode = 1

try {
    try {
        $orig = [System.Windows.Forms.Clipboard]::GetDataObject()
        if ($orig) {
            $clipboardBackup = New-Object System.Windows.Forms.DataObject
            foreach ($fmt in $orig.GetFormats($false)) {
                try { $clipboardBackup.SetData($fmt, $orig.GetData($fmt, $false)) } catch { }
            }
        }
    } catch { Trace "clipboard backup skipped: $($_.Exception.Message)" }

    if (-not (Set-TargetForeground -Hwnd $hwnd -ProcessId $proc.Id)) { throw 'Could not bring the Doubao window to the foreground.' }
    Start-Sleep -Milliseconds 250

    $root = Get-RootElement $hwnd
    $composer = Find-TargetComposer -RootElement $root -Kind 'Doubao'
    if (-not $composer) { throw 'Doubao input box (doc_editor) was not found. Make sure the main chat view is open.' }
    $draft = Read-ComposerText -Element $composer
    if (-not [string]::IsNullOrWhiteSpace($draft)) {
        throw "Doubao input box already contains an unsent draft ($($draft.Length) characters). Send or clear it first; this bridge will not overwrite drafts."
    }

    $baseline = Get-DoubaoTranscript $root
    if ($null -eq $baseline) { throw 'Could not read the Doubao conversation text baseline.' }
    Trace "baseline transcript chars=$($baseline.Length)"

    if (-not (Set-ComposerFocus -Composer $composer)) { throw 'Could not focus the Doubao input box.' }
    Start-Sleep -Milliseconds 180
    [System.Windows.Forms.Clipboard]::SetText($Prompt)
    $clipboardTouched = $true
    Start-Sleep -Milliseconds 120
    Send-KeyChord -Modifier 0x11 -Key 0x56
    Trace 'pasted prompt with Ctrl+V'

    $expected = Normalize-ForCompare $Prompt
    $pasted = $false
    $pasteDeadline = (Get-Date).AddSeconds(5)
    while ((Get-Date) -lt $pasteDeadline) {
        Start-Sleep -Milliseconds 150
        $rootNow = Get-RootElement $hwnd
        $composerNow = Find-TargetComposer -RootElement $rootNow -Kind 'Doubao'
        $current = Normalize-ForCompare (Read-ComposerText -Element $composerNow)
        if ($current -eq $expected) { $pasted = $true; break }
    }
    if (-not $pasted) { throw 'Prompt did not appear intact in the Doubao input box; nothing was sent.' }

    [DoubaoAsk.Native]::keybd_event(0x0D, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 35
    [DoubaoAsk.Native]::keybd_event(0x0D, 0, 2, [UIntPtr]::Zero)
    Trace 'sent Enter'

    $sent = $false
    $sendDeadline = (Get-Date).AddSeconds(6)
    while ((Get-Date) -lt $sendDeadline) {
        Start-Sleep -Milliseconds 150
        $rootNow = Get-RootElement $hwnd
        $composerNow = Find-TargetComposer -RootElement $rootNow -Kind 'Doubao'
        $left = Normalize-ForCompare (Read-ComposerText -Element $composerNow)
        if ([string]::IsNullOrEmpty($left)) { $sent = $true; break }
    }
    if (-not $sent) { throw 'The input box was not cleared after Enter; message may not have been sent.' }

    $needle = $Prompt.Trim()
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $lastSuffix = ''
    $stableSince = $null
    $sawNewMessage = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 300
        $rootNow = Get-RootElement $hwnd
        $text = Get-DoubaoTranscript $rootNow
        if ($null -eq $text) { continue }
        $idx = $text.LastIndexOf($needle, [System.StringComparison]::Ordinal)
        if ($idx -lt 0) {
            $flatText = ($text -replace '\r|\n', ' ')
            $flatNeedle = ($needle -replace '\r|\n', ' ')
            $flatIdx = $flatText.LastIndexOf($flatNeedle, [System.StringComparison]::Ordinal)
            if ($flatIdx -lt 0) { continue }
            $suffix = $flatText.Substring($flatIdx + $flatNeedle.Length)
        } else {
            $suffix = $text.Substring($idx + $needle.Length)
        }
        $sawNewMessage = $true
        $trimmed = $suffix.Trim()
        $candidate = Clean-ResponseText $trimmed
        $generating = Test-Generating $rootNow
        if ($candidate.Length -eq 0) { $generating = $true }
        elseif ($candidate -match '^(正在|思考中|搜索中|生成中|执行中|分析中|处理中|运行中)') { $generating = $true }
        if ($trimmed.Length -gt 0 -and -not $generating) {
            if ($candidate -eq $lastSuffix) {
                if (-not $stableSince) { $stableSince = Get-Date }
                elseif (((Get-Date) - $stableSince).TotalMilliseconds -ge $StableMs) { break }
            } else {
                $lastSuffix = $candidate
                $stableSince = $null
                Trace "response chars=$($candidate.Length) generating=false"
            }
        } else {
            if ($candidate -ne $lastSuffix) { Trace "response chars=$($candidate.Length) generating=$generating" }
            $lastSuffix = $candidate
            $stableSince = $null
        }
    }

    if ((Get-Date) -ge $deadline) {
        if ($sawNewMessage -and $lastSuffix.Length -gt 0) {
            [Console]::Error.WriteLine('[doubao-ask] Timed out waiting for stability; returning the latest partial text.')
            $result = Clean-ResponseText $lastSuffix
            [Console]::Out.WriteLine($result)
            $exitCode = 4
        } else {
            throw "Timed out after $TimeoutSec seconds without a readable Doubao reply."
        }
    } else {
        $result = Clean-ResponseText $lastSuffix
        if (-not $result) { throw 'Doubao reply was empty after stabilization.' }
        [Console]::Out.WriteLine($result)
        $exitCode = 0
    }
} catch {
    [Console]::Error.WriteLine('[doubao-ask] ' + $_.Exception.Message)
    $exitCode = 1
} finally {
    if ($clipboardTouched) {
        try {
            if ($clipboardBackup) { [System.Windows.Forms.Clipboard]::SetDataObject($clipboardBackup, $true) }
            else { [System.Windows.Forms.Clipboard]::Clear() }
        } catch { try { [System.Windows.Forms.Clipboard]::Clear() } catch { } }
    }
    if (-not $NoRestoreFocus -and $previousForeground -ne [IntPtr]::Zero -and $previousForeground -ne $hwnd) {
        try { [void][DoubaoAsk.Native]::SetForegroundWindow($previousForeground) } catch { }
    }
}
exit $exitCode
