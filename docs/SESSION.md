# Session, desktop, and power management

The Redmi Pad SE (xun, SM6225) userdata image uses **XFCE desktop components on the labwc Wayland compositor**. SDDM starts the Wayland session automatically for the `xun` account.

## Accounts

| Account | Password | Purpose |
| --- | --- | --- |
| `xun` (uid 1000) | `xun` in the image builder | Daily desktop account |
| `root` | Set by the rootfs builder | System administration and recovery |

The local SDDM passwordless-login rule is scoped to the `sddm` PAM service and the `nopasswdlogin` group. It does not grant administrative privileges.

## XFCE on Wayland

- `labwc` is the Wayland compositor and window manager.
- `xfce4-panel`, `xfdesktop`, `xfsettingsd`, and `xfce4-power-manager` provide the XFCE desktop experience.
- `xfwm4` and `xfce4-session` are deliberately not started: labwc owns the Wayland display and window management.
- `xwayland` provides compatibility for applications that still require X11.
- `wvkbd-mobintl` provides an on-screen keyboard for touch input.
- `xdg-desktop-portal-wlr` and `xdg-desktop-portal-gtk` provide Wayland desktop portal integration.

The SDDM session is registered at `build/device/usr/share/wayland-sessions/xfce-labwc.desktop`; autologin selects `Session=xfce-labwc` in `build/device/etc/sddm.conf.d/autologin.conf`.

The compositor starts the XFCE components from `build/device/home/xun/.config/labwc/autostart`. Do not add `xfwm4` or `xfce4-session` to this startup file: they would compete with labwc for window management.

## Startup services

`build/device/etc/local.d/50-xfce.start` starts D-Bus, elogind, polkit, creates the compatibility seat directory used by desktop components, and starts SDDM. The full image builder copies the device overlay from `build/device` into the root filesystem.

To deploy the overlay on an already-running system, run `build/deploy-rootfs.sh` as root and reboot. That script removes obsolete GNOME and Plasma startup hooks.

## Touchscreen orientation

The XFCE/labwc configuration does not change kernel panel orientation, touchscreen axis ranges, or touch coordinate transforms. Keep the existing xun portrait touch configuration unchanged.

## Power management

The xun kernel and device tree handle panel, touchscreen, PMIC, suspend, and power-off behavior. The desktop power manager is installed for user-facing battery and power settings; it does not replace the platform-specific kernel power-off support.
