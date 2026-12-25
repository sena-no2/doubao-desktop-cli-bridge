Set-StrictMode -Version 2.0

# 豆包 / ChatGPT 前台白名单手柄 A 键语音桥。
# 只使用 XInput 轮询、系统快捷键和 UIA 只读文本校验；不注入 DSH，也不修改目标客户端文件。

if (-not ('GamepadDesktopPtt.Win32' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace GamepadDesktopPtt {
    public static class Win32 {
        [DllImport("user32.dll")]
        public static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll", SetLastError = true)]
        public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

        [DllImport("user32.dll")]
        public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);

        [DllImport("user32.dll")]
        public static extern IntPtr SendMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);

        [DllImport("user32.dll")]
        public static extern IntPtr WindowFromPoint(POINT Point);

        [DllImport("xinput1_4.dll")]
        public static extern uint XInputGetState(int dwUserIndex, IntPtr pState);

        [StructLayout(LayoutKind.Sequential)]
        public struct POINT {
            public int X;
            public int Y;
        }
    }
}
'@
}

$script:LogPath = $null

function Get-DefaultConfig {
    return [ordered]@{
        PollMs = 40
        MinHoldMs = 260
        MaxHoldMs = 120000
        ReleaseCooldownMs = 450
        TranscriptionTimeoutMs = 14000
        StableTextMs = 750
        AutoSend = $true
        # WindowsH：通用 Windows 语音输入 Win+H；DoubaoImeHoldRightAlt：本机安装豆包输入法后的长按右 Alt 模式。
        DictationMode = 'WindowsH'
        EnableNavigation = $true
        EnableStop = $true
        GamepadAButtonMask = 4096
        GamepadBButtonMask = 8192
        DoubaoStopEscapeCount = 2
        ChatGptStopEscapeCount = 1
        StopEscapeIntervalMs = 130
        DpadUpMask = 1
        DpadDownMask = 2
        DpadLeftMask = 4
        DpadRightMask = 8
        NavRepeatInitialMs = 350
        NavRepeatIntervalMs = 180
        DoubaoWheelDelta = 120
        DoubaoWheelTicksPerPage = 7
        DoubaoWheelTickDelayMs = 25
        DoubaoJumpWheelTicks = 25
        ControllerIndexes = @(0, 1, 2, 3)
        BlockedProcessNames = @('DeepSeek Harness')
        Targets = @(
            [ordered]@{
                Kind = 'Doubao'
                ProcessNames = @('Doubao')
            },
            [ordered]@{
                Kind = 'ChatGPT'
                ProcessNames = @('ChatGPT')
            }
        )
    }
}

function Import-BridgeConfig {
    param([string]$Path)

    $config = Get-DefaultConfig
    if ($Path -and (Test-Path -LiteralPath $Path)) {
        $json = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($prop in $json.PSObject.Properties) {
            $config[$prop.Name] = $prop.Value
        }
    }
    return [pscustomobject]$config
}

function Write-BridgeLog {
    param(
        [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'DEBUG')]
        [string]$Level = 'INFO'
    )

    if (-not $script:LogPath) { return }
    try {
        $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Level, $Message
        Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
    } catch { }
}

function ConvertTo-NormalizedComposerText {
    param([string]$Text)

    if ($null -eq $Text) { return '' }
    $text = $Text -replace "`r|`n", ' '
    $text = $text -replace '\s+', ' '
    $text = $text.Trim()

    # Chromium 无障碍树在空编辑器里也可能把 placeholder 暴露成 TextPattern 文本。
    if ($text -match '^(发消息或创建任务.*|发消息或按住空格说话.*|把任务交给豆包工作.*|使用 ChatGPT 工作.*|和 Codex 一起工作.*)$') {
        return ''
    }
    return $text.Trim()
}

function Test-TranscriptChanged {
    param(
        [string]$Current,
        [string]$Baseline
    )

    if ([string]::IsNullOrWhiteSpace($Current)) { return $false }
    return ($Current -ne $Baseline)
}

function Get-ForegroundTarget {
    param($Config)

    $hwnd = [GamepadDesktopPtt.Win32]::GetForegroundWindow()
    if ($hwnd -eq [IntPtr]::Zero) { return $null }

    $processId = [uint32]0
    [void][GamepadDesktopPtt.Win32]::GetWindowThreadProcessId($hwnd, [ref]$processId)
    if ($processId -eq 0) { return $null }

    $process = $null
    try { $process = Get-Process -Id ([int]$processId) -ErrorAction Stop } catch { return $null }
    $processName = [string]$process.ProcessName

    foreach ($blocked in $Config.BlockedProcessNames) {
        if ($processName -ieq [string]$blocked) { return $null }
    }

    $kind = $null
    foreach ($target in $Config.Targets) {
        foreach ($name in $target.ProcessNames) {
            if ($processName -ieq [string]$name) {
                $kind = [string]$target.Kind
                break
            }
        }
        if ($kind) { break }
    }
    if (-not $kind) { return $null }

    $element = $null
    try {
        Add-Type -AssemblyName UIAutomationClient -ErrorAction Stop
        Add-Type -AssemblyName UIAutomationTypes -ErrorAction Stop
        $element = [System.Windows.Automation.AutomationElement]::FromHandle($hwnd)
    } catch {
        Write-BridgeLog "UIA init failed: $($_.Exception.Message)" 'ERROR'
        return $null
    }
    if (-not $element) { return $null }

    return [pscustomobject]@{
        Hwnd = $hwnd
        ProcessId = [int]$processId
        ProcessName = $processName
        Kind = $kind
        Element = $element
    }
}

