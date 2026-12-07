<#
.SYNOPSIS
    Keeps a Windows laptop and a cloud VDI / remote desktop session awake by
    gently drifting the mouse cursor (and optionally tapping an invisible key)
    whenever you have been idle for a while.

.DESCRIPTION
    * Uses SendInput, i.e. real input events. (Moving the cursor with
      SetCursorPos alone does NOT count as activity, which is why simple
      scripts often fail to stop VDI idle disconnects.)
    * The cursor drifts smoothly a few pixels along a small curve and is put
      back exactly where it was, so it doesn't get in your way.
    * It only acts when you have been idle. While you are working it
      stays out of your way.
    * Keeps the display and system awake (SetThreadExecutionState).
    * Turns off console "QuickEdit" mode. Otherwise one click inside the
      PowerShell window silently PAUSES the script, which is the most common
      reason these scripts "stop working".
    * Everything is put back to normal when you stop it (Ctrl+C or close).

    FOR A CLOUD VDI (Citrix, Azure Virtual Desktop, VMware Horizon, AWS
    WorkSpaces, RDP...):
      Run this script on your LOCAL laptop and keep the VDI window in focus
      (in front, ideally full screen). The input then travels into the VDI
      exactly like your real mouse does. Or pass -TargetWindow so the script
      brings the VDI window to the front by itself before each nudge.
      Running the script INSIDE the VDI often does not help, because many
      VDI systems only count input that comes from your own device.

.PARAMETER IntervalSeconds
    How long you must be idle before a nudge, and how often nudges repeat
    after that. Default 45. Keep it well below the VDI idle timeout.

.PARAMETER DurationMinutes
    Stop automatically after this many minutes. 0 (default) = run until stopped.

.PARAMETER StopAt
    Stop automatically at a clock time, e.g. -StopAt 18:30

.PARAMETER DriftPixels
    How far the cursor drifts, in pixels. Default 30.

.PARAMETER TargetWindow
    Part of the VDI window's title, e.g. "Citrix", "Remote Desktop",
    "Azure Virtual Desktop", "Horizon", "WorkSpaces". If set, that window is
    brought to the front before each nudge so the input reaches the VDI.

.PARAMETER NoKeyPress
    Don't tap the F15 key (F15 doesn't exist on normal keyboards and types
    nothing; it is only an extra "activity" signal).

.PARAMETER NoMouse
    Don't move the mouse (key press + stay-awake only).

.PARAMETER AlwaysNudge
    Nudge every interval even while you are actively using the computer.

.EXAMPLE
    .\keep_awake.ps1
.EXAMPLE
    .\keep_awake.ps1 -TargetWindow "Citrix" -IntervalSeconds 30
.EXAMPLE
    .\keep_awake.ps1 -StopAt 18:30 -DriftPixels 50
#>

