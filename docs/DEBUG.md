# Debugging the tablet

How to get into a running tablet, watch what it does, and replace parts of it
while it is running. The USB cable carries both the network link the SSH
session runs over and a serial console, so a broken desktop is still
reachable.

## The USB link

The bring-up initramfs creates the configfs gadget (`/sbin/init` in
`build/tapas-bringup/initramfs/init` does the setup) and binds it to the UDC at
boot, before the rootfs is mounted:

- `ffs.mtp` + `umtprd`: MTP storage exposed to the host while an active uid
  1000 session is unlocked.
- `ncm.usb0` (or `ecm.usb0`): an Ethernet link to the host; the tablet takes
  `172.16.42.1/24` on `usb0` and runs `dnsmasq`
  (`build/device/etc/dnsmasq.conf`) which hands the host `172.16.42.2`.
  The default profile uses NCM; if MTP fails to start, `xun-usb-mode` falls
  back to ECM + ACM.
- `acm.usb0`: a serial port, `ttyGS0` on the tablet and `/dev/ttyACM0` on the
  host, with a getty at 115200.

The gadget is rebuilt by `/usr/local/bin/xun-usb-mode default` from
`build/rootfs-init.sh`, so **plugging the cable into a running tablet needs
nothing enabled on it**. Nothing has to be plugged in at boot either;
unplugging and replugging the cable makes the host see a disconnect and a new
device a few seconds later. `xun-usb-mode` logs to `/var/log/xun-usb-mode.log`
and keeps a watcher that manages storage locking and deferred UDC binds. The
active profile is in `/run/xun-mtp/profile` (`mtp` or `ecm`); `xun-usb-mode
reconnect`, `suspend`, `resume`, `lock` and `unlock` drive the same state
machine. MTP storage under `/home/xun` and the SD card is only bind-mounted
into the responder's chroot while the desktop session is unlocked.

When a device is plugged into the tablet (OTG host mode) the WUSB3801 switches
DWC3 to host, so there is no UDC while that partner is attached; the profile is
rebuilt and the UDC rebound automatically when the partner is removed. The
UDC state tells whether the tablet side is attached:

```sh
cat /sys/class/udc/*/state     # "configured" once the host has enumerated it
```

On the host, after plugging in:

```sh
ip -br link            # a new interface, e.g. enp0s20f0u7
ip -4 addr show dev enp0s20f0u7
ping 172.16.42.1
```

NetworkManager usually takes the DHCP lease by itself. If the interface stays
without an address:

```sh
sudo ip addr add 172.16.42.2/24 dev enp0s20f0u7
sudo ip link set enp0s20f0u7 up
```

If no USB device appears at all:

- `lsusb` and `dmesg | tail` on the host: no enumeration means the cable has no
  data lines (charge-only cable) or the port is a charging port;
- the tablet may simply be off: press the power key for a second. The kernel
  clears the charger power-on triggers before a shutdown (see
  [`SESSION.md`](SESSION.md)), so plugging the cable does not necessarily start
  a tablet that was shut down on purpose;
- if the tablet is running, look at it: `ip -br link` should list `usb0` and
  `cat /sys/class/udc/*/state` should say `configured`. Unplug and replug the
  cable; the controller re-enumerates on connect. If the host still shows
  nothing, reboot the tablet with the cable connected, then check again;
- on a tablet connected over the serial console, the gadget can be checked and
  rebound by hand: `cat /sys/kernel/config/usb_gadget/g1/UDC` (the UDC name, or
  empty when it is not bound) and
  `echo $(ls /sys/class/udc | head -1) >/sys/kernel/config/usb_gadget/g1/UDC`.

### A device plugged into the tablet (OTG host mode)

Three separate things have to happen for a peripheral to enumerate: the
DWC3 role has to move to host, the charger has to source 5 V, and the PHY has
to let the connect through. In that order:

```sh
cat /sys/class/typec/port0/data_role       # "[host]" with a device attached
cat /sys/class/typec/port0/power_role      # "[source]"
cat /sys/class/usb_role/*/role             # host
ls /sys/bus/platform/devices/ | grep xhci  # the root hub only exists in host mode
dmesg | grep -iE "wusb3801|dwc3|xhci"
```

`data_role` stays `none`/`[device]` when the WUSB3801 does not see a SINK
partner; the boost stays off then, so the attached device is unpowered.
When the role is `host`, `xhci-hcd` exists and VBUS is measured at 5 V but
`dmesg` never prints `new high-speed USB device`, the QSCRATCH software
VBUS/session-valid override is still asserted: it keeps the QUSB2 PHY driving
DP/DM as a peripheral, so the connect edge never reaches the root port.
`build/patches/dwc3-qcom-legacy-role-switch.patch` is the fix for that (this
SoC binds the legacy `qcom,dwc3` glue, which has no role-switch notification of
its own) and it is still unverified on hardware.

