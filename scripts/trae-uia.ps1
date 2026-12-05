param(
  [Parameter(Mandatory = $true)]
  [ValidateSet('detect', 'submit', 'wait')]
  [string]$Action,
  [string]$ArgsFile
)

# UI automation layer for a desktop Electron AI IDE (Trae CN by default).
#
# One-shot design: Node starts this script, the script performs exactly one action and
# prints one line of JSON prefixed with @@EA@@. No resident process, no stdin protocol.
#
# Actions:
#   detect  list matching windows
#   submit  focus -> ensure chat panel -> click composer -> paste -> verify -> send
#   wait    poll the window until its content has been stable for a while (idle)
#
# The submit action self-calibrates: when no input point is configured it tries a few
# points inside the composer rectangle and keeps the first one where a paste can be
# verified. A paste that changes the code editor is undone with Ctrl+Z immediately.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false
[Console]::InputEncoding = New-Object System.Text.UTF8Encoding $false
$OutputEncoding = [System.Text.Encoding]::UTF8

Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Drawing, System.Windows.Forms | Out-Null

if (-not ('EaWin' -as [type])) {
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class EaWin {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int n);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr dc, uint flags);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern bool SystemParametersInfo(uint uiAction, uint uiParam, ref RECT pvParam, uint fWinIni);
  public const uint LEFTDOWN = 0x0002;
  public const uint LEFTUP = 0x0004;
  public const uint SPI_GETWORKAREA = 0x0030;
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
}
'@ | Out-Null
}

# Physical pixels only: without this the window rect is DPI-virtualized while the cursor
# APIs are not, so clicks land somewhere else on scaled displays.
try { [void][EaWin]::SetProcessDPIAware() } catch { }

function Write-Result($obj) {
  [Console]::Out.WriteLine('@@EA@@' + (ConvertTo-Json -InputObject $obj -Compress -Depth 12))
}

function Read-Args {
  $bag = @{}
  if ($ArgsFile -and (Test-Path -LiteralPath $ArgsFile)) {
    # Explicit UTF-8: Get-Content -Raw would use the ANSI code page and corrupt prompts.
    $raw = [System.IO.File]::ReadAllText($ArgsFile, [System.Text.Encoding]::UTF8)
    if ($raw -and $raw.Trim().Length -gt 0) {
      $parsed = $raw | ConvertFrom-Json
      foreach ($p in $parsed.PSObject.Properties) { $bag[$p.Name] = $p.Value }
    }
  }
  return $bag
}

function Get-LayoutRect($layout, [string]$name, [double]$x0, [double]$y0, [double]$x1, [double]$y1) {
  if ($layout) {
    $r = $null
    try {
      if ($layout.PSObject.Properties[$name]) { $r = $layout.$name }
    } catch { }
    if ($r) {
      if ($null -ne $r.x0) { $x0 = [double]$r.x0 }
      if ($null -ne $r.y0) { $y0 = [double]$r.y0 }
      if ($null -ne $r.x1) { $x1 = [double]$r.x1 }
      if ($null -ne $r.y1) { $y1 = [double]$r.y1 }
    }
  }
  return [pscustomobject]@{ x0 = $x0; y0 = $y0; x1 = $x1; y1 = $y1 }
}

