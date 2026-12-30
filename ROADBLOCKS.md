# Native Linux on the ThinkPad X1 Fold (Gen 1): roadblocks and resolutions

Every problem hit while getting Linux ([Omarchy](https://omarchy.org/), which is Arch Linux with
the Hyprland desktop) running natively on the original 13.3" Lenovo ThinkPad X1 Fold: what it
looked like, what caused it, and how it is resolved today.

## Background: why this laptop is hard

The X1 Fold uses **Intel Lakefield**, a short-lived 2020 chip built only for a handful of
foldable and dual-screen devices. Intel never finished Linux support for it. The Linux graphics
driver (`i915`) and the graphics library (Mesa) have no entry for its graphics hardware, so
out of the box Linux falls back to a basic framebuffer with all drawing done on the CPU.

Lakefield's graphics are closely related to Intel's **Ice Lake** (10th-generation laptop
chips), which Linux supports well. The approach throughout is to **tell the driver to treat
Lakefield as Ice Lake**, then fix each place where Lakefield differs. Intel's public Lakefield
programming manuals ([Intel docs](https://www.intel.com/content/www/us/en/docs/graphics-for-linux/developer-reference/1-0/hybrid-processors-lakefield.html);
local copies in `i915-lkf/prm/`, not in git) describe those differences: the display engine is
"display 11.5", neither Ice Lake nor anything later. Where the right settings are unknown, the
answer is often to copy what the firmware or Lenovo's Windows drivers do.

The graphics changes live in one patch to the kernel's `i915` driver
(`i915-lkf/lakefield-9840.patch`, about 870 lines of diff), gated on this one GPU (PCI ID
`8086:9840`). It is built as a replacement driver module and rebuilt automatically whenever the
kernel is updated (see `README.md`). The other hardware (Bluetooth, battery, keyboard dock,
touch, camera, audio) has its own small patch or setup, listed at the end.

## Summary

| # | Roadblock | Status |
|---|-----------|--------|
| 1 | Graphics chipset not recognized (slow desktop, boot crash, desktop crash, no video decoding) | ✅ Resolved (patch; Mesa via ID-overlay service) |
| 2 | GPU hangs whenever anything is drawn with it | ✅ Resolved (patch) |
| 3 | Black screen after the boot splash | ✅ Resolved (patch) |
| 4 | Built-in display: black after blanking or suspend, log full of PHY warnings | ✅ Resolved (patch) |
| 5 | Display power management: warnings, then display freezes after long screen-off | ✅ Resolved (patch: Lakefield power wells, DC states off) |
| 6 | External monitors over USB-C | ⏳ Not done (needs driver work) |
| 7 | Bluetooth never appears | ✅ Resolved (patched serial Bluetooth driver; fast link, headphones work) |
| 8 | No battery level | ✅ Resolved (sensor-hub udev rule + patched EC-Lite driver) |
| 9 | Boot splash flickers and is upside down | ✅ Resolved (driver in the initramfs + panel orientation option) |
| 10 | Keyboard on the screen: half-screen desktop | ✅ Resolved (dock driver + half-screen mode + Hyprland helper) |
| 11 | Screen doesn't turn with the device | ✅ Resolved (automatic rotation) |
| 12 | Webcam picture is rotated | ✅ Resolved (GPU webcam relay) |
| 13 | No sound at all | ✅ Resolved: speakers + internal microphones (DSP driver, Lenovo's firmware) |
| 14 | No touchscreen or pen | ✅ Resolved (patched out-of-tree THC driver) |
| 15 | Slow, laggy desktop after a kernel update | ✅ Resolved (driver builds run inside the update) |

---

## 1. Graphics chipset not recognized

**Symptom.** Out of the box everything on screen was sluggish: the renderer was `llvmpipe`
(Mesa's CPU renderer), and the kernel option `i915.force_probe=9840` made no difference. Once
the driver was told about the GPU, the boot splash froze (one boot ended in a kernel crash while
setting up the USB-C ports). Once the driver loaded, Hyprland crashed on startup: "Driver does
not support the 0x9840 PCI ID." And with GPU rendering working, videos were still decoded on
the CPU: `vainfo` said "iHD_drv_video.so init failed".

**Cause.** Four separate lists of supported hardware leave Lakefield out:
- **The graphics driver's GPU list** lacks `9840`. `force_probe` only unlocks GPUs that *are*
  listed but marked experimental, so Linux fell back to a generic firmware framebuffer
  (`simpledrm`).
- **The graphics driver's chipset (PCH) list** lacks Lakefield's companion chip, which handles
  things like monitor plug detection. With an unknown PCH the driver skipped building its table
  of plug-detection signals, and the USB-C code later read from that missing table.
- **Mesa's GPU list**, which the desktop and apps use, lacks `9840` too, and current Mesa has no
  environment variable to override the GPU identity.
- **Intel's video driver** (`intel-media-driver`, "iHD") has its own list, and asks the kernel
  for the GPU's ID rather than reading the file Mesa uses.

**Resolution.**
- The i915 patch adds `9840` to the driver's lists (graphics core and display engine),
  describes it as Ice Lake, and identifies Lakefield's PCH as the closely related Ice Lake PCH.
- For Mesa, a small system service (`lkf-mesa-pciid.service`, enabled) overlays the sysfs file
  Mesa reads the GPU ID from with Ice Lake's ID (`8a52`); the kernel is unaffected. This is a
  workaround; it is needed for GPU rendering (OpenGL and Vulkan).
- For video, the i915 patch reports the GPU to programs as Ice Lake GT2 (`0x8a52`, the same 64
  execution units), so the **unmodified** video driver from the distribution accepts it: H.264,
  HEVC (8- and 10-bit) and VP9 decode on the GPU bit-for-bit identical to software, with no GPU
  hangs. Chromium uses it out of the box (1080p, no dropped frames). mpv leaves hardware
  decoding off by default, so `~/.config/mpv/mpv.conf` sets `hwdec=vaapi`. AV1, which this GPU
  can't decode, plays on the CPU. (`media-lkf/` held an earlier patched video driver; it is
  retired, and its `setup.sh --remove` cleans up an old install.)

## 2. GPU hangs whenever anything is drawn with it

**Symptom.** With Mesa accepting the GPU, every attempt to draw (the desktop, or a single test
triangle) hung the GPU. The driver reset it and the desktop crashed over and over.

**Cause.** Lakefield's GPU can only use 36-bit addresses (the first 64 GB of its private address
space), like its sibling Elkhart Lake. Described as Ice Lake, the driver told Mesa that 48 bits
were available, and Mesa placed its buffers above 64 GB, where the GPU fetches from the wrong
memory. The saved hang reports showed correct commands that the GPU never ran, and a test
program running a tiny command at chosen addresses works below 64 GB and hangs from 64 GB up.

**Resolution.** The patch gives Lakefield a 36-bit address space (as for Elkhart Lake); the
driver passes that on to Mesa, which keeps its buffers in reach. The desktop renders on the GPU:
Hyprland's CPU use is about 3% (it was ~400% with CPU rendering), WebGL runs at the screen's
60 fps, Vulkan works, there are no GPU hangs (also across suspend), and an idle desktop leaves
the GPU asleep 99% of the time. Going back to CPU rendering is described in `CLAUDE.md`.

## 3. Black screen after the boot splash

**Symptom.** The screen went black as soon as the boot splash finished.

**Cause.** The driver normally takes over the firmware's working display setup. Before doing
so it compares the firmware's settings with its own; a one-bit difference in a display clock
field that the hardware ignores in this configuration made it redo the whole setup, and its
from-scratch setup didn't work on Lakefield (#4).

**Resolution.** The patch writes that field the way the firmware does, so the settings match
and the working setup is kept.

## 4. Built-in display: black after blanking or suspend, log full of PHY warnings

**Symptom.**
- The kernel log filled with thousands of warnings about unexpected display calibration
  values, each with a stack trace.
- Anything that turned the display off and on (screen blanking, lock screen timeout) left it
  black until reboot.
- After suspend the machine resumed but the screen stayed black; the driver reported that the
  display link never became ready.

**Cause.** The panel is a MIPI DSI panel, and Lakefield drives it through a MIPI **D-PHY**, not
Ice Lake's "combo PHY". The driver treated it as a combo PHY:
- It looked for the combo PHY's calibration block, which doesn't exist here (reads return
  all-ones), so every time the display woke from power saving it concluded the PHY was
  uninitialized, complained, and re-initialized it.
- It programmed the transmitter settings in Ice Lake's layout, so some went to the wrong place
  and others were never set: commands reached the panel, the high-speed picture signal didn't.
- Suspend puts the display into its deepest power state, which erases a few bits in the D-PHY's
  clock-control register (0x162030) that the firmware sets at boot and the driver never
  touches.

**Resolution.** On Lakefield the patch skips the non-existent calibration block (while still
checking the PHY's real power state), and before every panel power-on writes back the
firmware's known-good transmitter settings (24 values, the D-PHY's per-lane registers) and the
clock-control bits. Blanking, the lock screen, and short and long suspends all work.

## 5. Display power management differs from Ice Lake: warnings, then display freezes

**Symptom.** Power-well-2 timeout and fuse warnings at every boot and resume, "Unclaimed write
to register 0x64834" at suspend, and "Unclaimed read from register 0x6f400" during mode changes;
nothing visibly broke. Once those were fixed, the screen sometimes didn't come back after it
had been off for a while (idle lock, or folded to sleep): the kernel complained about the
display clock and display buffer power, then timed out. Sometimes the whole machine froze
during a suspend/resume instead.

**Cause.** Lakefield's display engine ("display 11.5" in Intel's manuals) lacks several pieces
of Ice Lake's power management:
- **There is no power well 2.** Lakefield has power wells 1, 3, 4 and 5 only; the driver used
  Ice Lake's list and waited in vain for well 2.
- **0x64834** is Ice Lake's panel-self-refresh interrupt mask. Lakefield has one mask per
  transcoder (at 0x60814), the layout the driver uses for newer chips.
- **0x6f400** belongs to Ice Lake's eDP transcoder. Lakefield's panel uses the DSI transcoder;
  there is no eDP one (nor Ice Lake's shared display-compression registers).
- **There are no DC5/DC6 power-saving states.** Ice Lake's display drops into them while the
  screen is off, with a small Intel display firmware (DMC) saving and restoring its settings.
  Lakefield's manual documents only DC9 (system suspend) and a "display clock off between
  frames" mode that needs a command-mode panel (this panel runs in video mode). The firmware
  Linux loads is Ice Lake's (there is no Lakefield one in linux-firmware), and it saves and
  restores registers Lakefield doesn't have. The missing power well 2 happened to keep DC5 from
  ever being allowed; with the power wells correct, the display entered DC5, and touching the
  display while it is in DC5 stalls the CPU. Windows' driver for this laptop carries its own
  Lakefield firmware with no DC5/DC6 code.

**Resolution.** The patch gives Lakefield its own power-well list (Ice Lake's without well 2;
well 3 takes over its duties), the per-transcoder interrupt mask, and a display description
without the eDP transcoder and the shared compression registers, and turns the display DC states
off by default (DC9 for suspend stays on; an explicit `i915.enable_dc=N` still overrides). The
warnings are gone, and the display comes back every time, after long screen-offs and folding to
sleep. That is also what Windows does on this machine, so no power saving is lost compared with
it. (The "pre-production" label from the unknown chip revision is cosmetic.)

## 6. External monitors over USB-C — **not done**

**Status.** Untested, and expected to fail rather than just show nothing. Lakefield's USB-C
ports use a different PHY (Intel "DKL") than Ice Lake's, and the driver's Ice Lake USB-C code
programs the wrong one; pipes B/C sit in power wells 3/4. The power-well part is fixed (#5),
but the DKL PHY code still has to be ported: real driver work. HDMI/DP audio over USB-C is also
unavailable (the audio side's i915 link refuses GPU `9840`).

## 7. Bluetooth never appears

**Symptom.** Wi-Fi works, but the kernel never creates a Bluetooth adapter, so the Bluetooth
service is skipped at every boot. The BIOS setting is enabled.

**Cause.** Wi-Fi and Bluetooth share the radio card (Intel AX200). On most laptops its
Bluetooth half is a USB device, but Lakefield's USB controller has only two USB2 ports, both
taken. Here Bluetooth is wired to a **serial port (UART)** instead: ACPI device
`\_SB.PCI0.UA01.BTH0`, ID `INT33E4`, on the serial controller at `00:1e.1`, with a power ("kill")
line and a wake interrupt. The chip is the AX200's Bluetooth core (Intel "CcP"). Linux's Intel
serial-Bluetooth driver only knows `INT33E1`/`INT33E3` and expects a terminal device, which
doesn't exist here because the kernel's serial-device framework (serdev) owns the port.

**Resolution.** `bt-lkf/hci-intel-int33e4.patch` extends Linux's Intel serial-Bluetooth driver
(`hci_intel.c` in `hci_uart`) with a serdev driver for `INT33E4` and the CcP chip;
`bt-lkf/autobuild/setup.sh` installs it and rebuilds it on kernel updates. How it runs the chip:
- **Speed.** The chip's firmware always starts at 115200 baud, too slow for audio, and refuses
  Linux's usual speed command (`0xfc06`). Lenovo's Windows driver uses Intel command
  **`0xfc10`** (speed in bits per second) instead, and so does this driver: the firmware
  upload runs at **6 Mbaud** (about 3.5 s; the serial port's ceiling is 6.25 M and Windows
  stops at 6 M), and the running firmware is switched to **3,686,400 baud** (Windows' setting).
  The chip changes speed *before* it answers, so the driver holds the line's flow control while
  both sides switch; if the chip doesn't answer at the new speed the driver stays at 115200.
  With this, wireless headphones play music (A2DP).
- **Off means off.** Bluetooth "off" drops the chip's power line, so the next start always
  begins in a fresh bootloader at a known speed.
- **Suspend.** The chip loses its firmware in sleep and wakes in its bootloader. On resume the
  driver switches its side to 115200 at once (the Bluetooth core's own after-sleep commands then
  fail fast instead of timing out) and reloads the firmware **4 seconds** after wake. Uploads
  started within ~2 s of wake fail about one time in four (a host-side effect in the first
  seconds after resume); from 3 s on they don't. Bluetooth is back about 8 s after waking.
- **Retry.** A failed start-up powers the chip off for a second and tries again, up to three
  times (the last at 3 Mbaud); if all fail the chip stays off so the next switch-on starts
  cleanly.

**The Fold's own keyboard.** It advertises its name ("Lenovo Fold") only inside Microsoft's
"Swift Pair" data, so Linux shows it as a bare address, and Omarchy's Bluetooth menu hides
unnamed devices. A small user service, `lkf-swiftpair-alias` (installed by the Bluetooth
`setup.sh`), names such devices from that data, so the keyboard appears in the menu and pairs
with one click.

**Typing the disk password with the Fold keyboard (optional).** `bt-lkf/autobuild/setup.sh
--initramfs` starts Bluetooth in the early-boot environment so the paired keyboard can type the
LUKS password. The early-boot image gets its own minimal user list (D-Bus refuses to run
without one) and switches the radio off at hand-over, so the normal system reconnects the
keyboard cleanly. Trade-off: the keyboard's pairing keys sit on the unencrypted boot partition,
so someone with the disk and a radio recording of your typing could recover what was typed. Only
the Fold keyboard's keys are stored. Re-pairing the keyboard needs the command again.

**Headphone audio occasionally cuts out — under investigation.** Wireless (A2DP) audio
works, but now and then stops until the headphones are disconnected and reconnected (twice on
2026-10-26, WH-1000XM6). At that moment PipeWire logs "Missing completion reports for packet":
the controller stops confirming that sent audio packets went out, so the kernel runs out of
send credits and nothing more reaches the headphones (the request to pause the stream times
out too). The radio link itself stays up (a late reply still arrives), and our UART driver logs
no errors. Once, the controller then answered commands only late (more than 2 s) for minutes,
until a reboot. Not yet known: whether the controller firmware or the UART path holds things
up, and whether another link at the same time matters (the Fold keyboard's fast low-energy
link, the headphones' head-tracking sensor link, or Wi-Fi traffic on the shared radio).
Recorded stalls (2026-10-26, LDAC codec) show the controller stopping to take anything from the
system, in mid-stream: no more audio gets out (afterwards one packet every 5-8 s) and it answers
no commands, not even ones that need no radio, while it still delivers keyboard input to the
system. It stays that way until the chip is reset. Disconnecting the headphones doesn't help, and
neither does the Bluetooth switch in the menu (switching off itself needs commands, which time
out). Linux's own stall watchdog never fires (the occasional late packet keeps resetting it).
Windows' driver has its own timeout detection and recovery for this controller.

**Workaround:** `rfkill block bluetooth; sleep 3; rfkill unblock bluetooth` (no sudo), then
reconnect the headphones: this resets the chip and it works again.
**Fix: AAC instead of LDAC.** Wireless audio played without a stall on the AAC codec, so the
Bluetooth `setup.sh` now limits the codecs offered to light ones (AAC, SBC; call audio unchanged:
`/etc/wireplumber/wireplumber.conf.d/52-lkf-bt-codecs.conf`). LDAC, aptX HD and the other
high-bitrate codecs are not offered. At normal listening the difference to LDAC is hard to hear.
**Safety net:** should a stall still happen, the driver detects it (audio queued, nothing
confirmed for 3 s, and the controller doesn't answer a local command), logs the state of the
UART lines and resets the chip like after a suspend. The keyboard reconnects by itself; the
headphones have to be reconnected by hand.

**Upstream.** A patch series for the same machine ([bluez/bluetooth-next PR
#821](https://github.com/bluez/bluetooth-next/pull/821)) keeps the link at 115200 and has no
suspend handling; it should get feedback rather than be adopted.

---

## 8. No battery level

**Symptom.** No battery in the top bar; only the charger, always "plugged in".

**Cause.** There is no ordinary embedded controller. The battery is read through the
**Integrated Sensor Hub (ISH)**, a small processor that also runs the motion sensors, via a
firmware device called "EC-Lite" (`\_SB.ECLT`, ID `INT3538`) on which the battery
(`\_SB.BAT1`) depends. Linux has drivers for both, but neither recognised Lakefield:
- the ISH driver (`intel_ish_ipc`) doesn't list Lakefield's ISH (`8086:98fc`), so the EC-Lite
  never came up and the battery was held back;
- the EC-Lite driver (`intel_ishtp_eclite`, written for Elkhart Lake) only looks for
  `INTC1035`, and its 384-byte data buffer is too small for Lakefield's 424 bytes, where the
  battery details live.

The firmware also never announces charger changes the standard way, and sends events in bursts
(a plug or unplug produces 4–10, including USB-C ones), of which the stock EC-Lite driver
keeps only the last.

**Resolution.**
- A udev rule (`90-lkf-ish.rules`) has the ISH driver take Lakefield's ISH at boot. This also
  brings up the accelerometer, gyroscopes and other sensors used for rotation (#11). The rule
  also lets the ISH wake the machine from sleep: the lid's events come through the ISH, and the
  ISH driver only allows that by default on Elkhart Lake. So **unfolding wakes the machine**.
- A patch to the EC-Lite driver (`ish-lkf/ishtp-eclite-lkf.patch`, rebuilt on every kernel
  update) adds `INT3538`, the 424-byte buffer, an event queue (no lost events, duplicates
  merged), and charger/battery change notifications at start-up and after each firmware event,
  so the charger status and the USB-C power source are always current.
- **Suspend.** The firmware queries the ISH while it is already asleep on the way into and out
  of sleep, and each query waited out a 2-second timeout. While the ISH sleeps the driver now
  fails those queries at once and holds the ISH's own events until it resumes (running them
  then would leave the lid stuck "closed"), and after every resume it re-reads the lid, charger
  and battery. This takes about
  3 s off each suspend plus resume.

**Result.** Charge, state, power draw, cycles and health read correctly, UPower estimates the
time left, and plugging/unplugging shows within ~2 s. With a replacement battery it reports
about 50 Wh, its full design capacity. Cosmetic leftovers: right after plugging in, the bar shows the plain battery icon for
~10 s (UPower reports 0 W until its next refresh, which Omarchy's bar reads as "charge limit
reached"), and one or two "Error reading AC Adapter state" lines per resume. **Open:** about one fold in three suspends the device, wakes it within a few seconds, and
suspends it again 30 s later. The ISH wakes it with a battery telemetry event (0x15) that only
Intel's power-management framework uses: it reports changes in battery power draw, and arrives
every 2 s for a few seconds after the device is folded, just as the first suspend happens. The
firmware's "display off" notice (which fails on Linux) turned out not to matter. Linux cannot
ignore the event without losing wake-on-unfold, so at most the 30 s can be shortened. Not fixed.

---

## 9. Boot splash flickers and is upside down

**Symptom.** Until the disk password was entered, the top ~100 pixels of the boot splash
flickered, and the splash was upside down (the firmware's Lenovo logo was upright).

**Cause.**
- *Flicker:* the patched i915 wasn't in the initramfs (the early-boot system that asks for the
  password), so that stage ran on the basic framebuffer with the firmware's display settings.
- *Upside down:* the panel is mounted upside down. Linux learns the mounting from the video BIOS
  table, which claims 0°, and the kernel has no model-specific fix for the X1 Fold.

**Resolution.**
- The initramfs includes i915, so it drives the password prompt: no flicker. The automatic
  rebuild after kernel updates (see `README.md`), `install.sh` and `uninstall.sh` rebuild the
  initramfs after installing the module.
- A kernel option (drop-in `/etc/limine-entry-tool.d/lkf-panel-orientation.conf`) tells Linux
  the panel orientation:
  `video=DSI-1:1536x1032,panel_orientation=upside_down,rotate=180`. `panel_orientation` makes
  the splash upright. `rotate=180` is needed because otherwise the kernel's text console flips
  the screen in the display hardware and Hyprland never resets that, which inverts mouse motion;
  with it the hardware stays unrotated and Hyprland's monitor config keeps `transform=2`. The
  text console, rarely seen, is upside down. The mode is the half-screen one so the password
  prompt stays above a docked keyboard (#10).

## 10. Keyboard on the screen: half-screen desktop

**Goal.** The Fold's party trick: put the magnetic keyboard on the lower half of the screen and
the desktop shrinks to the upper half, like a small laptop. On Linux nothing happened.

**Cause.** The firmware has a device for this, `\_SB.DEVD` (ACPI ID `LEN009E`): the ISH notices
the keyboard and the firmware signals `DEVD` (a system notification), which also reports the
visible area. Linux has no driver for `LEN009E`, so the signal went nowhere.

**Resolution.**
- A small driver (`fold-lkf/lkf_fold_dock.c`, DKMS) for `LEN009E` exposes the state in
  `/sys/bus/platform/devices/LEN009E:00/docked` (1 = keyboard on the screen), re-read after
  resume, and as an input switch ("Lenovo X1 Fold keyboard dock", tablet-mode type) that
  Hyprland can bind to.
- The display patch adds a second panel mode, 1536x1032. The display hardware shows the picture
  unscaled on the top part of the panel and nothing on the rest (OLED pixels off). Switching
  modes doesn't blank the screen. 1032 rows reach about 1 mm into the fold (user choice 2026-10-26: 1040 cut off the bottom slightly; 1000 before 2026-10-19), and keep the size a
  multiple of 8, which Hyprland's 1.6 scale needs (the firmware's own 1042 rows don't).
- `fold-dock.lua`, loaded from `~/.config/hypr/monitors.lua`, switches Hyprland to that mode
  while the keyboard is on the screen and back when it's removed. It reacts to the input switch
  instantly, with a 5-second poll as fallback, and keeps retrying until the applied mode matches
  (so a desktop started with the keyboard already docked also switches). (A fullscreen video
  used to end up under the top bar after a switch; that came from the shell problem in #11 and
  went away with its fix.)

The boot splash and password prompt always use the top part (#9): the kernel option names the
half mode, and the splash prefers a mode the user chose.

## 11. Screen doesn't turn with the device

**Symptom.** Held sideways or upside down, the picture stayed fixed.

**Cause.** With the ISH running (#8) its sensors appear as standard Linux sensors, but the
service that turns accelerometer readings into an orientation, `iio-sensor-proxy`, wasn't
installed, and nothing told Hyprland. No per-model correction is needed.

**Resolution.** `fold-lkf/autobuild/setup.sh` installs `iio-sensor-proxy` and a small user
service, `lkf-rotate`, which writes the orientation to a file and tells Hyprland. The
half-screen helper (#10) turns the picture by that amount on top of the panel's 180° base
setting; while the keyboard lies on the screen the laptop pose is kept. `lkf-rotate lock` /
`unlock` / `toggle` hold or release the current orientation. (The sensor is never read from
Hyprland's config code directly: each read waits for the ISH and would stall the desktop.)

**Turning slowly again after a reboot (2026-10-16).** The picture took up to 5 s to follow.
The rotation service could start before the desktop session had published how to reach
Hyprland, so its instant "turn now" request always failed and only Hyprland's slow backup check
turned the picture. The service now starts after the session and finds Hyprland by itself if
it still can't see it; a failing request is logged (`journalctl --user -u lkf-rotate`).

**Bar and wallpaper flash after each turn or dock change (2026-10-14).** The picture turned at
once, then about 0.25 s later the bar and the wallpaper vanished and came back. Cause: Omarchy's
shell (`Ui/ScreenMoveRemap.qml`) unmaps and remaps both whenever the screen's position signals
fire, meant for a monitor that moved in the layout; Quickshell fires those signals on every size
change too, although the panel stays at 0,0. Fix: `fold-lkf/omarchy-shell-remap.patch` makes it
react only when the position really changes (a real move still remaps). The packaged file is
patched by `fold-lkf/autobuild/setup.sh` and again after every Omarchy update by the pacman hook
`92-lkf-omarchy-shell.hook`; if Omarchy rewrites the file the hook only warns
(`journalctl -t lkf-omarchy-shell`). Verified by the user 2026-10-14: the flash is gone. Submitted upstream as
https://github.com/omacom/omarchy/pull/15615 (open, 2026-10-16; write-up in `fold-lkf/upstream/`).

---

## 12. Webcam picture is rotated

**Symptom.** The webcam's picture was sideways in the laptop pose and didn't follow the device's
orientation.

**Cause.** The camera (SunplusIT, USB `174f:118e`, a standard UVC webcam) is mounted to suit one
landscape pose; nothing turns its picture for the others, and apps read it directly.

**Resolution.** A relay (`cam-lkf/setup.sh`). `v4l2loopback` provides a virtual camera,
"Integrated Camera" (`/dev/video10`, 1280x720 at 30 fps), and the service `lkf-camera-relay`
feeds it the real camera's picture turned by the orientation `lkf-rotate` reports (#11),
including the rotation lock. A udev rule hides the real camera from apps (the infrared
face-login camera is left alone).
- The real camera only runs while an app reads the virtual one, plus 2 s grace.
- Turning the device mid-call changes the picture from the next frame, without a gap.
- Portrait poses get black bars at the sides (`LKF_CAMERA_PORTRAIT=fill` crops instead), since
  apps can't cope with a camera changing shape mid-stream.
- The picture stays on the GPU: the camera's JPEGs are decoded by the video driver (#1), and a
  Vulkan compute shader turns, crops, converts and pads them in one step; the CPU copies the
  finished frame once. Cost: **about 4% of one core**. Vulkan does the turning because the video
  driver's own scaling/rotation engine hangs the GPU.
- v4l2loopback gets 8 buffers; with its default of 2, apps received only 15 fps.

---

## 13. No sound at all

**Symptom.** No sound device; PipeWire showed only "Dummy Output".

**Hardware.** Audio controller PCI `8086:98c8` (with DSP); codec Realtek ALC287 on the HD-Audio
link, wired only to the internal speakers (no headphone jack). The microphones are a 4-mic
digital (PDM) array on the DSP, not the codec. The firmware's SoundWire entries are unused
reference-BIOS leftovers (they cause 16 harmless ACPI errors at boot).

**Cause.**
- No driver bound. Linux's DSP-selection helper has no Lakefield entry and answers "legacy
  HD-Audio driver", which doesn't list `98c8`; the DSP driver `avs` does list it but defers to
  that answer.
- Intel's Lakefield DSP firmware in linux-firmware is **rejected by the security engine** on this
  machine (`CSE_VALIDATION_FAILED`). Lenovo's own image (same signing key, but flagged as a
  production image) is accepted.
- 32-bit microphone capture freezes inside the DSP as soon as any playback starts; 16-bit
  capture runs fine alongside playback.

**Resolution** (`audio-lkf/autobuild/setup.sh`; takes effect after a reboot; stock `avs` module,
no kernel patch):
- `snd_intel_dspcfg dsp_driver=4` makes `avs` take the controller.
- Lenovo's DSP firmware (`dsp_fw_release.bin` 10.28.0.5995 from Lenovo's Windows audio package;
  it can't go in git, so `setup.sh` downloads the package once, checksummed, and extracts it
  with `innoextract`) is installed to `/usr/lib/firmware/updates/intel/avs/lkf/`.
- A udev rule sets the DSP's mic gain to unity (it starts at 0 = silence); WirePlumber forces
  16-bit capture.
- A PipeWire filter-chain, "Built-in Microphone" (the default source), averages the 4 mics and
  adds +30 dB (the raw signal is very quiet). A tiny plugin (`lkf-mic-fadein.c`) mutes the first
  150 ms of every recording and fades in, hiding a DC-offset pop the DSP produces at each start.
  The DSP only runs while something records.
- `setup.sh --check` shows the state, `--legacy` binds the plain HD-Audio driver instead
  (speakers only, no mics), `--remove` undoes everything.

Audio survives suspend. Rarely (a few in a hundred resumes) the DSP firmware fails to load on
resume and the kernel logs an error; sound still works, because the driver boots the DSP fresh
when the next sound starts.

**Not done.** HDMI/DP audio over USB-C (#6). Wake-on-voice, echo cancellation and Dolby
(Lenovo's DSP libraries) are not attempted.

## 14. No touchscreen or pen

**Symptom.** Neither finger nor pen did anything; no input device existed.

**Cause.** The digitizer (Wacom `WCOM5102`) sits behind the **Touch Host Controller** (THC, PCI
`00:11.0`, `8086:98d0`), which runs in the older "IPTS" mode. The kernel's own THC drivers only
cover Meteor Lake and newer and need settings this firmware doesn't provide. The out-of-tree
driver **ithc** (github.com/quo/ithc-linux, also used by linux-surface) supports exactly this
controller; the in-tree `wacom` driver then handles the HID reports. One hardware flaw remains:
- **The THC's MSI interrupts carry the wrong requester ID** (`01:05.0`, a device that doesn't
  exist; same on Tiger Lake, fixed on Alder Lake), so the IOMMU's interrupt remapping blocks
  them. The legacy INTx line (what Windows uses) works, but loses roughly one interrupt in
  1000–3000; each loss lets the receive ring fill up and the controller stops silently.
  That was also why putting the keyboard on the screen seemed to kill touch.

**Resolution.** `touch-lkf/setup.sh` installs ithc with `touch-lkf/ithc-lkf.patch` as a DKMS
module (rebuilt on kernel updates). The patch keeps MSI and fixes the requester ID narrowly:
after allocating the interrupt it changes only the THC's own interrupt-remapping entry to accept
`01:05.0`, after checking every field it expects (otherwise it uses INTx). Source-ID checking
stays on for every other device; `touch-lkf/README.md` has the security note. With this no
interrupts are lost. If MSI interrupts still don't arrive, the driver falls back to INTx by
itself, and a watchdog (`ithc.rescue`) drains or restarts a stalled receive ring.
`setup.sh --intx` installs the INTx variant instead (with a re-probe service on dock changes).

**Mapping to the screen.** Hyprland never applies the monitor transform to touch or pen input,
so `fold-dock.lua` sets their transform itself (the digitizer is mounted the other way round
from the panel: input = monitor transform + 180°), following rotation.

**Touch while the keyboard is on the screen.** The firmware keeps reporting fingers on the
visible half (none under the keyboard), but Hyprland can only rotate touch input, not map it to
a sub-area. So the ithc patch rescales the finger reports itself: with
`ithc.lkf_visible_rows=1000` (matching the half-screen mode, #10) it stretches Y by 2048/1000
and turns contacts below that band into lifts. A udev rule (`91-lkf-touch-dock.rules` →
`lkf-touch-dock`) sets it to 1000 or 0 on every dock change and when ithc loads. The rescale
only applies to this Wacom digitizer and its known report layout. The pen needs no rescale:
`fold-dock.lua` cuts its active area to the visible top part. (When testing, use finger and pen
separately: the `wacom` driver ignores touch while the pen is in range, and this pen often
stays "in range".)

**Result.** Finger multitouch at ~100 reports/s, pen at ~160–230 reports/s with pressure, tilt,
eraser and hover, correct in all four orientations, docked and undocked, after suspend and
reboot.

## 15. Slow, laggy desktop after a kernel update

**Symptom.** After the update from kernel 7.2.5 to 7.2.8 (2026-10-18) the desktop was sluggish,
every typed key repeated many times, and the webcam was gone.

**Cause.** The patched graphics driver is rebuilt for each new kernel (see `README.md`), which
takes about 4 minutes. The pacman hook only started that build in the background and returned,
so the update finished at once and Omarchy offered to reboot. Rebooting killed the build, and
the old kernel's modules were already gone, so the machine booted on the basic framebuffer with
software rendering (Hyprland at ~80% CPU, plus the rebuild compiling again at boot). The webcam
relay needs the GPU, so it failed too. It recovered by itself once the boot-time rebuild was done
and the machine rebooted again.

**Resolution.** The graphics, Bluetooth and battery rebuilds now run inside the update itself
(the pacman hooks build in the foreground and show the output), so the update, and Omarchy's
reboot question after it, only finish once the drivers are installed. The graphics and
Bluetooth hooks run before the update builds the boot image, so that image already contains the
new drivers. If a rebuild is interrupted anyway, the boot-time rebuild remains as a fallback.
The setup scripts build in the foreground too (2026-10-19; the i915 one used to queue the build,
and a reboot right after it cut the build off the same way).

## 16. No face unlock (no fingerprint reader either)

**Symptom.** The Fold has no fingerprint reader, and its infrared (Windows Hello) camera did
nothing on Linux: its picture is dark because the IR emitter never switches on.

**Cause.** The IR camera (USB `174f:118e` interface 02, `/dev/video2`, 640x480 greyscale) only
lights its emitter when asked through Microsoft's standard UVC face-authentication control
(extension unit 7, GUID `0f3f95dc-2632-4c4e-92c9-a04782f43bc8`, selector 6, 9 bytes: entry count,
streaming interface 3, mode). Mode `0x01` (the default) = emitter off; `0x02` = "alternate frame
illumination": lit and unlit frames alternate. In that mode the camera runs at 15 fps (30 fps
without it). The setting survives USB autosuspend but resets at boot. No vendor control or
`linux-enable-ir-emitter` scan is needed.

**Resolution** (`face-lkf/setup.sh`; installed 2026-10-25; lock-screen face icon and pkexec face card + unlock, lock-screen face unlock on input and after resume verified by the user):
- `lkf-ir-emitter` (tiny C tool) sets mode `0x02` after checking the device and the control's
  layout; a udev rule runs it when the camera appears, and every face-auth PAM stack runs it
  first (`pam_exec`) in case a resume reset it.
- **howdy-next** (AUR; C++ Howdy: OpenCV YuNet face detection + SFace recognition, ~1–4 s per
  attempt, CPU only while authenticating) does the recognition, as a PAM module. Config:
  `rotate 1` (tries upright and both quarter turns, so the laptop and portrait poses work; upside
  down doesn't), SSH and closed lid skip it.
- PAM: `sudo` (face check runs alongside the password prompt, `workaround=native`), polkit, and
  the lock screen (`omarchy-lock-face`). It is always *sufficient*, never required: the password
  keeps working.
- Lock screen: a small patch (re-applied by a pacman hook like #11's shell fix) makes Omarchy's own
  fingerprint logic run the face check instead, with a face icon in the password field. So the camera
  stops while the lock has the screen off, and errors get Omarchy's backoff and "unavailable" icon. A
  fingerprint is deliberate and a face isn't, so the lock starts paused: only input after the first
  1.5 s (a wake fires by itself as the lock appears) or a resume starts a scan, and locking while
  seated doesn't unlock at once. The screen still blanks 5 s after the last input, even during a scan.
- Polkit dialog (pkexec, GUI prompts): a second patch shows Omarchy's fingerprint card with the face
  icon while howdy scans; it widens to the password field if the face isn't recognised (own pacman hook).
- Omarchy updates can stop these patches fitting (4.5.0 did, 2026-11-05: lock screen back to password
  only, sudo and pkexec unaffected). The hook never fails the update; it sends a desktop notification
  and `setup.sh --check` says MISSING. The patches then need reworking.
- Undo with `setup.sh --remove` (PAM rules come out first) **before** uninstalling howdy-next,
  so no PAM file is left pointing at a missing module.

**Security.** Face unlock is weaker than the password and does no liveness check. Infrared
makes phone and monitor screens useless as fakes (they give off no IR), but a good print of the
face can pass. Tests (2026-10-25): lit-minus-unlit frames don't help against prints; a blink
check caught 8 of 11 blinks at the 7.5 lit fps the camera gives and was dropped for now.

## 17. Hinge angle reads 0 (fold-to-close effect)

**Symptom.** The ISH's hinge sensor (IIO device named `hinge`, channels `hinge`, `screen`,
`keyboard`) always read 0, so nothing could react to how far the Fold is opened.

**Cause.** Direct reads (`in_angl*_raw`) aren't serviced; data only flows through the IIO
buffer. The kernel also describes the buffer layout wrongly: it declares each angle as 16 bits in
a 32-bit slot, but the data arrives packed as consecutive 16-bit values (record: hinge,
screen, keyboard, a counter, padding, 64-bit timestamp; 24 bytes). Decoded that way the angle is
in whole degrees and matches the real opening within about 2° (checked against the gravity
sensor with the base flat). The sensor reports only on movement (1° hysteresis) and accepts
30 Hz instead of its default 10 Hz. An upstream fix to the channel description is a candidate.

**Resolution** (`fold-lkf/autobuild/setup.sh`; installed 2026-10-25, working): a udev rule
(`70-lkf-hinge.rules`) enables the buffer at 30 Hz at boot and gives the logged-in user the
device node (the access tag has to be set on every udev event for the device, not only when it
appears: a later event during boot otherwise left the node root-only after a reboot). A user service, `lkf-fold-anim`, reads it and blurs and darkens the screen as the
Fold closes: fading in from zero at 95° (where it switches on; off again at 97°, with short
hold-offs so a wobble can't flicker it) to full strength at 20° (95% darker, 48 px blur), with
blur and dimming rising together, fastest at the start (quadratic ease-out). The hinge sensor
computes the angle from gravity, so with the crease near vertical (flat on its stand) it reports
noise; the effect ignores it then (checked with the gravity sensor). It works through a
Hyprland screen
shader regenerated for each angle, since Hyprland passes screen shaders no custom values (and
its `time` stays 0 unless damage tracking is switched off for the whole desktop). Shader files are
replaced atomically (Hyprland compiles them synchronously; a half-written file would leave a
frame without the effect), and the angle is rounded to 0.5° so repeated shaders hit Mesa's shader
cache. Updates are
eased at 60 Hz and only sent while the angle changes: about a quarter to half of one core
while folding, nothing at rest. Every shader change makes Hyprland redraw the whole screen
(two full frames), so nothing extra is needed when the effect switches off. While the effect is
on, Hyprland's damage tracking is set to whole-screen redraws: otherwise it refreshes only the
changed areas and the blur, which reads pixels around each point, picks up stale ones there
(flicker around anything that updates). When it switches off, a few extra full redraws make sure
no blurred frame is left in the display's buffer rotation (otherwise other windows briefly showed
blurred while typing), then normal partial redraws return.

---

## 18. High battery drain while suspended

**Symptom.** Suspended (s2idle), the Fold drains about 0.24-0.29 W (roughly 0.5%/h, 11-12% a
day), several times what S0ix should cost.

**Cause.** The processor package reaches PC10 (100% of suspended time, about 20 mW), but the
platform never asserts SLP_S0 (the firmware's LPIT residency counter stays 0). Lakefield's
second SPI controller, LPSS `00:1e.3` (`8086:98ab`, ACPI `\_SB.PCI0.SPI1`, no devices behind
it) has no driver: `intel-lpss-pci` lists Lakefield's `98a8`/`98a9`/`98aa` and Ice Lake's
`34ab`, but not `98ab`. A PCI function without a driver stays in D0 through suspend, and that
blocks S0ix. Forcing only that function into D3hot before a suspend made the SLP_S0 counter run
for the whole suspend (60.2 s of 59.9 s); doing the same to the other driverless functions
(thermal `00:04.0`, shared SRAM `00:14.2`, MEI `00:16.0`) changed nothing. Linux's own S0ix
diagnostics (`intel_pmc_core`) don't support Lakefield, which is why this didn't show up as a
blocker list.

**Status:** cause found 2026-11-01. Fix: `lpss-lkf/autobuild/setup.sh` adds `98ab` to
`intel-lpss-pci` (with `bxt_spi_info`, like `98aa`) and rebuilds it on kernel updates;
installed 2026-11-01. The controller now sleeps with its driver, and a 30-minute suspend spent
practically all of its time in S0ix (processor package about 2 mW). The drain is about
0.30 W over 17.5 hours (about 0.6% of the battery per hour, 15% a day), with the keyboard kept
outside the fold. That is drawn outside the SoC (the NVMe slot stays powered because the firmware
forbids D3 for its root port; panel, memory and power-supply rails). Suspending with the keyboard
folded inside adds about 0.3-0.5 W, even when the keyboard is full or switched off. Folded and
awake it adds about 1.1 W, switched on or off. No Linux control for this has been found: nothing in the
ACPI tables is named for a charger, and sending the firmware's "display off" message while folded and
awake changed nothing (it hasn't been tried before a real suspend). For now, keep the keyboard outside the
fold when storing the Fold for long.
`pm-lkf/suspend-log/setup.sh` installs a logger that records the battery before and after
every suspend; `lkf-suspend-report` shows the real-world drain.

## Where things are

The repository contains only what's needed to install the fixes; each part has a patch and a
`setup.sh` that installs it and keeps it rebuilt after updates.

- `i915-lkf/`: the display/graphics driver patch (`lakefield-9840.patch`), `install.sh` /
  `uninstall.sh`, the Mesa GPU-ID workaround service (#1), and the automatic rebuild.
- `lib/`: the shared build library every automatic rebuild uses and the shared settings helper
  (`/etc/lkf/config`).
- `README.md`: how the fixes stay working across kernel updates (automatic rebuilds, signed
  sources, logs, recovery).
- `bt-lkf/`: the Bluetooth driver patch, its automatic rebuild and the keyboard-naming helper
  (#7).
- `ish-lkf/`: battery support: the sensor-hub udev rule and the EC-Lite driver patch (#8).
- `fold-lkf/`: keyboard-on-screen detection (DKMS driver), the Hyprland half-screen helper (#10),
  automatic rotation (#11) and the fold-to-close effect (#17). The half-screen mode itself is
  part of the i915 patch.
- `cam-lkf/`: the webcam relay (#12).
- `audio-lkf/`: audio setup (#13).
- `touch-lkf/`: touchscreen and pen (#14), with a README and security note.
- `face-lkf/`: face unlock with the IR camera (#16).
- `media-lkf/`: **retired** (#1); its `setup.sh` only removes an old install.
- `CLAUDE.md`: detailed working notes (hardware facts, dead ends, lessons), for people or coding
  agents continuing this work on their own X1 Fold.
- Diagnostic tools, test scripts and logs are local development byproducts, not part of the
  repository.
- If the display ever fails to come up: at the boot menu (Limine) press **E** and add
  `module_blacklist=i915` to get back to the basic (slow) framebuffer.
