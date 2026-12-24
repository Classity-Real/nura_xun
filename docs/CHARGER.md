# Charger and battery state

The tablet charges through a TI BQ2589X charger (a BQ25890-compatible part
with part number 4). Linux runs the mainline `bq25890` driver for it, so
charging status, input current limit and the USB charger type reach upower
and GNOME.

## Hardware

| Part | |
| --- | --- |
| Charger | BQ2589X at address 0x6a on `i2c1` (4a84000) |
| Interrupt | GPIO 84, falling edge, pull-up |
| Battery gauge | SH366101 at 0x55 on `i2c2`, see the driver in `build/kernel-battery/` |
| USB type | BQ2589X forced D+/D- detection after gadget pull-up release (SDP/CDP/DCP) |
| Fast charge | BQ2589X HVDCP handshake, 9 V from a Quick Charge adapter |

The node in `build/kernel-dts/sm6225-xiaomi-xun.dts` uses the stock board
values in the mainline units (µA/µV):

```
ti,charge-current = <3600000>;              /* 3.6 A into the cell */
ti,battery-regulation-voltage = <4450000>;  /* 4.45 V */
ti,termination-current = <450000>;
ti,precharge-current = <128000>;
ti,minimum-sys-voltage = <3500000>;
ti,boost-voltage = <5000000>;               /* OTG boost */
ti,boost-max-current = <1200000>;
ti,enable-termination;
```

## Driver change

The mainline driver knows the TI part numbers (0, 1 for BQ25890, 2/3 for
BQ25892/96, 5 for BQ25895) and refuses anything else. The BQ2589X reports
part number **4**, so `build/patches/bq2589x-id.patch` maps it to the
BQ25890 register map and adds the `ti,bq2589x-1` compatible used by the stock
device tree. `build/patches/bq2589x-quickcharge.patch` adds the HVDCP setup
and the fast-charge input limits. `build-xun.sh` applies both;
`CONFIG_CHARGER_BQ25890=y` is already in the base config.

## What userspace sees

The charger registers as the power supply `bq25890-charger-0`:

```sh
P=/sys/class/power_supply/bq25890-charger-0
cat $P/online                       # 1 when a charger is connected
cat $P/status                       # Charging / Full / Not charging
cat $P/usb_type                     # SDP / CDP / DCP (or Unknown until DPDM)
cat $P/constant_charge_current      # limit in µA
cat $P/constant_charge_voltage      # regulation in µV
cat $P/input_current_limit          # USB input limit in µA
```

upower picks it up as line power:

```sh
upower -i /org/freedesktop/UPower/devices/line_power_bq25890_charger_0
upower -i /org/freedesktop/UPower/devices/battery_sh366101
```

`/proc/interrupts` should list `bq25890_irq` on GPIO 84; the driver updates
the state from that interrupt.

On a PC's USB port the charger detects SDP and limits the input to 500 mA; a
wall charger is detected as DCP and the driver allows the full 2 A. The
`usb_type` attribute shows which one was detected.

**Battery state on AC:** when the battery is full, the fuel gauge measures the
tablet's own consumption as a small discharge current (-34 mA here). The
SH366101 driver therefore reports `Full` when the charger is online and the
charge is at least 99%, so upower shows "fully charged" instead of
"discharging" while the cable is connected.

## Fast charging (18 W)

The tablet's 18 W mode is Quick Charge 2.0/3.0 at 9 V, negotiated by the
BQ2589X over D+/D-. The driver enables the HVDCP handshake and keeps the
MaxCharge 12 V bit clear, so a QC adapter settles at 9 V. It also raises the
input limit from the chip's 1.5 A MaxCharge default to 2 A. With the 3.6 A cell
current from the DTS this draws the full 18 W from a 9 V / 2 A adapter (about
16 W reaches the cell; the rest covers conversion losses and the system load).

## USB gadget coordination

The USB gadget shares the D+/D- data path with the charger controller.
The default composite profile is MTP + NCM + ACM and is managed by
`/usr/local/bin/xun-usb-mode`; the DPDM watcher releases its UDC binding
rather than assuming the bring-up ECM-only gadget. When the gadget pull-up remains asserted during cable attach, it
can interfere with BC1.2 / Quick Charge detection and leave the charger at
its conservative 500 mA unknown-source limit.

The DTS no longer enables immediate hardware auto-DPDM. The patched charger driver schedules forced DPDM after the VBUS attach interrupt, giving the rootfs watcher time to release the gadget pull-up first. The rootfs starts `/etc/local.d/75-usb-dpdm.start`. On a new VBUS attach
it temporarily clears the configfs gadget's `UDC` binding (releasing the
pull-up), holds it disconnected for 2 seconds so the BQ2589X detection pass
and retry can finish, then restores the same UDC. It does not unbind or reset
the DWC3 controller. The window holds `/run/xun-mtp/udc.lock` (the same lock
`xun-usb-mode` uses for gadget teardown and rebinds) and is skipped while a
suspend is in progress. `80-usb-reconnect.start` observes
`/run/xun-usb-dpdm.lock`, the suspend marker and the OTG host role, so it does
not race the charger-detection window or a host-mode session.

A charger already present during boot is not needlessly disconnected: the
initramfs leaves the gadget unbound while the charger driver performs its
initial detection, before rootfs-init binds the gadget.

This is a Linux-side coordination fix, not USB-PD/PPS negotiation. Expected
limits remain SDP 5 V/500 mA, DCP 5 V/2 A, CC-advertised current up to 5 V/3 A,
and QC2/3 up to 9 V/2 A (18 W). The SC2150 PD controller is not used because
it does not respond on I2C in the current bring-up.