function Get-Targets([string]$titleMatch, [string]$windowClass) {
  if (-not $windowClass) { $windowClass = 'Chrome_WidgetWin_1' }
  $root = [System.Windows.Automation.AutomationElement]::RootElement
  $cond = New-Object System.Windows.Automation.PropertyCondition(
    [System.Windows.Automation.AutomationElement]::ClassNameProperty, $windowClass)
  $wins = $root.FindAll([System.Windows.Automation.TreeScope]::Children, $cond)
  $list = New-Object System.Collections.ArrayList
  foreach ($w in $wins) {
    $name = $w.Current.Name
    if (-not $name) { continue }
    if ($titleMatch -and ($name -notmatch [regex]::Escape($titleMatch))) { continue }
    $h = [IntPtr]$w.Current.NativeWindowHandle
    if ($h -eq [IntPtr]::Zero) { continue }
    $rect = New-Object EaWin+RECT
    [void][EaWin]::GetWindowRect($h, [ref]$rect)
    $winW = $rect.Right - $rect.Left
    $height = $rect.Bottom - $rect.Top
    $iconic = [bool][EaWin]::IsIconic($h)
    # Skip tiny always-on-top helpers (the floating ball). Minimized windows report a
    # tiny rect too, so only apply the size filter while the window is visible.
    if (-not $iconic -and ($winW -lt 200 -or $height -lt 120)) { continue }
    # Titles look like "<file> - <project> - <app>" with a folder open, and
    # "<app>" / "<file> - <app>" on the welcome screen.
    $segments = $name -split ' - '
    $project = $null
    if ($segments.Count -ge 3) { $project = $segments[$segments.Count - 2] }
    $kind = if ($project) { 'project' } else { 'welcome' }
    [void]$list.Add([pscustomobject]@{
      id         = 'hwnd:' + ([int64]$h)
      hwnd       = [int64]$h
      pid        = [int]$w.Current.ProcessId
      title      = $name
      project    = $project
      kind       = $kind
      className  = $windowClass
      iconic     = $iconic
      foreground = ([EaWin]::GetForegroundWindow() -eq $h)
      rect       = @{ left = $rect.Left; top = $rect.Top; width = $winW; height = $height }
    })
  }
  return @($list)
}

function Select-Target($targets, [string]$wanted) {
  # @() is load-bearing: a single PSCustomObject has no .Count in Windows PowerShell 5.1.
  $list = @($targets)
  if (-not $wanted) {
    if ($list.Count -eq 1) { return $list[0] }
    $projects = @($list | Where-Object { $_.kind -eq 'project' })
    if ($projects.Count -eq 1) { return $projects[0] }
    return $null
  }
  $exact = @($list | Where-Object { $_.id -eq $wanted })
  if ($exact.Count -ge 1) { return $exact[0] }
  $hits = @($list | Where-Object {
      $_.title -like ('*' + $wanted + '*') -or ($_.project -and $_.project -ieq $wanted) })
  if ($hits.Count -eq 1) { return $hits[0] }
  return $null
}

function Focus-Target($t) {
  $h = [IntPtr][int64]$t.hwnd
  if ([EaWin]::IsIconic($h)) {
    [void][EaWin]::ShowWindow($h, 9)
    Start-Sleep -Milliseconds 300
  }
  for ($i = 0; $i -lt 6; $i++) {
    [void][EaWin]::SetForegroundWindow($h)
    Start-Sleep -Milliseconds 200
    if ([EaWin]::GetForegroundWindow() -eq $h) { return $true }
    try { [System.Windows.Forms.SendKeys]::SendWait('%') } catch { }
    Start-Sleep -Milliseconds 120
  }
  return ([EaWin]::GetForegroundWindow() -eq $h)
}

function Restore-Focus([int64]$previousForeground) {
  if ($previousForeground -and $previousForeground -gt 0) {
    try { [void][EaWin]::SetForegroundWindow([IntPtr]$previousForeground) } catch { }
  }
}

function Click-Target($t, [double]$ratioX, [double]$ratioY) {
  # Ratios are 0..1 of the window rect, so a calibration survives DPI changes and
  # resizes. Clamp into the work area: a window whose bottom edge sits under the
  # taskbar would otherwise receive the click on the taskbar instead.
  $h = [IntPtr][int64]$t.hwnd
  $rect = New-Object EaWin+RECT
  [void][EaWin]::GetWindowRect($h, [ref]$rect)
  $w = $rect.Right - $rect.Left
  $hh = $rect.Bottom - $rect.Top
  if ($w -le 0 -or $hh -le 0) { throw 'window-has-no-drawable-rect' }
  $sx = [int]($rect.Left + [Math]::Round($ratioX * $w))
  $sy = [int]($rect.Top + [Math]::Round($ratioY * $hh))
  $work = New-Object EaWin+RECT
  $clamped = $false
  if ([EaWin]::SystemParametersInfo([EaWin]::SPI_GETWORKAREA, 0, [ref]$work, 0)) {
    $wx = [Math]::Min([Math]::Max($sx, $work.Left + 2), $work.Right - 2)
    $wy = [Math]::Min([Math]::Max($sy, $work.Top + 2), $work.Bottom - 2)
    if ($wx -ne $sx -or $wy -ne $sy) { $clamped = $true; $sx = $wx; $sy = $wy }
  }
  [void][EaWin]::SetCursorPos($sx, $sy)
  Start-Sleep -Milliseconds 120
  [EaWin]::mouse_event([EaWin]::LEFTDOWN, 0, 0, 0, [UIntPtr]::Zero)
  Start-Sleep -Milliseconds 60
  [EaWin]::mouse_event([EaWin]::LEFTUP, 0, 0, 0, [UIntPtr]::Zero)
  return [pscustomobject]@{ x = $sx; y = $sy; ratioX = $ratioX; ratioY = $ratioY; width = $w; height = $hh; clamped = $clamped }
}

