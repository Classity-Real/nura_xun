#!/usr/bin/env python3
"""
touch_diag.py - Diagnose touch/display coordinate mismatch on xun (Redmi Pad SE)

Run as root or with access to /dev/input and /sys.
For Mutter / GNOME queries it will try to source the session env of the
running gnome-shell.real process belonging to user xun (uid 1000).

Usage:
  python3 tools/touch_diag.py
  python3 tools/touch_diag.py --event /dev/input/event3
  python3 tools/touch_diag.py --seconds 8
"""

import argparse
import os
import struct
import sys
import time
from pathlib import Path

# Expected logical panel for this device after scaling
EXPECTED_X = 1200
EXPECTED_Y = 1920

# Known FT8203 native grid (from driver comments / downstream)
NATIVE_W = 1536
NATIVE_H = 2400


def read_sysfs(path, default=None):
    try:
        return Path(path).read_text().strip()
    except Exception:
        return default


def find_touch_sysfs():
    """Locate the ft8203 (or similar) device under /sys/class/input or i2c/spi."""
    candidates = []
    for p in Path("/sys/class/input").glob("event*"):
        name = read_sysfs(p / "device" / "name") or ""
        if "ft8203" in name.lower() or "focaltech" in name.lower() or "touch" in name.lower():
            candidates.append(p)
    # also look for last_raw / raw_w style nodes common on this driver
    for root in Path("/sys").rglob("last_raw"):
        return root.parent
    if candidates:
        return candidates[0] / "device"
    return None


def dump_kernel_abs(event_path):
    print("=== Kernel / sysfs ABS ranges ===")
    # eventN -> device -> abs info is under the event or the input device
    event = Path(event_path)
    device = event / "device" if (event / "device").exists() else event.parent

    # Standard input abs paths
    for axis, label in [("abs0", "ABS_X / ABS_MT_POSITION_X"),
                        ("abs1", "ABS_Y / ABS_MT_POSITION_Y")]:
        # try both layouts
        for base in [device, event, Path(f"/sys/class/input/{event.name}/device")]:
            min_v = read_sysfs(base / axis / "min")
            max_v = read_sysfs(base / axis / "max")
            if min_v is not None and max_v is not None:
                print(f"  {label}: min={min_v} max={max_v}")
                break
        else:
            print(f"  {label}: (not found in sysfs)")

    # FT8203 specific nodes if present
    touch_root = find_touch_sysfs()
    if touch_root:
        print(f"\n  Touch driver root: {touch_root}")
        for name in ["raw_w", "raw_h", "last_raw", "invert_x", "invert_y",
                     "touchscreen-inverted-x", "touchscreen-inverted-y"]:
            val = read_sysfs(touch_root / name)
            if val is not None:
                print(f"  {name} = {val}")
            # also search one level deeper
            for p in touch_root.rglob(name):
                print(f"  {p.relative_to(touch_root)} = {read_sysfs(p)}")
    else:
        print("  (no ft8203-style last_raw/raw_w node found)")

    print(f"\n  Expected after driver scale: 0..{EXPECTED_X-1} x 0..{EXPECTED_Y-1}")
    print(f"  Native controller grid (reference): {NATIVE_W} x {NATIVE_H}")


def dump_input_props(event_path):
    print("\n=== Input device properties ===")
    # INPUT_PROP_DIRECT etc via /sys
    event = Path(event_path)
    props = read_sysfs(event / "device" / "properties") or read_sysfs(event / "properties")
    if props:
        print(f"  properties bitmask: {props}")
        try:
            bits = int(props, 0)
            # INPUT_PROP_DIRECT = 1 << 1? actually bit 1 is POINTER, bit 0 DIRECT? 
            # From input.h: INPUT_PROP_POINTER=0, INPUT_PROP_DIRECT=1, ...
            print(f"  INPUT_PROP_DIRECT  : {bool(bits & (1 << 1))}")
            print(f"  INPUT_PROP_POINTER : {bool(bits & (1 << 0))}")
        except Exception:
            pass
    name = read_sysfs(event / "device" / "name") or read_sysfs(event / "name")
    print(f"  name: {name}")


def find_gnome_env():
    """Return env dict with DBUS_SESSION_BUS_ADDRESS etc from gnome-shell.real of uid 1000."""
    env = {}
    for proc in Path("/proc").iterdir():
        if not proc.name.isdigit():
            continue
        try:
            status = (proc / "status").read_text()
            if "Uid:\t1000" not in status and "Uid:\t1000\t" not in status:
                continue
            cmdline = (proc / "cmdline").read_bytes().replace(b"\0", b" ").decode(errors="ignore")
            if "gnome-shell" not in cmdline:
                continue
            environ = (proc / "environ").read_bytes().split(b"\0")
            for entry in environ:
                if b"=" not in entry:
                    continue
                k, v = entry.split(b"=", 1)
                k = k.decode()
                if k in ("DBUS_SESSION_BUS_ADDRESS", "WAYLAND_DISPLAY",
                         "XDG_RUNTIME_DIR", "DISPLAY", "XDG_SESSION_TYPE"):
                    env[k] = v.decode()
            if env.get("DBUS_SESSION_BUS_ADDRESS"):
                return env
        except Exception:
            continue
    return env