## SSH

```sh
ssh -i build/ssh/xun_key -o StrictHostKeyChecking=no root@172.16.42.1
```

`build/ssh/xun_key` is a development key and is not in git (`build/` is
ignored). To recreate it, and install it on the tablet, use the serial console
or the root password (`xun`):

```sh
ssh-keygen -t ed25519 -f build/ssh/xun_key -N ''
# on the tablet:
mkdir -p /root/.ssh && cat >>/root/.ssh/authorized_keys   # paste xun_key.pub
chmod 700 /root/.ssh && chmod 600 /root/.ssh/authorized_keys
```

Useful commands on the tablet:

| What | Command |
| --- | --- |
| kernel log | `dmesg` (also `/tmp/last_kmsg` from the previous boot, from pstore) |
| boot and service state | `rc-status`, `rc-service <name> status` |
| sessions | `loginctl list-sessions`, `loginctl lock-session` |
| GNOME Shell log | `/tmp/gs.log` (the `build/device/usr/bin/gnome-shell` wrapper) |
| session log | `/tmp/session.log` (the `gnome-session` wrapper) |
| battery | `cat /sys/class/power_supply/sh366101/{capacity,voltage_now,temp,status}` |
| sound card | `cat /proc/asound/cards`, `aplay -l` |
| remoteprocs | `cat /sys/class/remoteproc/remoteproc*/{name,state}` |

`su xun -c` does not inherit the shell's session bus. The shell's own address
is in its environment:

```sh
P=$(pgrep -u xun -f '/usr/bin/gnome-shell.real$')
BUS=$(tr '\0' '\n' < /proc/$P/environ | sed -n 's/^DBUS_SESSION_BUS_ADDRESS=//p')
su xun -c "DBUS_SESSION_BUS_ADDRESS=$BUS XDG_RUNTIME_DIR=/run/user/1000 \
    gsettings get org.gnome.settings-daemon.plugins.power power-button-action"
```

## Serial console

The same cable exposes `/dev/ttyACM0` (the acm gadget). It is independent of
the network link and works when `usb0` does not:

```sh
sudo picocom -b 115200 /dev/ttyACM0     # or: screen /dev/ttyACM0 115200
```

The kernel also prints to the display (`console=tty0 consoleblank=0
loglevel=7` in `build/config/xun.config`), so the last lines are visible on the
tablet itself when nothing else works.

## Replacing the kernel and the rootfs files

See [`UPDATES.md`](UPDATES.md) for which updates preserve `/home` and the
other user data. This section is the short version.

```sh
cd build
./build-xun.sh                      # -> out/boot-xun.img
./deploy-boot.sh out/boot-xun.img   # writes boot_b over SSH, verifies the md5
ssh -i ssh/xun_key root@172.16.42.1 reboot
```

`deploy-boot.sh` needs the tablet at `172.16.42.1`; a boot takes 60-70 s,
GNOME included.

The userspace files (`build/device`, `build/ucm2`) are installed from the
tablet:

```sh
cd build
./deploy-rootfs.sh                  # run on the tablet, as root
```

It copies the files, creates `xun` if missing, runs `dconf update` and drops
greetd from the default runlevel. Reboot afterwards; restarting just GDM
(`rc-service gdm restart`) is enough for session settings but starts a new
session.

`/sbin/init` itself is not replaced by that script: it comes from
`build/rootfs-init.sh` when the rootfs image is built, and replacing the init of
a running system is only worth it when the image itself is being reinstalled.

## Fastboot and ADB

The bootloader accepts the image directly, which writes nothing:

```sh
fastboot boot out/boot-xun.img
```

Flashing to the inactive slot and switching to it:

```sh
fastboot flash boot_b out/boot-xun.img
fastboot --set-active=b
fastboot reboot
```

If the tablet ends up in the stock recovery, `adb reboot bootloader` (with USB
debugging working there) or a long power-key press gets it back. The boot slot
is marked good at boot by `build/device/etc/local.d/10-boot-success.start`
(`qbootctl -m`), so ABL does not fall back to recovery after a few boots.

## Freezes and reboots

The reported symptom is a screen that stops reacting while audio keeps playing,
which needs a forced reboot. Reproduced on Alpine, Debian and Arch alike with
the same trigger -- scrolling YouTube Shorts until an autoplay ad cuts in --
which rules out anything distro/rootfs-side (browser package, compositor,
userspace) and points at the shared boot chain: kernel, DTB or GPU/display
driver. The speed-bin patch below is applied unconditionally by
`build-xun.sh` on every kernel this tree builds (not an opt-in), and the
freeze still reproduces with it in place, so an overclocked GPU clock alone
does not explain it either. Still no captured trace of the freeze itself, so
the recovery path stays minimal and the evidence path stays open:

- ramoops is set up (`ramoops@5d000000` in `build/kernel-dts/sm6225-xiaomi-xun.dts`,
  `CONFIG_PSTORE_RAM=y`) and `build/device/etc/local.d/15-stability.start`
  mounts `/sys/fs/pstore` and copies it to `/var/log/pstore/`.
  `CONFIG_PSTORE_CONSOLE` is now also enabled (`build/config/xun.config`), so
  ramoops mirrors the console ring buffer continuously instead of writing a
  record only on a formal oops/panic -- needed because this freeze is a pure
  hang with no panic, confirmed by an empty `/var/log/pstore/` after a real
  freeze on a kernel built before this was turned on. An empty
  `/var/log/pstore/` on a kernel built *after* this change would mean the
  watchdog reset happened before ramoops' own periodic flush, not that the
  kernel stayed healthy.
- the systemd hardware watchdog (`etc/systemd/system.conf.d/xun-watchdog.conf`,
  now in both the Debian and Arch overlays, `CONFIG_QCOM_WDT`) is the only
  automatic reset. `kernel.hung_task_panic`, `kernel.panic` and
  `kernel.panic_on_oops` are deliberately **not** set: they rebooted the
  tablet over ordinary slow eMMC/SD I/O and destroyed the hung-task backtrace
  that explained it. `rcupdate.rcu_cpu_stall_suppress=1` is gone from the
  kernel command line for the same reason.

Suspects that are addressed in the kernel rather than in userspace:

- `build/patches/sm6225-gpu-speedbin.patch` — the GPU OPP table let fuse `0x9d`
  (157, speed bin 3) run at 785 MHz, while the vendor binning for that fuse
  stops at 745 MHz (same nominal CX corner). An overclocked Adreno 610 hangs
  under load and the DPU freeze that follows matches the symptom. After this
  patch a 157-fuse unit must show 745 MHz and no 785 MHz:

  ```sh
  cat /sys/class/devfreq/*gpu*/available_frequencies
  dmesg | grep -i "speed-bin"      # "missing support for speed-bin" = unknown fuse
  ```

  The capping only works when the fuse is readable and known: the GPU node takes
  `speed_bin` from the `gpu-speed-bin@6006` nvmem cell in `sm6225.dtsi`
  (`ADRENO_QUIRK_SOFTFUSE` is not set for A610, so there is no fallback),
  `fuse_to_supp_hw()` answers `UINT_MAX` for an unlisted fuse and
  `a6xx_set_supported_hw()` then falls back to `BIT(0)`, and a missing or
  unreadable cell returns `-ENOENT`, which skips
  `devm_pm_opp_set_supported_hw()` entirely and leaves every OPP available.
- `build/patches/msm-drm-drop-debug-leftovers.patch` — removes the fork's
  `return -19` in `_dpu_kms_initialize_dsi()` (a component bind failure is not
  retried, so a board whose DSI host probe deferred lost the display until the
  next boot) and the `pr_info`/`DRM_INFO` spam left in `dsi.c` and `dpu_kms.c`.

Neither is confirmed on hardware, and the speed-bin patch specifically is now
ruled out as a *sole* explanation: it is applied unconditionally on every
kernel this tree builds, yet the freeze still reproduces. A reliable trigger
has been reported: open YouTube (the mobile/Shorts feed) in the browser and
scroll until an autoplay ad cuts in -- the freeze reportedly follows within a
handful of videos, every time, on Alpine/Debian/Arch alike. That points at
rapid video-layer/plane churn (frequent format or size changes as the
compositor swaps between feed items and ad creative) rather than a sustained
high GPU clock, which fits a DPU/KMS atomic-commit race better than a plain
"GPU ran too hot" overclock story. Before blaming a new suspect, capture the
log of a freeze that happened *without* a watchdog reset: `dmesg -w` over SSH
into another machine, or `console=ttyMSM0` on the serial console, or (now
that `CONFIG_PSTORE_CONSOLE=y` is enabled) just `/var/log/pstore/` after the
watchdog's reset.

## Collecting state for a report

```sh
dmesg > /tmp/dmesg.txt
cat /proc/asound/cards /proc/asound/pcm > /tmp/audio.txt
cat /sys/class/power_supply/sh366101/* > /tmp/battery.txt 2>/dev/null
cat /proc/device-tree/model
```

Copy them over with `scp -i build/ssh/xun_key root@172.16.42.1:/tmp/dmesg.txt .`