function Capture-Target($t, [string]$outDir, [string]$label, [string]$method) {
  $h = [IntPtr][int64]$t.hwnd
  $rect = New-Object EaWin+RECT
  [void][EaWin]::GetWindowRect($h, [ref]$rect)
  $w = $rect.Right - $rect.Left
  $hh = $rect.Bottom - $rect.Top
  if ($w -le 0 -or $hh -le 0) { throw 'window-has-no-drawable-rect' }
  if (-not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }

  $bmp = New-Object System.Drawing.Bitmap $w, $hh
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $used = 'print'
  $captured = $false
  try {
    if ($method -eq 'screen' -and ([EaWin]::GetForegroundWindow() -eq $h)) {
      $g.CopyFromScreen($rect.Left, $rect.Top, 0, 0, $bmp.Size)
      $used = 'screen'
      $captured = $true
    } else {
      $hdc = $g.GetHdc()
      try { $captured = [EaWin]::PrintWindow($h, $hdc, 2) } finally { [void]$g.ReleaseHdc($hdc) }
      $used = 'print'
    }
  } finally {
    $g.Dispose()
  }

  if (-not $captured) {
    $bmp.Dispose()
    return $null
  }

  $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss-fff')
  $path = Join-Path $outDir ($stamp + '-' + $label + '.png')
  $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
  $bmp.Dispose()
  $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
  return [pscustomobject]@{ path = $path; sha256 = $hash; method = $used; width = $w; height = $hh }
}