def dump_mutter_and_libinput():
    print("\n=== Mutter / libinput / GNOME side ===")
    env = find_gnome_env()
    if not env:
        print("  Could not locate gnome-shell.real environ for uid 1000.")
        print("  Skipping DBus queries. Source the session env manually if needed.")
        return

    print(f"  Found session env: WAYLAND_DISPLAY={env.get('WAYLAND_DISPLAY')}")
    print(f"                     XDG_RUNTIME_DIR={env.get('XDG_RUNTIME_DIR')}")

    # Run a few diagnostic commands with the session env
    import subprocess
    full_env = os.environ.copy()
    full_env.update(env)

    cmds = [
        # Mutter logical monitors + transform
        ["gdbus", "call", "--session",
         "--dest", "org.gnome.Mutter.DisplayConfig",
         "--object-path", "/org/gnome/Mutter/DisplayConfig",
         "--method", "org.gnome.Mutter.DisplayConfig.GetCurrentState"],
        # libinput list-devices (shows Size= and Calibration)
        ["libinput", "list-devices"],
    ]

    for cmd in cmds:
        try:
            r = subprocess.run(cmd, env=full_env, capture_output=True, text=True, timeout=8)
            out = (r.stdout or "") + (r.stderr or "")
            print(f"\n  $ {' '.join(cmd)}")
            # Truncate very long GetCurrentState output a bit for readability
            lines = out.strip().splitlines()
            if len(lines) > 80:
                print("\n".join(lines[:40]))
                print(f"  ... ({len(lines)-80} lines omitted) ...")
                print("\n".join(lines[-40:]))
            else:
                print(out.strip() or "(no output)")
        except Exception as e:
            print(f"  Failed ({cmd[0]}): {e}")


def live_capture(event_path, seconds=6):
    print(f"\n=== Live capture from {event_path} ({seconds}s) ===")
    print("  Touch the screen in several places (corners + center).")
    print("  Recording ABS_MT_POSITION_X/Y (code 0x35 / 0x36) ...")

    # EV_ABS codes
    ABS_MT_POSITION_X = 0x35
    ABS_MT_POSITION_Y = 0x36
    EV_ABS = 0x03

    # input_event is 24 bytes on 64-bit (timeval 16 + type 2 + code 2 + value 4)
    fmt = "llHHi"
    size = struct.calcsize(fmt)

    xs, ys = [], []
    try:
        with open(event_path, "rb") as f:
            # set non-blocking-ish by using a short timeout via select if available
            import select
            end = time.time() + seconds
            while time.time() < end:
                r, _, _ = select.select([f], [], [], 0.2)
                if not r:
                    continue
                data = f.read(size)
                if len(data) < size:
                    continue
                _, _, typ, code, value = struct.unpack(fmt, data)
                if typ == EV_ABS:
                    if code == ABS_MT_POSITION_X:
                        xs.append(value)
                    elif code == ABS_MT_POSITION_Y:
                        ys.append(value)
    except PermissionError:
        print("  Permission denied reading event node. Run as root.")
        return
    except Exception as e:
        print(f"  Capture error: {e}")
        return

    if not xs and not ys:
        print("  No ABS_MT events seen. Try again and make sure you touch the panel.")
        return

    def stats(vals, name):
        if not vals:
            print(f"  {name}: no samples")
            return
        print(f"  {name}: n={len(vals)}  min={min(vals)}  max={max(vals)}  "
              f"span={max(vals)-min(vals)}  last={vals[-1]}")

    stats(xs, "X")
    stats(ys, "Y")
    print(f"\n  If kernel span is ~0..{EXPECTED_X-1} / 0..{EXPECTED_Y-1} but browser")
    print(f"  only sees a small corner, the compression is above the kernel")
    print(f"  (libinput calibration matrix / Size field or Mutter transform).")


def main():
    ap = argparse.ArgumentParser(description="xun touch coordinate diagnostic")
    ap.add_argument("--event", default="/dev/input/event3",
                    help="evdev node (default /dev/input/event3)")
    ap.add_argument("--seconds", type=int, default=6,
                    help="live capture duration")
    ap.add_argument("--no-live", action="store_true",
                    help="skip live capture")
    args = ap.parse_args()

    print("touch_diag.py  -  xun (Redmi Pad SE / SM6225) touch diagnosis")
    print("Panel expected logical size: {}x{} (portrait)\n".format(EXPECTED_X, EXPECTED_Y))

    if not Path(args.event).exists():
        print(f"ERROR: {args.event} does not exist")
        # try to list available event nodes
        print("Available /dev/input/event* :")
        for p in sorted(Path("/dev/input").glob("event*")):
            name = read_sysfs(f"/sys/class/input/{p.name}/device/name") or "?"
            print(f"  {p}  ({name})")
        sys.exit(1)

    dump_kernel_abs(args.event)
    dump_input_props(args.event)
    dump_mutter_and_libinput()

    if not args.no_live:
        live_capture(args.event, args.seconds)

    print("\nDone.")


if __name__ == "__main__":
    main()