With a QC adapter attached, `usb_type` still reports `DCP` — the power-supply
class has no separate HVDCP value — but the input limit and the charger
registers show the negotiation:

```sh
P=/sys/class/power_supply/bq25890-charger-0
cat $P/input_current_limit      # 2000000 on a 9 V adapter
cat $P/constant_charge_current  # 3584000 (3.584 A)

# regmap debugfs: 0b[7:5] = 100 (MaxCharge), 11[6:0] = 64 -> 9.0 V
cat /sys/kernel/debug/regmap/2-006a/registers | sed -n '12p;18p'
```

`0b` (VBUS_STAT) changes from `0x34` (SDP, 5 V) to a value with bits 7:5 set
to `100`; `11` (VBUS ADC) reads 24 at 5 V and 64 at 9 V in bits 6:0 (100 mV
steps above 2.6 V, bit 7 is VBUS_GD).

The input limit follows the detected source: 500 mA on SDP, 1.5 A on CDP,
2 A on DCP/HVDCP and the CC-advertised current on `Unknown`. A 5 V DCP adapter
therefore charges at up to 10 W; only a QC adapter that raises VBUS to 9 V
reaches 18 W.

The BQ2589X does not always run its D+/D- detection on a fresh attach and can
report the source as `Unknown` (VBUS_STAT `101`). The driver retries the
detection up to twice per plug:

```text
bq25890-charger 2-006a: VBUS online, type 5
bq25890-charger 2-006a: re-running D+/D- detection (1)
bq25890-charger 2-006a: VBUS type 3: input current limit 2000000 uA
```

`type 5` is `Unknown`; `type 3` is DCP. If both retries still end in `type 5`,
the source did not present a BC1.2/QC signature at all. That is what happens
with a PD-only USB-C charger (for example the Xiaomi 100 W PD/PPS charger).

## USB OTG host mode

The Type-C port is a dual-role port. `build/patches/wusb3801-typec-role-switch.patch`
makes the WUSB3801 driver drive the DWC3 role switch from the detected
partner: an attached device (partner SINK) sets `USB_ROLE_HOST`, an attached
host (partner SRC) sets `USB_ROLE_DEVICE`, and removal clears the role.
On the host side the WUSB3801 enables its `vbus-supply`
(`usb_otg_vbus`, PM6125 GPIO 1 / `usb_eldo9`), which asks the SC89890H part of
the charger to turn on the 5 V boost and then disables it on disconnect. When
the last host-mode partner is removed the role returns to device and DWC3
recreates the UDC, so the peripheral gadget re-enumerates.

The SC89890H uses a different boost encoding from the TI BQ25890:
`REG0A[7:4]` selects `(VBUS - 3.9 V) / 100 mV` and `REG0A[2:0]` selects the
current-limit index. `build/patches/bq2589x-sc89890h-otg.patch` programs
`0x0b` (5 V) and `0x02` (1.2 A) before enabling `REG03[5]` (`OTG_CFG`).
Charging and boost are mutually exclusive: the patch reads `REG03[4]`
(`CHG_CFG`) before boost, disables charging only if it was enabled, and
re-enables it when boost is turned off or if boost setup fails. The driver's
`ti,boost-voltage` / `ti,boost-max-current` properties stay in the DTS as the
description of the intended rail, while the SC89890H path uses the encoding
above.

While a host-mode partner is connected DWC3 runs without a gadget UDC, so
`xun-usb-mode` defers the UDC bind. Its watcher binds the UDC again once the
controller returns to peripheral mode. Because some directly connected HID
devices (keyboards, mice) do not survive deep suspend on this xHCI
controller, the suspend hook records whether a direct HID interface is
present and, on resume, unbinds and rebinds the `xhci-hcd` platform device
before rebuilding the gadget.

## USB-C PD-only supplies (15 W)

The tablet cannot negotiate PD: the stock device tree's SC2150 PD controller
at 0x4e does not answer on `i2c1` on this board and there is no mainline driver
for it. A PD-only charger therefore stays at 5 V, but it is not limited to the
BQ2589X's 500 mA "unknown source" default. The WUSB3801 Type-C controller
reports the current the supply advertises on CC, and the charger uses that
when D+/D- detection ends in `Unknown`:

```sh
cat /sys/class/power_supply/wusb3801/online               # 1
cat /sys/class/power_supply/wusb3801/input_current_limit  # 3000000 for 5 V/3 A
cat /sys/class/typec/port0/power_operation_mode           # "3.0A"
```

The input limit is capped at 3 A, so a 5 V/3 A supply charges at 15 W input.
Measured with the Xiaomi 100 W PD charger: about 2.25 A into a 4.06 V cell
(9.2 W at the battery), with the cell around 43 °C after a couple of minutes.
The QC path is unchanged: a QC adapter is detected as DCP/HVDCP and still uses
9 V/2 A (18 W).

The WUSB3801 needs a state-machine reset at probe; this board otherwise leaves
its CC status at zero. `build/patches/wusb3801-typec-psy.patch` adds that reset
and publishes the CC current as the `wusb3801` power supply.

## Limits

- No USB Power Delivery / PPS negotiation: the 18 W mode uses the BQ2589X's
  Quick Charge handshake, not the Type-C CC lines.
- USB OTG host mode is limited to USB 2.0 High-Speed on this port; USB3 and
  DisplayPort alternate mode are not configured.
- Charging while the tablet is powered off is still the bootloader's
  configuration: Linux only runs when the tablet is on.
- The charger's JEITA temperature windows are left at the chip defaults; the
  vendor driver implements software JEITA that is not ported.