function Get-RegionSignature([string]$path, [double]$cx0, [double]$cy0, [double]$cx1, [double]$cy1) {
  # Coarse grayscale signature (96x54) of a region. A blinking caret flips one or two
  # cells; real content changes flip many. Used for both "is the transcript moving"
  # and "did the paste land in the editor instead of the chat input".
  if (-not $path) { return $null }
  $bmp = $null
  $small = $null
  $g = $null
  try {
    $bmp = [System.Drawing.Bitmap]::FromFile($path)
    $x0 = [int]([math]::Round($bmp.Width * $cx0))
    $y0 = [int]([math]::Round($bmp.Height * $cy0))
    $x1 = [int]([math]::Round($bmp.Width * $cx1))
    $y1 = [int]([math]::Round($bmp.Height * $cy1))
    $sw = $x1 - $x0
    $sh = $y1 - $y0
    if ($sw -le 0 -or $sh -le 0) { return $null }
    $w = 96
    $h = 54
    $small = New-Object System.Drawing.Bitmap $w, $h, ([System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
    $g = [System.Drawing.Graphics]::FromImage($small)
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBilinear
    $g.DrawImage($bmp, (New-Object System.Drawing.Rectangle 0, 0, $w, $h), $x0, $y0, $sw, $sh, [System.Drawing.GraphicsUnit]::Pixel)
    $bytes = New-Object byte[] ($w * $h)
    $i = 0
    for ($y = 0; $y -lt $h; $y++) {
      for ($x = 0; $x -lt $w; $x++) {
        $c = $small.GetPixel($x, $y)
        $bytes[$i] = [byte][math]::Round(($c.R * 0.299) + ($c.G * 0.587) + ($c.B * 0.114))
        $i++
      }
    }
    return [System.Convert]::ToBase64String($bytes)
  } catch {
    return $null
  } finally {
    if ($g) { $g.Dispose() }
    if ($small) { $small.Dispose() }
    if ($bmp) { $bmp.Dispose() }
  }
}

function Get-ContentSignature([string]$path) {
  # Exclude the composer (bottom 15%) so its caret does not look like progress.
  return Get-RegionSignature $path 0 0 1 0.85
}

function Get-EditorSignature([string]$path, $layout) {
  $r = $null
  if ($layout -and $layout.editor) { $r = $layout.editor }
  if (-not $r) { $r = [pscustomobject]@{ x0 = 0.15; y0 = 0.08; x1 = 0.615; y1 = 0.84 } }
  return Get-RegionSignature $path ([double]$r.x0) ([double]$r.y0) ([double]$r.x1) ([double]$r.y1)
}

function Compare-Signature([string]$a, [string]$b) {
  if (-not $a -or -not $b) { return $false }
  try {
    $ba = [System.Convert]::FromBase64String($a)
    $bb = [System.Convert]::FromBase64String($b)
    if ($ba.Length -ne $bb.Length) { return $true }
    $changed = 0
    for ($i = 0; $i -lt $ba.Length; $i++) {
      if ([math]::Abs([int]$ba[$i] - [int]$bb[$i]) -gt 16) { $changed++ }
    }
    return (($changed / $ba.Length) -gt 0.02)
  } catch {
    return $false
  }
}

function Test-ChatPanelOpen([string]$path, $layout) {
  # Cheap visual test for "the AI chat panel is docked on the right". A closed panel
  # leaves plain editor background; an open one carries text, cards and a border.
  if (-not $path) { return $false }
  $p = $null
  if ($layout -and $layout.panel) { $p = $layout.panel }
  $x0r = 0.63; $x1r = 0.99; $y0r = 0.12; $y1r = 0.80; $litRatio = 0.01; $lum = 60
  if ($p) {
    if ($null -ne $p.x0) { $x0r = [double]$p.x0 }
    if ($null -ne $p.x1) { $x1r = [double]$p.x1 }
    if ($null -ne $p.y0) { $y0r = [double]$p.y0 }
    if ($null -ne $p.y1) { $y1r = [double]$p.y1 }
    if ($null -ne $p.litRatio) { $litRatio = [double]$p.litRatio }
    if ($null -ne $p.lum) { $lum = [double]$p.lum }
  }
  $bmp = $null
  try {
    $bmp = [System.Drawing.Bitmap]::FromFile($path)
    $x0 = [int]($bmp.Width * $x0r)
    $x1 = [int]($bmp.Width * $x1r)
    $y0 = [int]($bmp.Height * $y0r)
    $y1 = [int]($bmp.Height * $y1r)
    $lit = 0
    $total = 0
    for ($y = $y0; $y -lt $y1; $y += 6) {
      for ($x = $x0; $x -lt $x1; $x += 6) {
        $c = $bmp.GetPixel($x, $y)
        $total++
        if ((($c.R + $c.G + $c.B) / 3) -gt $lum) { $lit++ }
      }
    }
    if ($total -eq 0) { return $false }
    return (($lit / $total) -gt $litRatio)
  } catch {
    return $false
  } finally {
    if ($bmp) { $bmp.Dispose() }
  }
}

function Get-RegionHash([string]$path, [double]$cx0, [double]$cy0, [double]$cx1, [double]$cy1) {
  # SHA-256 of a cropped region: "did the composer pixels change", immune to the editor
  # column, the toolbar row and the window border.
  if (-not $path) { return $null }
  $bmp = $null
  try {
    $bmp = [System.Drawing.Bitmap]::FromFile($path)
    $x0 = [int]([math]::Round($bmp.Width * $cx0))
    $x1 = [int]([math]::Round($bmp.Width * $cx1))
    $y0 = [int]([math]::Round($bmp.Height * $cy0))
    $y1 = [int]([math]::Round($bmp.Height * $cy1))
    $w = $x1 - $x0
    $h = $y1 - $y0
    if ($w -le 0 -or $h -le 0) { return $null }
    $crop = $bmp.Clone((New-Object System.Drawing.Rectangle $x0, $y0, $w, $h), $bmp.PixelFormat)
    try {
      $ms = New-Object System.IO.MemoryStream
      try {
        $crop.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
          $hash = $sha.ComputeHash($ms.ToArray())
          return ([System.BitConverter]::ToString($hash) -replace '-', '')
        } finally { $sha.Dispose() }
      } finally { $ms.Dispose() }
    } finally { $crop.Dispose() }
  } catch {
    return $null
  } finally {
    if ($bmp) { $bmp.Dispose() }
  }
}

function Get-InputRegionHash([string]$path, $layout) {
  $r = $null
  if ($layout -and $layout.composer) { $r = $layout.composer }
  if (-not $r) { $r = [pscustomobject]@{ x0 = 0.62; y0 = 0.85; x1 = 0.995; y1 = 0.995 } }
  return Get-RegionHash $path ([double]$r.x0) ([double]$r.y0) ([double]$r.x1) ([double]$r.y1)
}

function Invoke-Ea($bag, $Action) {
  $outDir = [string]$bag.outDir
  if (-not $outDir) { $outDir = Join-Path ([System.IO.Path]::GetTempPath()) 'external-agent' }
  $titleMatch = [string]$bag.titleMatch
  $windowClass = [string]$bag.windowClass
  $layout = $bag.layout
  $targets = Get-Targets $titleMatch $windowClass
  $target = Select-Target $targets ([string]$bag.target)
  if (-not $target) {
    # UI Automation occasionally misses a window right after a burst of input; retry
    # briefly instead of failing a wait/submit that would otherwise succeed.
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
      Start-Sleep -Milliseconds 250
      $targets = Get-Targets $titleMatch $windowClass
      $target = Select-Target $targets ([string]$bag.target)
      if ($target) { break }
    }
  }

  switch ($Action) {
    'detect' {
      Write-Result ([pscustomobject]@{ ok = $true; action = 'detect'; targets = @($targets) })
      break
    }

    'submit' {
      if (-not $target) { throw 'target-not-found' }
      $text = [string]$bag.text
      if (-not $text) { throw 'empty-text' }
      $submitKey = [string]$bag.submitKey
      if (-not $submitKey) { $submitKey = '{ENTER}' }
      $dryRun = [bool]$bag.dryRun
      $clearComposer = [bool]$bag.clearComposer
      $openChatKeys = [string]$bag.openChatKeys
      $pasteSettle = [int]$bag.pasteSettleMs
      if ($pasteSettle -le 0) { $pasteSettle = 700 }
      $focusSettle = [int]$bag.focusSettleMs
      if ($focusSettle -le 0) { $focusSettle = 400 }

      $h = [IntPtr][int64]$target.hwnd
      $previousForeground = [int64][EaWin]::GetForegroundWindow()
      if ([EaWin]::IsIconic($h)) { [void][EaWin]::ShowWindow($h, 9); Start-Sleep -Milliseconds 400 }
      $focusOk = Focus-Target $target
      if (-not $focusOk) {
        Write-Result ([pscustomobject]@{ ok = $false; action = 'submit'; error = 'focus-failed'; target = $target })
        break
      }
      Start-Sleep -Milliseconds $focusSettle

      # 1) Make sure the chat panel is docked; otherwise the calibrated click can land
      #    in the code editor. Ctrl+U is the Trae shortcut (configurable per agent).
      $pre = Capture-Target $target $outDir 'panel-pre' 'screen'
      $panelOpen = Test-ChatPanelOpen $pre.path $layout
      if (-not $panelOpen -and $openChatKeys) {
        [System.Windows.Forms.SendKeys]::SendWait($openChatKeys)
        Start-Sleep -Milliseconds 800
        $pre = Capture-Target $target $outDir 'panel-open' 'screen'
        $panelOpen = Test-ChatPanelOpen $pre.path $layout
      }
      if (-not $panelOpen) {
        Write-Result ([pscustomobject]@{
            ok = $false; action = 'submit'; error = 'chat-panel-closed'; target = $target
            capture = $pre
            hint = 'The AI chat panel is not visible on the right. Open it (Ctrl+U), then retry.'
          })
        break
      }

      # 2) Candidate click points inside the composer. A stored point is tried first, then
      #    a few sampled points: an old calibration (window resized, panel re-docked) must
      #    not dead-end the submit, it should heal by finding the composer again.
      $composer = Get-LayoutRect $layout 'composer' 0.62 0.85 0.995 0.995
      $cw = $composer.x1 - $composer.x0
      $chh = $composer.y1 - $composer.y0
      $candidates = @()
      if ($null -ne $bag.inputPointX -and $null -ne $bag.inputPointY -and [double]$bag.inputPointX -gt 0) {
        $candidates += @{ x = [double]$bag.inputPointX; y = [double]$bag.inputPointY; explicit = $true }
      }
      $candidates += @(
        @{ x = $composer.x0 + 0.45 * $cw; y = $composer.y0 + 0.30 * $chh; explicit = $false },
        @{ x = $composer.x0 + 0.62 * $cw; y = $composer.y0 + 0.30 * $chh; explicit = $false },
        @{ x = $composer.x0 + 0.45 * $cw; y = $composer.y0 + 0.55 * $chh; explicit = $false },
        @{ x = $composer.x0 + 0.62 * $cw; y = $composer.y0 + 0.55 * $chh; explicit = $false }
      )

      $usedPoint = $null
      $adapted = $false
      $evidence = $null
      $lastProbe = $null
      $lastError = $null
      foreach ($cand in $candidates) {
        if ([EaWin]::IsIconic($h)) { $lastError = 'window-minimized'; break }
        [void](Click-Target $target $cand.x $cand.y)
        Start-Sleep -Milliseconds 450
        $before = Capture-Target $target $outDir 'probe' 'screen'
        if ($before) { $lastProbe = $before }
        if (-not $before) { $lastError = 'capture-failed'; continue }
        $editorBefore = Get-EditorSignature $before.path $layout
        $inputBefore = Get-InputRegionHash $before.path $layout
        Set-Clipboard -Value $text
        Start-Sleep -Milliseconds 120
        [System.Windows.Forms.SendKeys]::SendWait('^v')
        Start-Sleep -Milliseconds $pasteSettle
        $after = Capture-Target $target $outDir 'pasted' 'screen'
        if ($after) { $lastProbe = $after }
        if (-not $after) { $lastError = 'capture-failed'; continue }
        $editorAfter = Get-EditorSignature $after.path $layout
        if (Compare-Signature $editorBefore $editorAfter) {
          # The click landed in the editor. Undo immediately and stop.
          [System.Windows.Forms.SendKeys]::SendWait('^z')
          Start-Sleep -Milliseconds 250
          $lastError = 'input-target-mismatch'
          break
        }
        $inputAfter = Get-InputRegionHash $after.path $layout
        if ($inputBefore -and $inputAfter -and ($inputBefore -ne $inputAfter)) {
          $usedPoint = $cand
          $adapted = -not [bool]$cand.explicit
          $evidence = $after
          break
        }
        # Wrong point: clear whatever landed and try the next candidate.
        [System.Windows.Forms.SendKeys]::SendWait('^a')
        Start-Sleep -Milliseconds 120
        [System.Windows.Forms.SendKeys]::SendWait('{DELETE}')
        Start-Sleep -Milliseconds 150
      }

      if (-not $usedPoint) {
        Restore-Focus $previousForeground
        $hint = 'The paste could not be verified in the chat composer.'
        if ($lastError -eq 'input-target-mismatch') {
          $hint = 'The paste changed the code editor, so the click missed the chat input. The edit was undone with Ctrl+Z.'
        } elseif ($lastError -eq 'window-minimized') {
          $hint = 'The window was minimized while submitting.'
        } elseif ($lastError -eq 'capture-failed') {
          $hint = 'The window could not be captured (it may be minimized or closing).'
        }
        $errorCode = if ($lastError) { $lastError } else { 'paste-unverified' }
        Write-Result ([pscustomobject]@{
            ok = $false; action = 'submit'; error = $errorCode
            target = $target; hint = $hint; capture = $lastProbe
          })
        break
      }

      # 3) Replace whatever the composer held (only safe after verification proved the
      #    focus sits inside the composer, never in the editor).
      if ($clearComposer -and -not $dryRun) {
        [System.Windows.Forms.SendKeys]::SendWait('^a')
        Start-Sleep -Milliseconds 120
        [System.Windows.Forms.SendKeys]::SendWait('^v')
        Start-Sleep -Milliseconds 250
      }

      if ($dryRun) {
        [System.Windows.Forms.SendKeys]::SendWait('^a')
        Start-Sleep -Milliseconds 120
        [System.Windows.Forms.SendKeys]::SendWait('{DELETE}')
        Start-Sleep -Milliseconds 200
        $dry = Capture-Target $target $outDir 'dry-run' 'print'
        Restore-Focus $previousForeground
        Write-Result ([pscustomobject]@{
            ok = $true; action = 'submit'; dryRun = $true; mode = 'click-input'
            target = $target; inputPoint = @{ xRatio = $usedPoint.x; yRatio = $usedPoint.y }
            adapted = $adapted; evidence = $dry
          })
        break
      }

      [System.Windows.Forms.SendKeys]::SendWait($submitKey)
      Start-Sleep -Milliseconds 500
      $after = Capture-Target $target $outDir 'submitted' 'print'
      Restore-Focus $previousForeground
      Write-Result ([pscustomobject]@{
          ok = $true; action = 'submit'; mode = 'click-input'
          target = $target; inputPoint = @{ xRatio = $usedPoint.x; yRatio = $usedPoint.y }
          adapted = $adapted; evidence = $after
        })
      break
    }

    'wait' {
      if (-not $target) { throw 'target-not-found' }
      $timeoutMs = [int]$bag.timeoutMs
      if ($timeoutMs -le 0) { $timeoutMs = 180000 }
      $stableMs = [int]$bag.stableMs
      if ($stableMs -le 0) { $stableMs = 8000 }
      $pollMs = [int]$bag.pollIntervalMs
      if ($pollMs -le 0) { $pollMs = 1500 }
      $h = [IntPtr][int64]$target.hwnd
      $started = Get-Date
      $lastSig = $null
      $lastChange = $started
      $changes = 0
      $reached = 'timeout'
      $nullCaps = 0
      $title = $target.title
      while (((Get-Date) - $started).TotalMilliseconds -lt $timeoutMs) {
        if ([EaWin]::IsIconic($h)) { [void][EaWin]::ShowWindow($h, 9); Start-Sleep -Milliseconds 400 }
        $cap = Capture-Target $target $outDir 'wait' 'print'
        if (-not $cap) {
          $nullCaps++
          if ($nullCaps -ge 3) { $reached = 'capture-failed'; break }
          Start-Sleep -Milliseconds 500
          continue
        }
        $nullCaps = 0
        $sig = Get-ContentSignature $cap.path
        Remove-Item -LiteralPath $cap.path -Force -ErrorAction SilentlyContinue
        if (-not $sig) {
          $nullCaps++
          if ($nullCaps -ge 3) { $reached = 'capture-failed'; break }
          Start-Sleep -Milliseconds 500
          continue
        }
        if ($lastSig -and (Compare-Signature $lastSig $sig)) {
          $lastChange = Get-Date
          $changes++
        }
        $lastSig = $sig
        if (((Get-Date) - $lastChange).TotalMilliseconds -ge $stableMs) { $reached = 'idle'; break }
        Start-Sleep -Milliseconds $pollMs
      }
      Write-Result ([pscustomobject]@{
          ok = $true; action = 'wait'; reached = $reached
          elapsedMs = [int](((Get-Date) - $started).TotalMilliseconds)
          stableMs = [int](((Get-Date) - $lastChange).TotalMilliseconds)
          changes = $changes; target = $target
        })
      break
    }

    default { throw ('unknown-action:' + $Action) }
  }
}

try {
  $bag = Read-Args
  Invoke-Ea $bag $Action
} catch {
  Write-Result ([pscustomobject]@{ ok = $false; action = $Action; error = $_.Exception.Message })
}