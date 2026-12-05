"""
keep_awake.py - Keep your laptop awake and stop the screen from locking.

Works on Windows, macOS and Linux with plain Python 3 (no pip installs).

Usage:
    python keep_awake.py                # run until you press Ctrl+C
    python keep_awake.py --minutes 120  # run for 2 hours, then stop
    python keep_awake.py --interval 30  # "nudge" every 30 seconds (default 60)

How it works:
    * Windows: tells the OS the system and display are in use
      (SetThreadExecutionState) and taps the invisible F15 key every
      interval, so idle-lock timers also reset. F15 does nothing in
      normal apps, so it won't type anything.
    * macOS:   runs the built-in `caffeinate` tool.
    * Linux:   uses `systemd-inhibit` if present and resets the X11
      screensaver/idle timer with `xdotool` or `xset` if installed.

Press Ctrl+C to stop; normal sleep/lock behaviour is restored right away.
"""

import argparse
import platform
import shutil
import subprocess
import sys
import time
from datetime import datetime, timedelta

SYSTEM = platform.system()


# --------------------------------------------------------------------------
# Windows
# --------------------------------------------------------------------------
class WindowsAwake:
    ES_CONTINUOUS = 0x80000000
    ES_SYSTEM_REQUIRED = 0x00000001
    ES_DISPLAY_REQUIRED = 0x00000002
    VK_F15 = 0x7E
    KEYEVENTF_KEYUP = 0x0002

    def __init__(self):
        import ctypes

        self.kernel32 = ctypes.windll.kernel32
        self.user32 = ctypes.windll.user32

    def start(self):
        self.kernel32.SetThreadExecutionState(
            self.ES_CONTINUOUS | self.ES_SYSTEM_REQUIRED | self.ES_DISPLAY_REQUIRED
        )

    def nudge(self):
        # Re-assert the state and tap F15 to reset the idle/lock timer.
        self.start()
        self.user32.keybd_event(self.VK_F15, 0, 0, 0)
        self.user32.keybd_event(self.VK_F15, 0, self.KEYEVENTF_KEYUP, 0)

    def stop(self):
        self.kernel32.SetThreadExecutionState(self.ES_CONTINUOUS)


# --------------------------------------------------------------------------
# macOS
# --------------------------------------------------------------------------
class MacAwake:
    def __init__(self):
        self.proc = None

    def start(self):
        # -d display, -i idle, -m disk, -s system, -u declare user active
        self.proc = subprocess.Popen(["caffeinate", "-dimsu"])

    def nudge(self):
        # -u marks the user as active for a few seconds (resets idle timer).
        subprocess.run(["caffeinate", "-u", "-t", "1"], check=False)
        if self.proc and self.proc.poll() is not None:
            self.start()

    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()


# --------------------------------------------------------------------------
# Linux
# --------------------------------------------------------------------------
class LinuxAwake:
    def __init__(self):
        self.proc = None
        self.xdotool = shutil.which("xdotool")
        self.xset = shutil.which("xset")

    def start(self):
        if shutil.which("systemd-inhibit"):
            self.proc = subprocess.Popen(
                [
                    "systemd-inhibit",
                    "--what=idle:sleep:handle-lid-switch",
                    "--who=keep_awake.py",
                    "--why=User asked to keep the laptop awake",
                    "--mode=block",
                    "sleep", "infinity",
                ]
            )
        if not (self.proc or self.xdotool or self.xset):
            print("Warning: none of systemd-inhibit, xdotool or xset found; "
                  "install xdotool for best results.")

    def nudge(self):
        if self.xdotool:
            subprocess.run([self.xdotool, "key", "F15"], check=False,
                           stderr=subprocess.DEVNULL)
        elif self.xset:
            subprocess.run([self.xset, "s", "reset"], check=False,
                           stderr=subprocess.DEVNULL)

    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()


def get_backend():
    if SYSTEM == "Windows":
        return WindowsAwake()
    if SYSTEM == "Darwin":
        return MacAwake()
    if SYSTEM == "Linux":
        return LinuxAwake()
    sys.exit(f"Unsupported operating system: {SYSTEM}")


def main():
    parser = argparse.ArgumentParser(description="Keep the laptop awake and unlocked.")
    parser.add_argument("--minutes", type=float, default=0,
                        help="Stop after this many minutes (default: run until Ctrl+C).")
    parser.add_argument("--interval", type=float, default=60,
                        help="Seconds between nudges (default: 60).")
    args = parser.parse_args()

    backend = get_backend()
    end_time = (datetime.now() + timedelta(minutes=args.minutes)) if args.minutes > 0 else None

    backend.start()
    print(f"Keeping your {SYSTEM} laptop awake. Press Ctrl+C to stop.")
    if end_time:
        print(f"Will stop automatically at {end_time:%H:%M:%S}.")

    try:
        while end_time is None or datetime.now() < end_time:
            backend.nudge()
            print(f"\r[{datetime.now():%H:%M:%S}] still awake...", end="", flush=True)
            sleep_for = args.interval
            if end_time:
                sleep_for = min(sleep_for, max(0, (end_time - datetime.now()).total_seconds()))
            time.sleep(sleep_for)
    except KeyboardInterrupt:
        pass
    finally:
        backend.stop()
        print("\nStopped. Normal sleep/lock settings are back.")


if __name__ == "__main__":
    main()