[CmdletBinding()]
param(
    [ValidateRange(5, 3600)]  [int]$IntervalSeconds = 45,
    [ValidateRange(0, 10080)] [int]$DurationMinutes = 0,
    [string]$StopAt = '',
    [ValidateRange(2, 300)]   [int]$DriftPixels = 30,
    [string]$TargetWindow = '',
    [switch]$NoKeyPress,
    [switch]$NoMouse,
    [switch]$AlwaysNudge
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

# ---------------------------------------------------------------------------
# Native Windows functions
# ---------------------------------------------------------------------------
if (-not ('KeepAwakeTool.Native' -as [type])) {
    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;

namespace KeepAwakeTool {
    public static class Native {
        [StructLayout(LayoutKind.Sequential)]
        public struct POINT { public int X; public int Y; }

        [StructLayout(LayoutKind.Sequential)]
        public struct MOUSEINPUT {
            public int dx; public int dy; public uint mouseData;
            public uint dwFlags; public uint time; public IntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct KEYBDINPUT {
            public ushort wVk; public ushort wScan; public uint dwFlags;
            public uint time; public IntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Explicit)]
        public struct InputUnion {
            [FieldOffset(0)] public MOUSEINPUT mi;
            [FieldOffset(0)] public KEYBDINPUT ki;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct INPUT { public uint type; public InputUnion U; }

        [StructLayout(LayoutKind.Sequential)]
        public struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }

        [DllImport("user32.dll", SetLastError = true)]
        static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);
        [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT p);
        [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
        [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO lii);
        [DllImport("kernel32.dll")] static extern uint GetTickCount();
        [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint flags);
        [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        static extern int GetWindowText(IntPtr hWnd, StringBuilder sb, int max);
        [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
        [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int cmd);
        [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int n);
        [DllImport("kernel32.dll")] static extern bool GetConsoleMode(IntPtr h, out uint mode);
        [DllImport("kernel32.dll")] static extern bool SetConsoleMode(IntPtr h, uint mode);

        const uint INPUT_MOUSE = 0, INPUT_KEYBOARD = 1;
        const uint MOUSEEVENTF_MOVE = 0x0001, KEYEVENTF_KEYUP = 0x0002;

        public static uint IdleSeconds() {
            LASTINPUTINFO l = new LASTINPUTINFO();
            l.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
            if (!GetLastInputInfo(ref l)) return 0;
            return unchecked(GetTickCount() - l.dwTime) / 1000;
        }

        public static uint MoveRelative(int dx, int dy) {
            INPUT[] inp = new INPUT[1];
            inp[0].type = INPUT_MOUSE;
            inp[0].U.mi.dx = dx;
            inp[0].U.mi.dy = dy;
            inp[0].U.mi.dwFlags = MOUSEEVENTF_MOVE;
            return SendInput(1, inp, Marshal.SizeOf(typeof(INPUT)));
        }

        public static uint TapKey(ushort vk) {
            INPUT[] inp = new INPUT[2];
            inp[0].type = INPUT_KEYBOARD; inp[0].U.ki.wVk = vk;
            inp[1].type = INPUT_KEYBOARD; inp[1].U.ki.wVk = vk;
            inp[1].U.ki.dwFlags = KEYEVENTF_KEYUP;
            return SendInput(2, inp, Marshal.SizeOf(typeof(INPUT)));
        }

        public static string ForegroundTitle() {
            StringBuilder sb = new StringBuilder(512);
            GetWindowText(GetForegroundWindow(), sb, sb.Capacity);
            return sb.ToString();
        }

        // Turns off QuickEdit so clicking in the console can't pause the script.
        // Returns the old mode so it can be restored, or -1 if not a console.
        public static long DisableQuickEdit() {
            IntPtr h = GetStdHandle(-10);
            uint mode;
            if (!GetConsoleMode(h, out mode)) return -1;
            SetConsoleMode(h, (mode & ~0x0040u) | 0x0080u);
            return mode;
        }

        public static void RestoreConsoleMode(long mode) {
            if (mode < 0) return;
            SetConsoleMode(GetStdHandle(-10), (uint)mode);
        }
    }
}
'@
}

$N = [KeepAwakeTool.Native]

# ---------------------------------------------------------------------------
# Constants and helpers
# ---------------------------------------------------------------------------
$ES_CONTINUOUS       = [uint32]2147483648   # 0x80000000
$ES_SYSTEM_REQUIRED  = [uint32]1
$ES_DISPLAY_REQUIRED = [uint32]2
$VK_F15              = [uint16]0x7E
$SW_RESTORE          = 9

function Write-Log {
    param([string]$Message, [ConsoleColor]$Color = 'Gray')
    Write-Host ("[{0:HH:mm:ss}] {1}" -f (Get-Date), $Message) -ForegroundColor $Color
}

function Set-StayAwake {
    $null = $N::SetThreadExecutionState($ES_CONTINUOUS -bor $ES_SYSTEM_REQUIRED -bor $ES_DISPLAY_REQUIRED)
}

function Invoke-MouseDrift {
    param([int]$Pixels)

    $start = New-Object KeepAwakeTool.Native+POINT
    $null = $N::GetCursorPos([ref]$start)

    $angle = Get-Random -Minimum 0.0 -Maximum (2 * [Math]::PI)
    $dist  = Get-Random -Minimum ([Math]::Max(2, [int]($Pixels / 2))) -Maximum ($Pixels + 1)
    $bend  = (Get-Random -Minimum -0.35 -Maximum 0.35) * $dist   # gentle curve
    $cos = [Math]::Cos($angle); $sin = [Math]::Sin($angle)
    $steps = 30
    $px = 0; $py = 0

    # Drift out along a soft curve, then glide back along a straight line.
    foreach ($phase in 'out', 'back') {
        for ($i = 1; $i -le $steps; $i++) {
            $t = $i / $steps
            if ($phase -eq 'out') {
                $along = $dist * (1 - [Math]::Cos($t * [Math]::PI)) / 2   # ease in/out
                $side  = $bend * [Math]::Sin($t * [Math]::PI)
            } else {
                $along = $dist * (1 + [Math]::Cos($t * [Math]::PI)) / 2
                $side  = 0
            }
            $x = [int][Math]::Round($along * $cos - $side * $sin)
            $y = [int][Math]::Round($along * $sin + $side * $cos)
            if ($x -ne $px -or $y -ne $py) {
                $null = $N::MoveRelative($x - $px, $y - $py)
                $px = $x; $py = $y
            }
            Start-Sleep -Milliseconds 16
        }
        if ($phase -eq 'out') { Start-Sleep -Milliseconds 250 }
    }

    # Put the cursor back exactly where it was (mouse acceleration can leave it a pixel off).
    $null = $N::SetCursorPos($start.X, $start.Y)
}

$script:Shell = $null
function Invoke-FocusTarget {
    param([string]$TitlePart)

    if ($N::ForegroundTitle() -like "*$TitlePart*") { return $true }

    $proc = Get-Process -ErrorAction SilentlyContinue |
        Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero -and $_.MainWindowTitle -like "*$TitlePart*" } |
        Select-Object -First 1
    if (-not $proc) {
        Write-Log "No window with '$TitlePart' in its title was found." Yellow
        return $false
    }
    if ($N::IsIconic($proc.MainWindowHandle)) { $null = $N::ShowWindow($proc.MainWindowHandle, $SW_RESTORE) }
    if (-not $script:Shell) { $script:Shell = New-Object -ComObject WScript.Shell }
    $null = $script:Shell.AppActivate($proc.Id)
    Start-Sleep -Milliseconds 400
    return ($N::ForegroundTitle() -like "*$TitlePart*")
}

# ---------------------------------------------------------------------------
# Work out when to stop
# ---------------------------------------------------------------------------
$endTime = $null
if ($DurationMinutes -gt 0) { $endTime = (Get-Date).AddMinutes($DurationMinutes) }
if ($StopAt) {
    $t = [datetime]::Parse($StopAt)
    if ($t -le (Get-Date)) { $t = $t.AddDays(1) }
    if (-not $endTime -or $t -lt $endTime) { $endTime = $t }
}

# ---------------------------------------------------------------------------
# Main loop
# ---------------------------------------------------------------------------
$oldTitle = $Host.UI.RawUI.WindowTitle
$oldConsoleMode = -1
$nudges = 0; $skips = 0
$startTime = Get-Date

try {
    $oldConsoleMode = $N::DisableQuickEdit()
    $Host.UI.RawUI.WindowTitle = 'Keep Awake - running (Ctrl+C to stop)'
    Set-StayAwake

    Write-Host ''
    Write-Host '  KEEP AWAKE is running' -ForegroundColor Green
    Write-Host '  ---------------------' -ForegroundColor Green
    Write-Host ("  Nudge after       : {0} s idle" -f $IntervalSeconds)
    Write-Host ("  Mouse drift       : {0}" -f $(if ($NoMouse) { 'off' } else { "up to $DriftPixels px" }))
    Write-Host ("  F15 key tap       : {0}" -f $(if ($NoKeyPress) { 'off' } else { 'on' }))
    Write-Host ("  VDI window        : {0}" -f $(if ($TargetWindow) { "'$TargetWindow' (brought to front)" } else { 'not set - keep your VDI window in front' }))
    Write-Host ("  Stops at          : {0}" -f $(if ($endTime) { $endTime.ToString('ddd HH:mm') } else { 'when you press Ctrl+C' }))
    Write-Host ''

    $nextCheck = (Get-Date).AddSeconds($IntervalSeconds)

    while (-not $endTime -or (Get-Date) -lt $endTime) {
        Start-Sleep -Seconds 1
        if ((Get-Date) -lt $nextCheck) { continue }

        Set-StayAwake
        $idle = $N::IdleSeconds()
        if (-not $AlwaysNudge -and $idle -lt ($IntervalSeconds - 1)) {
            # You're using the computer: check again exactly when you'd hit the idle limit.
            $skips++
            Write-Log ("You're active (idle {0}s) - no nudge needed." -f $idle) DarkGray
            $nextCheck = (Get-Date).AddSeconds([Math]::Max(1, $IntervalSeconds - $idle))
            continue
        }

        if ($TargetWindow) {
            if (-not (Invoke-FocusTarget $TargetWindow)) {
                Write-Log "Couldn't bring '$TargetWindow' to the front; nudging anyway." Yellow
            }
        }
        if (-not $NoMouse)    { Invoke-MouseDrift -Pixels $DriftPixels }
        if (-not $NoKeyPress) { $null = $N::TapKey($VK_F15) }
        $nudges++
        Write-Log ("Nudged (idle {0}s) - window: {1}" -f $idle, $N::ForegroundTitle()) Cyan
        $nextCheck = (Get-Date).AddSeconds($IntervalSeconds)
    }
    Write-Log 'Reached the stop time.' Green
}
catch {
    Write-Host ''
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host 'Press Enter to close...'
    $null = Read-Host
}
finally {
    $null = $N::SetThreadExecutionState($ES_CONTINUOUS)
    $N::RestoreConsoleMode($oldConsoleMode)
    $Host.UI.RawUI.WindowTitle = $oldTitle
    $ran = (Get-Date) - $startTime
    Write-Host ''
    Write-Host ("Stopped after {0:hh\:mm\:ss}. {1} nudges, {2} skipped while you were active." -f $ran, $nudges, $skips) -ForegroundColor Green
    Write-Host 'Normal sleep / lock settings are back.' -ForegroundColor Green
}
