# Linux on the ThinkPad X1 Fold (Gen 1)

Patches and setup scripts that make [Omarchy](https://omarchy.org/) (Arch Linux + Hyprland)
work on the original 13.3" Lenovo ThinkPad X1 Fold, whose Intel Lakefield chip Linux never
fully supported. [`ROADBLOCKS.md`](ROADBLOCKS.md) lists every problem, its cause and its fix,
and says which part of this repository installs each one.

## Kernel updates

Several fixes are patched kernel modules (graphics, Bluetooth, battery, keyboard dock, touch,
and the webcam's virtual camera). A module is built for one exact kernel version, so after a
kernel update Linux would quietly fall back to the stock drivers: a slow desktop, no Bluetooth,
no battery level. The setup scripts install automatic rebuilds so you don't have to do anything:

- **Graphics, Bluetooth and battery** are rebuilt by a pacman hook whenever the kernel package
  is installed or upgraded, as part of the update itself: the update shows the build output and
  only finishes (and Omarchy only asks to reboot) once the new drivers are installed. The graphics
  rebuild takes about 4 minutes (longer while the machine is busy), the others about a minute or
  less. Each rebuild fetches only the driver source it needs for the new kernel (a few seconds),
  applies the patch, builds, checks and installs the module, and runs before the update builds
  the boot image, so the image already holds the modules the early boot needs (the graphics
  driver for the boot splash and password prompt; Bluetooth if the Fold keyboard is set up to
  type the disk password). If a rebuild is interrupted or fails (no network, for example), it is
  retried at the next boot in the background, with a desktop notification when it is done.
- **Keyboard dock and touch** are DKMS modules, and **the webcam's virtual camera** is the
  distribution's `v4l2loopback-dkms` package; pacman's DKMS hook rebuilds them.
- **Source is verified.** The rebuilds share one build library (`lib/lkf-build.sh`) that only
  builds from a kernel release tag signed by the stable kernel maintainer (key pinned in
  `lib/keys/`); if the signature doesn't check out, nothing is built. The touch driver is
  fetched by exact commit hash.
- **If a patch no longer applies** to a new kernel, the rebuild says so in its notification and
  leaves the stock driver in place, so the machine still boots, just without that fix.

Useful commands:
- Every `setup.sh` has `--check`, which shows whether its part is installed and current.
- Build logs of the automatic rebuilds: `journalctl -t lkf-i915-build` (or `lkf-bt-build`,
  `lkf-ish-build`). A `setup.sh` run in the foreground prints to the terminal instead.
- The user that build notifications go to is set in `/etc/lkf/config`.
- If the display ever fails to come up after an update: at the boot menu (Limine) press **E**
  and add `module_blacklist=i915` to get back to the basic (slow) framebuffer.

## License

GPL-2.0-only (see [`LICENSE`](LICENSE)), except where a file states its own license: the webcam
relay (`cam-lkf/relay/`) and `audio-lkf/autobuild/lkf-mic-fadein.c` are MIT. Patches to other
projects (the kernel, the ithc touch driver, intel-media-driver, Omarchy) are also subject to
those projects' licenses.