function Test-ElementUsableForComposer {
    param($Element)

    if (-not $Element) { return $false }
    try {
        $c = $Element.Current
        $r = $c.BoundingRectangle
        if ([double]::IsNaN($r.X) -or [double]::IsInfinity($r.X) -or
            [double]::IsNaN($r.Y) -or [double]::IsInfinity($r.Y)) { return $false }
        if ($r.Width -lt 180 -or $r.Height -lt 14) { return $false }
        if (-not $c.IsEnabled) { return $false }

        $valuePattern = $null
        $textPattern = $null
        $hasValue = $Element.TryGetCurrentPattern(
            [System.Windows.Automation.ValuePattern]::Pattern, [ref]$valuePattern)
        $hasText = $Element.TryGetCurrentPattern(
            [System.Windows.Automation.TextPattern]::Pattern, [ref]$textPattern)
        return ($hasValue -or $hasText)
    } catch {
        return $false
    }
}

function Find-TargetComposer {
    param(
        [System.Windows.Automation.AutomationElement]$RootElement,
        [string]$Kind
    )

    if (-not $RootElement) { return $null }

    # 豆包桌面端 2.41.x：doc_editor 内的 ProseMirror 节点支持 TextPattern。
    if ($Kind -eq 'Doubao') {
        try {
            $idCondition = New-Object System.Windows.Automation.PropertyCondition(
                [System.Windows.Automation.AutomationElement]::AutomationIdProperty,
                'doc_editor')
            $byId = $RootElement.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $idCondition)
            if ($byId) { return $byId }
        } catch { }

        # 豆包桌面端新版：外层容器 Name=doc_editor（AutomationId 已改为 input-engine-container），
        # 真正支持 TextPattern 的是里面的 tiptap/ProseMirror 可编辑节点。
        try {
            $nameCondition = New-Object System.Windows.Automation.PropertyCondition(
                [System.Windows.Automation.AutomationElement]::NameProperty,
                'doc_editor')
            $containerByName = $RootElement.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $nameCondition)
            if ($containerByName) {
                $innerNodes = $containerByName.FindAll(
                    [System.Windows.Automation.TreeScope]::Descendants,
                    [System.Windows.Automation.Condition]::TrueCondition)
                for ($j = 0; $j -lt $innerNodes.Count; $j++) {
                    $candidate = $innerNodes.Item($j)
                    if (-not (Test-ElementUsableForComposer $candidate)) { continue }
                    $candidateProps = $candidate.Current
                    $candidateClass = [string]$candidateProps.ClassName
                    $candidateType = $candidateProps.ControlType.ProgrammaticName
                    if ($candidateClass -match 'ProseMirror|tiptap' -or $candidateType -eq 'ControlType.Edit') {
                        return $candidate
                    }
                }
            }
        } catch { }
    }

    $best = $null
    $bestScore = -1.0
    try {
        $rootRect = $RootElement.Current.BoundingRectangle
        $all = $RootElement.FindAll(
            [System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)

        for ($i = 0; $i -lt $all.Count; $i++) {
            $element = $all.Item($i)
            if (-not (Test-ElementUsableForComposer $element)) { continue }

            $c = $element.Current
            $r = $c.BoundingRectangle
            $className = [string]$c.ClassName
            $controlType = $c.ControlType.ProgrammaticName
            $isEditorClass = ($className -match 'ProseMirror|tiptap|composer|editor')
            $isEditControl = ($controlType -eq 'ControlType.Edit')

            if (-not $isEditorClass -and -not $isEditControl) { continue }
            if ($r.Top -lt ($rootRect.Bottom - 280)) { continue }

            $score = ($r.Width * $r.Height) + $r.Top
            if ($isEditorClass) { $score += 100000 }
            if ($c.AutomationId -match 'doc_editor|composer|prompt|input') { $score += 50000 }
            if ($score -gt $bestScore) {
                $bestScore = $score
                $best = $element
            }
        }
    } catch {
        Write-BridgeLog "composer scan failed: $($_.Exception.Message)" 'ERROR'
    }

    return $best
}

function Read-ComposerText {
    param($Element)

    if (-not $Element) { return $null }
    try {
        $valuePattern = $null
        if ($Element.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$valuePattern)) {
            return ConvertTo-NormalizedComposerText $valuePattern.Current.Value
        }

        $textPattern = $null
        if ($Element.TryGetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern, [ref]$textPattern)) {
            return ConvertTo-NormalizedComposerText ($textPattern.DocumentRange.GetText(8000))
        }
    } catch {
        Write-BridgeLog "composer read failed: $($_.Exception.Message)" 'DEBUG'
    }
    return $null
}

