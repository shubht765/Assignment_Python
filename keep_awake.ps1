# keep_awake.ps1 - Keep a Windows laptop awake and unlocked (no Python needed).
#
# Run:  right-click the file > "Run with PowerShell"
#   or: powershell -ExecutionPolicy Bypass -File .\keep_awake.ps1
# Stop: press Ctrl+C or close the window.

$IntervalSeconds = 60

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class Awake {
    [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);
    [DllImport("user32.dll")]   public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
}
"@

$ES_CONTINUOUS       = [uint32]"0x80000000"
$ES_SYSTEM_REQUIRED  = [uint32]"0x00000001"
$ES_DISPLAY_REQUIRED = [uint32]"0x00000002"
$VK_F15 = 0x7E   # invisible key: resets the idle timer without typing anything

Write-Host "Keeping this laptop awake. Press Ctrl+C to stop."
try {
    while ($true) {
        [Awake]::SetThreadExecutionState($ES_CONTINUOUS -bor $ES_SYSTEM_REQUIRED -bor $ES_DISPLAY_REQUIRED) | Out-Null
        [Awake]::keybd_event($VK_F15, 0, 0, [UIntPtr]::Zero)
        [Awake]::keybd_event($VK_F15, 0, 2, [UIntPtr]::Zero)
        Write-Host -NoNewline "`r[$(Get-Date -Format HH:mm:ss)] still awake..."
        Start-Sleep -Seconds $IntervalSeconds
    }
}
finally {
    [Awake]::SetThreadExecutionState($ES_CONTINUOUS) | Out-Null
    Write-Host "`nStopped. Normal sleep/lock settings are back."
}