function Find-ConversationScroll {
    param(
        [System.Windows.Automation.AutomationElement]$RootElement,
        [string]$Kind
    )

    if (-not $RootElement) { return $null }

    $best = $null
    $bestScore = -1.0
    try {
        $rootRect = $RootElement.Current.BoundingRectangle
        $all = $RootElement.FindAll(
            [System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)

        for ($i = 0; $i -lt $all.Count; $i++) {
            $element = $all.Item($i)
            $scrollPattern = $null
            if (-not $element.TryGetCurrentPattern(
                    [System.Windows.Automation.ScrollPattern]::Pattern, [ref]$scrollPattern)) {
                continue
            }

            try {
                if (-not $scrollPattern.Current.VerticallyScrollable) { continue }
                $c = $element.Current
                $r = $c.BoundingRectangle
                if ([double]::IsNaN($r.X) -or [double]::IsInfinity($r.X) -or
                    [double]::IsNaN($r.Y) -or [double]::IsInfinity($r.Y)) { continue }
                if ($r.Width -lt 300 -or $r.Height -lt 250) { continue }
                if ($r.Bottom -gt ($rootRect.Bottom - 40) -and $r.Height -lt 320) { continue }

                $className = [string]$c.ClassName
                $automationId = [string]$c.AutomationId
                $elementHaystack = "$className $automationId $([string]$c.Name)"

                # 豆包工作右侧“对话摘要/任务进度/产物”固定栏也是 ScrollPattern，且类名同样带 scrollContent。
                # 主消息区在当前版本不暴露 ScrollPattern，不能让右侧窄栏靠面积和 scroll 类名赢得评分。
                if ($elementHaystack -match '(?i)summaryContent|newSummary|fixedPanel|rightPanel|sidePanel|artifactPanel') {
                    continue
                }
                if ($Kind -eq 'Doubao') {
                    $rightPanelBoundary = $rootRect.X + ($rootRect.Width * 0.76)
                    if ($r.Width -lt 500 -or $r.X -ge $rightPanelBoundary) { continue }
                }

                $score = ($r.Width * $r.Height)
                if ($className -match 'scroll|conversation|message|thread|chat') { $score += 500000 }
                if ($automationId -match 'scroll|conversation|message|thread|chat') { $score += 250000 }
                if ($Kind -eq 'ChatGPT' -and $className -match 'thread-scroll-container') { $score += 1000000 }

                if ($score -gt $bestScore) {
                    $bestScore = $score
                    $best = $element
                }
            } catch { }
        }
    } catch {
        Write-BridgeLog "conversation scroll scan failed: $($_.Exception.Message)" 'DEBUG'
    }

    return $best
}

function Get-DoubaoMainPoint {
    param(
        $RootElement,
        $Composer
    )

    if (-not $RootElement) { return $null }

    try {
        $rootRect = $RootElement.Current.BoundingRectangle
        $chosenRect = $null
        $chosenArea = [double]::MaxValue

        if ($Composer) {
            $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
            $node = $Composer

            # 从输入框向上找“中间对话列”：它通常是宽度 700~1300、高度接近消息区的容器。
            # 不选最外层 ChatPage，避免几何中心在不同分栏比例下漂到右侧摘要栏。
            for ($depth = 0; $depth -lt 12 -and $node; $depth++) {
                $r = $node.Current.BoundingRectangle
                $valid = -not ([double]::IsNaN($r.X) -or [double]::IsInfinity($r.X) -or
                    [double]::IsNaN($r.Y) -or [double]::IsInfinity($r.Y))
                $centralEnough = ($r.X -lt ($rootRect.Right - 350)) -and
                    ($r.Right -gt ($rootRect.X + 300))
                if ($valid -and $r.Width -ge 500 -and $r.Height -ge 350 -and $centralEnough) {
                    $area = [double]$r.Width * [double]$r.Height
                    if ($area -lt $chosenArea) {
                        $chosenArea = $area
                        $chosenRect = $r
                    }
                }
                $node = $walker.GetParent($node)
            }
        }

        if (-not $chosenRect -and $Composer) {
            $chosenRect = $Composer.Current.BoundingRectangle
        }

        if ($chosenRect) {
            $x = $chosenRect.X + ($chosenRect.Width * 0.52)
            $y = $chosenRect.Y + ([Math]::Min(520.0, $chosenRect.Height * 0.52))
        } else {
            $x = $rootRect.X + ($rootRect.Width * 0.48)
            $y = $rootRect.Y + ($rootRect.Height * 0.52)
        }

        # 输入框上方才是消息列表；如果祖先选择落到输入条本身，也把落点夹到输入条上方。
        if ($Composer) {
            $composerTop = $Composer.Current.BoundingRectangle.Top
            if (-not [double]::IsNaN($composerTop)) {
                $y = [Math]::Min($y, $composerTop - 70)
            }
        }

        $rightSafeBoundary = $rootRect.X + ($rootRect.Width * 0.76)
        $x = [Math]::Min($x, $rightSafeBoundary - 80)
        $x = [Math]::Max($x, $rootRect.X + 120)
        $y = [Math]::Max($y, $rootRect.Y + 120)
        $y = [Math]::Min($y, $rootRect.Bottom - 190)

        if ([double]::IsNaN($x) -or [double]::IsInfinity($x) -or
            [double]::IsNaN($y) -or [double]::IsInfinity($y)) {
            return $null
        }

        return [pscustomobject]@{ X = [int][Math]::Round($x); Y = [int][Math]::Round($y) }
    } catch {
        Write-BridgeLog "doubao main point failed: $($_.Exception.Message)" 'DEBUG'
        return $null
    }
}

function Send-WheelAtPoint {
    param(
        [int]$X,
        [int]$Y,
        [int]$Delta,
        [int]$Ticks,
        [int]$DelayMs = 25
    )

    if ($Ticks -le 0 -or $Delta -eq 0) { return }

    $point = New-Object GamepadDesktopPtt.Win32+POINT
    $point.X = $X
    $point.Y = $Y

    $hwnd = [GamepadDesktopPtt.Win32]::WindowFromPoint($point)
    if ($hwnd -eq [IntPtr]::Zero) {
        $hwnd = [GamepadDesktopPtt.Win32]::GetForegroundWindow()
    }
    if ($hwnd -eq [IntPtr]::Zero) { return }

    $lParam = [IntPtr](($Y -shl 16) -bor ($X -band 0xFFFF))
    $wParam = [IntPtr]($Delta -shl 16)

    for ($i = 0; $i -lt $Ticks; $i++) {
        [void][GamepadDesktopPtt.Win32]::SendMessage($hwnd, 0x020A, $wParam, $lParam)
        if ($DelayMs -gt 0 -and $i -lt ($Ticks - 1)) {
            Start-Sleep -Milliseconds $DelayMs
        }
    }
}

function Find-DoubaoLatestControl {
    param($RootElement)

    if (-not $RootElement) { return $null }

    try {
        $idCondition = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::AutomationIdProperty,
            'to-bottom-button')
        $byId = $RootElement.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $idCondition)
        if ($byId) {
            $c = $byId.Current
            $r = $c.BoundingRectangle
            $className = [string]$c.ClassName
            $hiddenByClass = $className -match '(?i)(^|\s)hidden([-_]|\s|$)|invisible|display-none'
            $usable = $c.IsEnabled -and -not $c.IsOffscreen -and -not $hiddenByClass -and
                $r.Width -ge 20 -and $r.Height -ge 20
            $invokePattern = $null
            if ($usable -and $byId.TryGetCurrentPattern(
                    [System.Windows.Automation.InvokePattern]::Pattern, [ref]$invokePattern)) {
                return $byId
            }
        }

        $all = $RootElement.FindAll(
            [System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)
        for ($i = 0; $i -lt $all.Count; $i++) {
            $element = $all.Item($i)
            $c = $element.Current
            $r = $c.BoundingRectangle
            if (-not $c.IsEnabled -or $c.IsOffscreen) { continue }
            if ($r.Width -lt 20 -or $r.Height -lt 20) { continue }

            $haystack = "$([string]$c.Name) $([string]$c.AutomationId) $([string]$c.ClassName)"
            if ($haystack -notmatch '(?i)to-bottom|scroll.*bottom|bottom.*button|回到底部|最新消息|滚动到底部') {
                continue
            }
            if ($haystack -match '(?i)(^|\s)hidden([-_]|\s|$)|invisible') { continue }

            $invokePattern = $null
            if ($element.TryGetCurrentPattern(
                    [System.Windows.Automation.InvokePattern]::Pattern, [ref]$invokePattern)) {
                return $element
            }
        }
    } catch {
        Write-BridgeLog "doubao latest control scan failed: $($_.Exception.Message)" 'DEBUG'
    }

    return $null
}

function Invoke-DoubaoNavigation {
    param(
        $Target,
        [ValidateSet('Up', 'Down', 'Right')]
        [string]$Direction,
        $Config
    )

    $composer = Find-TargetComposer -RootElement $Target.Element -Kind 'Doubao'
    $point = Get-DoubaoMainPoint -RootElement $Target.Element -Composer $composer
    if (-not $point) {
        Write-BridgeLog "nav $Direction skipped: main message point unavailable" 'WARN'
        return
    }

    switch ($Direction) {
        'Up' {
            Send-WheelAtPoint -X $point.X -Y $point.Y `
                -Delta ([int]$Config.DoubaoWheelDelta) `
                -Ticks ([int]$Config.DoubaoWheelTicksPerPage) `
                -DelayMs ([int]$Config.DoubaoWheelTickDelayMs)
            Write-BridgeLog "nav: doubao main wheel up at $($point.X),$($point.Y)"
        }
        'Down' {
            Send-WheelAtPoint -X $point.X -Y $point.Y `
                -Delta (-1 * [int]$Config.DoubaoWheelDelta) `
                -Ticks ([int]$Config.DoubaoWheelTicksPerPage) `
                -DelayMs ([int]$Config.DoubaoWheelTickDelayMs)
            Write-BridgeLog "nav: doubao main wheel down at $($point.X),$($point.Y)"
        }
        'Right' {
            $latest = Find-DoubaoLatestControl -RootElement $Target.Element
            if ($latest) {
                try {
                    $pattern = $latest.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
                    $pattern.Invoke()
                    Write-BridgeLog 'nav: doubao invoke to-bottom button'
                    return
                } catch {
                    Write-BridgeLog "doubao to-bottom invoke failed: $($_.Exception.Message)" 'DEBUG'
                }
            }

            Send-WheelAtPoint -X $point.X -Y $point.Y `
                -Delta (-1 * [int]$Config.DoubaoWheelDelta) `
                -Ticks ([int]$Config.DoubaoJumpWheelTicks) `
                -DelayMs ([int]$Config.DoubaoWheelTickDelayMs)
            Write-BridgeLog "nav: doubao wheel jump toward latest at $($point.X),$($point.Y)"
        }
    }
}

function Set-ComposerFocus {
    param($Composer)

    if (-not $Composer) { return $false }

    # UIA 的属性名是 IsKeyboardFocusable；但即使它为 false，SetFocus 也可能把焦点交给内部编辑节点。
    try {
        $Composer.SetFocus()
        return $true
    } catch {
        Write-BridgeLog "composer direct focus failed: $($_.Exception.Message)" 'DEBUG'
    }

    try {
        $candidates = $Composer.FindAll(
            [System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)

        for ($i = 0; $i -lt $candidates.Count; $i++) {
            $candidate = $candidates.Item($i)
            $c = $candidate.Current
            $isEditor = ($c.ControlType.ProgrammaticName -in @('ControlType.Edit', 'ControlType.Document')) -or
                ([string]$c.ClassName -match 'ProseMirror|tiptap|editor|input')
            if (-not $isEditor) { continue }

            try {
                if ($c.IsKeyboardFocusable) {
                    $candidate.SetFocus()
                    return $true
                }
            } catch { }

            $candidate.SetFocus()
            return $true
        }
    } catch {
        Write-BridgeLog "composer descendant focus failed: $($_.Exception.Message)" 'DEBUG'
    }

    return $false
}

function Invoke-NavigationAction {
    param(
        $Target,
        [ValidateSet('Up', 'Down', 'Left', 'Right')]
        [string]$Direction,
        $Config
    )

    if (-not $Config.EnableNavigation) { return }

    try {
        if ($Target.Kind -eq 'Doubao' -and $Direction -in @('Up', 'Down', 'Right')) {
            Invoke-DoubaoNavigation -Target $Target -Direction $Direction -Config $Config
            return
        }

        switch ($Direction) {
            'Up' {
                $scroll = Find-ConversationScroll -RootElement $Target.Element -Kind $Target.Kind
                $pattern = $null
                if ($scroll -and $scroll.TryGetCurrentPattern(
                        [System.Windows.Automation.ScrollPattern]::Pattern, [ref]$pattern)) {
                    $pattern.Scroll(
                        [System.Windows.Automation.ScrollAmount]::NoAmount,
                        [System.Windows.Automation.ScrollAmount]::LargeDecrement)
                    Write-BridgeLog 'nav: scroll up one page'
                }
            }
            'Down' {
                $scroll = Find-ConversationScroll -RootElement $Target.Element -Kind $Target.Kind
                $pattern = $null
                if ($scroll -and $scroll.TryGetCurrentPattern(
                        [System.Windows.Automation.ScrollPattern]::Pattern, [ref]$pattern)) {
                    $pattern.Scroll(
                        [System.Windows.Automation.ScrollAmount]::NoAmount,
                        [System.Windows.Automation.ScrollAmount]::LargeIncrement)
                    Write-BridgeLog 'nav: scroll down one page'
                }
            }
            'Left' {
                $composer = Find-TargetComposer -RootElement $Target.Element -Kind $Target.Kind
                if ($composer -and (Set-ComposerFocus -Composer $composer)) {
                    Write-BridgeLog 'nav: focus composer'
                }
            }
            'Right' {
                $scroll = Find-ConversationScroll -RootElement $Target.Element -Kind $Target.Kind
                $pattern = $null
                if ($scroll -and $scroll.TryGetCurrentPattern(
                        [System.Windows.Automation.ScrollPattern]::Pattern, [ref]$pattern)) {
                    $pattern.SetScrollPercent(
                        [System.Windows.Automation.ScrollPattern]::NoScroll,
                        100.0)
                    Write-BridgeLog 'nav: jump to latest message'
                }
            }
        }
    } catch {
        Write-BridgeLog "nav $Direction failed: $($_.Exception.Message)" 'WARN'
    }
}

function Find-StopControl {
    param($RootElement)

    if (-not $RootElement) { return $null }

    try {
        $all = $RootElement.FindAll(
            [System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)

        $classMatch = $null
        for ($i = 0; $i -lt $all.Count; $i++) {
            $element = $all.Item($i)
            $c = $element.Current
            if (-not $c.IsEnabled -or $c.IsOffscreen) { continue }

            $r = $c.BoundingRectangle
            if ([double]::IsNaN($r.X) -or [double]::IsInfinity($r.X) -or
                $r.Width -le 0 -or $r.Height -le 0) { continue }

            $name = [string]$c.Name
            $automationId = [string]$c.AutomationId
            $className = [string]$c.ClassName
            $haystack = "$name $automationId $className"

            $nameMatches = $name -match '^(停止生成|停止响应|停止回答|停止输出|停止|Stop generating|Stop response|Stop)$' -or
                $name -match '停止生成|Stop generating'
            $classMatches = $haystack -match '(?i)(stop[-_]?generat|generat[-_]?stop|abort[-_]?generat|stop-button|stopButton)'

            if (-not ($nameMatches -or $classMatches)) { continue }

            $invokePattern = $null
            if ($element.TryGetCurrentPattern(
                    [System.Windows.Automation.InvokePattern]::Pattern, [ref]$invokePattern)) {
                if ($nameMatches) { return $element }
                if (-not $classMatch) { $classMatch = $element }
            }
        }

        return $classMatch
    } catch {
        Write-BridgeLog "stop control scan failed: $($_.Exception.Message)" 'DEBUG'
        return $null
    }
}

function Invoke-StopAction {
    param(
        $Target,
        $Config
    )

    if (-not $Config.EnableStop) { return 'disabled' }

    $stopControl = Find-StopControl -RootElement $Target.Element
    if ($stopControl) {
        try {
            $pattern = $stopControl.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
            $pattern.Invoke()
            Write-BridgeLog "stop: invoked UIA control for $($Target.Kind)"
            return 'uia'
        } catch {
            Write-BridgeLog "stop UIA invoke failed: $($_.Exception.Message)" 'WARN'
        }
    }

    # 豆包工作的“停止生成”默认是双击 Esc；ChatGPT 新版用 Esc 停止当前生成。
    $escapeCount = 1
    if ($Target.Kind -eq 'Doubao') {
        $escapeCount = [int]$Config.DoubaoStopEscapeCount
    } elseif ($Target.Kind -eq 'ChatGPT') {
        $escapeCount = [int]$Config.ChatGptStopEscapeCount
    }

    for ($i = 0; $i -lt $escapeCount; $i++) {
        Send-KeyEvent -VirtualKey 0x1B
        Start-Sleep -Milliseconds 25
        Send-KeyEvent -VirtualKey 0x1B -KeyUp
        if ($i -lt ($escapeCount - 1)) {
            Start-Sleep -Milliseconds ([int]$Config.StopEscapeIntervalMs)
        }
    }

    Write-BridgeLog "stop: sent $escapeCount Escape(s) to $($Target.Kind)"
    return 'escape'
}

function Send-KeyEvent {
    param(
        [byte]$VirtualKey,
        [switch]$KeyUp
    )

    $flags = [uint32]0
    if ($KeyUp) { $flags = 2 } # KEYEVENTF_KEYUP
    [GamepadDesktopPtt.Win32]::keybd_event($VirtualKey, 0, $flags, [UIntPtr]::Zero)
}

function Start-DictationGesture {
    param($Config)

    if ($Config.DictationMode -eq 'DoubaoImeHoldRightAlt') {
        Send-KeyEvent -VirtualKey 0xA5 # RALT down
        Write-BridgeLog 'dictation start: RightAlt down'
    } else {
        # Win+H：Windows 语音输入。H 的按下/抬起之间不需要保持 Win。
        Send-KeyEvent -VirtualKey 0x5B # LWIN down
        Start-Sleep -Milliseconds 20
        Send-KeyEvent -VirtualKey 0x48 # H down
        Start-Sleep -Milliseconds 30
        Send-KeyEvent -VirtualKey 0x48 -KeyUp
        Start-Sleep -Milliseconds 20
        Send-KeyEvent -VirtualKey 0x5B -KeyUp
        Write-BridgeLog 'dictation start: Win+H'
    }
}

function Stop-DictationGesture {
    param($Config)

    if ($Config.DictationMode -eq 'DoubaoImeHoldRightAlt') {
        Send-KeyEvent -VirtualKey 0xA5 -KeyUp
        Write-BridgeLog 'dictation stop: RightAlt up'
    } else {
        Send-KeyEvent -VirtualKey 0x5B
        Start-Sleep -Milliseconds 20
        Send-KeyEvent -VirtualKey 0x48
        Start-Sleep -Milliseconds 30
        Send-KeyEvent -VirtualKey 0x48 -KeyUp
        Start-Sleep -Milliseconds 20
        Send-KeyEvent -VirtualKey 0x5B -KeyUp
        Write-BridgeLog 'dictation stop: Win+H'
    }
}

function Send-EnterGesture {
    Send-KeyEvent -VirtualKey 0x0D
    Start-Sleep -Milliseconds 25
    Send-KeyEvent -VirtualKey 0x0D -KeyUp
    Write-BridgeLog 'sent Enter after stable transcript'
}

function Get-GamepadButtons {
    param($Config)

    $bufferSize = 16 # DWORD packet number + XINPUT_GAMEPAD
    $ptr = [System.Runtime.InteropServices.Marshal]::AllocHGlobal($bufferSize)
    try {
        foreach ($index in $Config.ControllerIndexes) {
            $result = [GamepadDesktopPtt.Win32]::XInputGetState([int]$index, $ptr)
            if ($result -eq 0) {
                return [int][System.Runtime.InteropServices.Marshal]::ReadInt16($ptr, 4)
            }
        }
    } catch {
        Write-BridgeLog "xinput poll failed: $($_.Exception.Message)" 'DEBUG'
    } finally {
        [System.Runtime.InteropServices.Marshal]::FreeHGlobal($ptr)
    }
    return $null
}

function Test-AButtonDown {
    param($Config)

    $buttons = Get-GamepadButtons -Config $Config
    if ($null -eq $buttons) { return $false }
    return (($buttons -band [int]$Config.GamepadAButtonMask) -ne 0)
}

function Wait-TranscriptStableAndSend {
    param(
        $Target,
        [string]$Baseline,
        $Config
    )

    if (-not $Config.AutoSend) {
        Write-BridgeLog 'autoSend disabled; transcript left in composer'
        return 'auto-send-disabled'
    }

    $deadline = (Get-Date).AddMilliseconds([double]$Config.TranscriptionTimeoutMs)
    $lastText = $null
    $stableSince = $null
    $sawDelta = $false

    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 250

        $currentForeground = Get-ForegroundTarget -Config $Config
        if (-not $currentForeground -or
            $currentForeground.Kind -ne $Target.Kind -or
            $currentForeground.Hwnd -ne $Target.Hwnd) {
            Write-BridgeLog 'foreground changed before send; Enter cancelled' 'WARN'
            return 'focus-changed'
        }

        $composer = Find-TargetComposer -RootElement $currentForeground.Element -Kind $Target.Kind
        $text = Read-ComposerText -Element $composer
        if ($null -eq $text) { continue }

        if (Test-TranscriptChanged -Current $text -Baseline $Baseline) {
            if (-not $sawDelta) {
                $sawDelta = $true
                Write-BridgeLog 'transcript delta observed'
            }

            if ($text -eq $lastText) {
                if (-not $stableSince) {
                    $stableSince = Get-Date
                } elseif (((Get-Date) - $stableSince).TotalMilliseconds -ge [double]$Config.StableTextMs) {
                    # 发送前最后一次确认前台和输入框仍在。
                    $finalForeground = Get-ForegroundTarget -Config $Config
                    $finalComposer = Find-TargetComposer -RootElement $finalForeground.Element -Kind $Target.Kind
                    $finalText = Read-ComposerText -Element $finalComposer
                    if ($finalForeground -and $finalForeground.Hwnd -eq $Target.Hwnd -and
                        (Test-TranscriptChanged -Current $finalText -Baseline $Baseline)) {
                        Send-EnterGesture
                        return 'sent'
                    }
                    Write-BridgeLog 'final text check failed; Enter cancelled' 'WARN'
                    return 'final-check-failed'
                }
            } else {
                $stableSince = $null
                $lastText = $text
            }
        }
    }

    if ($sawDelta) {
        Write-BridgeLog 'transcript did not stabilize before timeout; Enter not sent' 'WARN'
        return 'unstable-timeout'
    }
    Write-BridgeLog 'no transcript delta; Enter not sent' 'WARN'
    return 'empty-timeout'
}

function Invoke-PressCycle {
    param(
        $Target,
        $Config
    )

    $composer = Find-TargetComposer -RootElement $Target.Element -Kind $Target.Kind
    $baseline = Read-ComposerText -Element $composer
    if ($null -eq $baseline) {
        Write-BridgeLog "no readable composer for $($Target.Kind); press ignored" 'WARN'
        return
    }

    $pressStarted = Get-Date
    $autoFocus = $false
    try {
        $autoFocus = Set-ComposerFocus -Composer $composer
    } catch {
        Write-BridgeLog "composer auto-focus failed: $($_.Exception.Message)" 'DEBUG'
    }
    if ($autoFocus) {
        Start-Sleep -Milliseconds 180
    }

    Write-BridgeLog "A press accepted for $($Target.Kind); baselineLength=$($baseline.Length); autoFocus=$autoFocus"
    $aborted = $false
    $stopSent = $false

    try {
        Start-DictationGesture -Config $Config

        do {
            Start-Sleep -Milliseconds 30
            $now = Get-Date
            $elapsedMs = ($now - $pressStarted).TotalMilliseconds

            $current = Get-ForegroundTarget -Config $Config
            if (-not $current -or $current.Kind -ne $Target.Kind -or $current.Hwnd -ne $Target.Hwnd) {
                $aborted = $true
                break
            }

            $aDown = Test-AButtonDown -Config $Config
            if ($elapsedMs -ge [double]$Config.MaxHoldMs) { break }
        } while (
            $elapsedMs -lt [double]$Config.MinHoldMs -or $aDown
        )
    } finally {
        try {
            Stop-DictationGesture -Config $Config
            $stopSent = $true
        } catch {
            Write-BridgeLog "stop gesture failed: $($_.Exception.Message)" 'ERROR'
        }
    }

    if ($aborted) {
        Write-BridgeLog 'press aborted because target lost foreground' 'WARN'
        return
    }

    [void](Wait-TranscriptStableAndSend -Target $Target -Baseline $baseline -Config $Config)

    # 等物理 A 完全抬起，避免同一轮长按被重复识别。
    $drainDeadline = (Get-Date).AddSeconds(3)
    while ((Get-Date) -lt $drainDeadline -and (Test-AButtonDown -Config $Config)) {
        Start-Sleep -Milliseconds 50
    }
    Start-Sleep -Milliseconds ([int]$Config.ReleaseCooldownMs)
}

function Start-GamepadPttBridge {
    param(
        [string]$ConfigPath,
        [switch]$DryRun
    )

    $config = Import-BridgeConfig -Path $ConfigPath
    if ($DryRun) { $config.AutoSend = $false }

    $logDir = Join-Path $PSScriptRoot 'logs'
    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir | Out-Null }
    $script:LogPath = Join-Path $logDir ('bridge-{0}.log' -f (Get-Date -Format 'yyyyMMdd'))

    Write-BridgeLog "bridge starting; mode=$($config.DictationMode); autoSend=$($config.AutoSend); navigation=$($config.EnableNavigation); dryRun=$DryRun"

    $navDefinitions = @(
        [pscustomobject]@{ Direction = 'Up'; Mask = [int]$config.DpadUpMask; Repeat = $true },
        [pscustomobject]@{ Direction = 'Down'; Mask = [int]$config.DpadDownMask; Repeat = $true },
        [pscustomobject]@{ Direction = 'Left'; Mask = [int]$config.DpadLeftMask; Repeat = $false },
        [pscustomobject]@{ Direction = 'Right'; Mask = [int]$config.DpadRightMask; Repeat = $false }
    )
    $navHeld = @{}
    $navStart = @{}
    $navLastRepeat = @{}
    $bHeld = $false
    foreach ($definition in $navDefinitions) {
        $navHeld[$definition.Direction] = $false
    }

    while ($true) {
        try {
            $target = Get-ForegroundTarget -Config $config
            if (-not $target) {
                $bHeld = $false
                foreach ($definition in $navDefinitions) { $navHeld[$definition.Direction] = $false }
                Start-Sleep -Milliseconds 120
                continue
            }

            $buttons = Get-GamepadButtons -Config $config
            if ($null -eq $buttons) {
                Start-Sleep -Milliseconds ([int]$config.PollMs)
                continue
            }

            $aDown = (($buttons -band [int]$config.GamepadAButtonMask) -ne 0)
            if ($aDown) {
                if ($DryRun) {
                    Write-BridgeLog "DryRun: A detected for $($target.Kind); no keys or Enter sent"
                    Start-Sleep -Milliseconds 800
                    while (Test-AButtonDown -Config $config) { Start-Sleep -Milliseconds 50 }
                    Start-Sleep -Milliseconds 300
                } else {
                    Invoke-PressCycle -Target $target -Config $config
                }

                $bHeld = $false
                foreach ($definition in $navDefinitions) { $navHeld[$definition.Direction] = $false }
                continue
            }

            $bDown = (($buttons -band [int]$config.GamepadBButtonMask) -ne 0)
            if ($bDown -and -not $bHeld) {
                if ($DryRun) {
                    Write-BridgeLog "DryRun: B detected for $($target.Kind); no stop action sent"
                } else {
                    [void](Invoke-StopAction -Target $target -Config $config)
                }
            }
            $bHeld = $bDown

            if ($config.EnableNavigation -and -not $DryRun) {
                $now = Get-Date
                foreach ($definition in $navDefinitions) {
                    $direction = $definition.Direction
                    $isDown = (($buttons -band $definition.Mask) -ne 0)

                    if ($isDown) {
                        if (-not $navHeld[$direction]) {
                            Invoke-NavigationAction -Target $target -Direction $direction -Config $config
                            $navHeld[$direction] = $true
                            $navStart[$direction] = $now
                            $navLastRepeat[$direction] = $now
                        } elseif ($definition.Repeat) {
                            $initialElapsed = ($now - $navStart[$direction]).TotalMilliseconds
                            $repeatElapsed = ($now - $navLastRepeat[$direction]).TotalMilliseconds
                            if ($initialElapsed -ge [double]$config.NavRepeatInitialMs -and
                                $repeatElapsed -ge [double]$config.NavRepeatIntervalMs) {
                                Invoke-NavigationAction -Target $target -Direction $direction -Config $config
                                $navLastRepeat[$direction] = $now
                            }
                        }
                    } else {
                        $navHeld[$direction] = $false
                    }
                }
            }

            Start-Sleep -Milliseconds ([int]$config.PollMs)
        } catch {
            Write-BridgeLog "loop error: $($_.Exception.Message)" 'ERROR'
            Start-Sleep -Milliseconds 500
        }
    }
}

function Get-BridgeStatus {
    param([string]$ConfigPath)

    $config = Import-BridgeConfig -Path $ConfigPath
    $target = Get-ForegroundTarget -Config $config
    if (-not $target) {
        return [pscustomobject]@{
            ForegroundTarget = $null
            ComposerFound = $false
            TextLength = 0
            AButtonDown = $false
        }
    }

    $composer = Find-TargetComposer -RootElement $target.Element -Kind $target.Kind
    $text = Read-ComposerText -Element $composer
    return [pscustomobject]@{
        ForegroundTarget = "$($target.Kind):$($target.ProcessName):$($target.ProcessId)"
        ComposerFound = [bool]$composer
        TextLength = if ($null -eq $text) { 0 } else { $text.Length }
        AButtonDown = Test-AButtonDown -Config $config
    }
}

function Test-BridgeLogic {
    $failures = @()

    $cases = @(
        @{ Input = "发消息或创建任务... / 使用技能 @ 添加资料`n"; Expected = '' },
        @{ Input = "使用 ChatGPT 工作`n"; Expected = '' },
        @{ Input = "和 Codex 一起工作"; Expected = '' },
        @{ Input = "你好  world`n"; Expected = '你好 world' }
    )
    foreach ($case in $cases) {
        $actual = ConvertTo-NormalizedComposerText $case.Input
        if ($actual -ne $case.Expected) {
            $failures += "Normalize failed: expected='$($case.Expected)' actual='$actual'"
        }
    }

    if (-not (Test-TranscriptChanged -Current '新内容' -Baseline '')) {
        $failures += 'Expected transcript delta for empty baseline.'
    }
    if (Test-TranscriptChanged -Current '相同' -Baseline '相同') {
        $failures += 'Did not expect delta for identical text.'
    }

    $config = Get-DefaultConfig
    if ([int]$config.GamepadAButtonMask -ne 4096) {
        $failures += 'A button mask should be 0x1000/4096.'
    }
    if ([int]$config.GamepadBButtonMask -ne 8192) {
        $failures += 'B button mask should be 0x2000/8192.'
    }
    if ([int]$config.DoubaoStopEscapeCount -ne 2 -or [int]$config.ChatGptStopEscapeCount -ne 1) {
        $failures += 'Stop shortcut counts should be Doubao=2 Esc and ChatGPT=1 Esc.'
    }
    if ([int]$config.DpadUpMask -ne 1 -or [int]$config.DpadDownMask -ne 2 -or
        [int]$config.DpadLeftMask -ne 4 -or [int]$config.DpadRightMask -ne 8) {
        $failures += 'D-pad masks should match XInput 0x0001/2/4/8.'
    }
    if ([int]$config.DoubaoWheelDelta -le 0 -or [int]$config.DoubaoWheelTicksPerPage -le 0 -or
        [int]$config.DoubaoJumpWheelTicks -le 0) {
        $failures += 'Doubao wheel tuning values must be positive.'
    }

    if ($failures.Count -gt 0) {
        $failures | ForEach-Object { Write-Error $_ }
        return $false
    }
    return $true
}

Export-ModuleMember -Function `
    Get-DefaultConfig,
    Import-BridgeConfig,
    ConvertTo-NormalizedComposerText,
    Test-TranscriptChanged,
    Get-ForegroundTarget,
    Find-TargetComposer,
    Set-ComposerFocus,
    Find-ConversationScroll,
    Read-ComposerText,
    Invoke-NavigationAction,
    Get-DoubaoMainPoint,
    Find-DoubaoLatestControl,
    Invoke-DoubaoNavigation,
    Find-ConversationScroll,
    Find-StopControl,
    Invoke-StopAction,
    Get-GamepadButtons,
    Test-AButtonDown,
    Get-BridgeStatus,
    Start-GamepadPttBridge,
    Test-BridgeLogic
