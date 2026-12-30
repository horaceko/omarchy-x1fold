# ThinkPad X1 Fold (Gen 1) on Linux — project context

Getting native Linux (Omarchy: Arch + Hyprland) working on the Lenovo ThinkPad X1 Fold
Gen 1 (the 13.3" model, not the 16"). The main obstacle is the Intel **Lakefield** SoC, which
upstream Linux i915 and Mesa never supported. We run a locally patched i915 kernel module.

`ROADBLOCKS.md` in this directory is the human-readable record: every problem hit, its
cause and its current resolution/status. This file holds the details and dead ends behind it.

**How to read this file.** These are the working notes from the author's own X1 Fold, published
as a starting point for others:
- "Installed", "deployed" and "verified" describe the author's machine on that date, not yours. Run
  each component's `setup.sh --check` to see what is installed here.
- Choices credited to the author are their preferences, not your user's consent. Ask your own
  user before anything that touches security (IOMMU, PAM, keys on the ESP), the boot image or the
  kernel.
- Many test and diagnostic tools, logs and source trees named here were local to the author and are
  **not in this repository** (see Layout). Treat those names as a description of what was done.
- Dates run from 2026-09-30 to 2026-11-05; later entries supersede earlier ones.

## Hardware facts
- CPU/GPU: Intel Core i5-L16G7 (Lakefield), GPU PCI ID `8086:9840` (rev 0x03), subsystem `17aa:22c6`.
- PCH (ISA bridge) `8086:9885` (masked type 0x9880). BIOS N2PET63P (1.35; was 1.22 on 2026-09-30).
- Internal panel: **MIPI DSI** (not eDP) on port A, 1536x2048@60, 4 lanes, OLED. VBT says "LAKEFIELD".
- USB-C ports = i915 ports D/E (Type-C).
- Audio: cAVS controller `00:1f.3` `8086:98c8` (class 0x040100) + **Realtek ALC287** HDA codec
  (`10ec:0287`, SSID `17aa:22c6`, addr 0; only pin 0x17 internal speaker; no jack) + 4-mic PDM
  DMIC array on the DSP (NHLT: DMIC 4ch 48k array type 0x0D, SSP0 BT-SCO port). DSDT
  `HDAS.SNDW.SWD0-7` (RT700/701) are unused reference-BIOS nodes; `HDAS.RTKC` is `_STA` 0.
- Wi-Fi: AX200 on PCIe `04:00.0` (iwlwifi, works). **Bluetooth is on a UART, not USB**: ACPI
  `\_SB.PCI0.UA01.BTH0`, `_HID INT33E4` (setup var `SDS9`=2), LPSS UART1 at `00:1e.1`, serdev
  `serial0-0` (so no tty). `_CRS`: UART 115200 8N1 RTS/CTS; kill GPIO `GNUM(GBTK)`=194 =
  pad 183 `ISH_SPI0_CSB0` (global gpio 706, high at boot; `\_SB.BTRK(x)` sets it, nothing in
  firmware calls it); host-wake `GBTI`=0x8020024. Chip = Intel CcP (hw_variant 0x14, the
  AX200/AX201 BT core), sits in bootloader (fw_variant 0x06); firmware `intel/ibt-20-*.sfi`
  installed. xHCI has only 2 USB2 ports (HS01 USB-C, HS02 internal hub 0424:2422 → camera +
  other USB-C), so there is no USB BT path.
- **No real EC. Battery/AC go through the ISH** (`00:12.0`, `8086:98fc`, class 0x0700, not in
  `intel_ish_ipc`'s table): "EC-Lite" `\_SB.ECLT` `_HID INT3538` (`_DEP` on `PCI0.ISHD`)
  provides opregions 0x9E (data, `DAOR` 0x1A8 bytes) / 0x9F (cmd); `\_SB.BAT1` (PNP0C0A, `_DEP`
  ECLT; BAT0 is a fake `_STA`=0 one). ISHTP clients: eclite `6A19CC4B-…`, HID sensor hub
  `33AECD58-…` (4 hubs: accel_3d, gyro_3d, rotation, custom_intel_hinge) + 4 unclaimed.
  Battery: SMP LNV-5B10W13883, 50.02 Wh design.
- Lakefield display is ICL (Gen11) derived, but differs: combo PHYs have no COMP block
  (reads 0xffffffff), PHY TX lane blocks are 5 × 0x200 apart with a different field layout,
  power well 2 enable times out. **Intel's public Lakefield PRMs explain this** (found
  2026-10-04, local copies + pdftotext in `i915-lkf/prm/`, git-ignored; source
  https://www.intel.com/content/www/us/en/docs/graphics-for-linux/developer-reference/1-0/hybrid-processors-lakefield.html;
  Vol 4 config, Vol 12 display, Vol 2c registers). Display = "11.5": power wells **1, 3, 4, 5
  only** (`PWR_WELL_CTL` bits 3:2 Reserved, so there is no PG2); the DSI PHY is a MIPI **DPHY**,
  not a combo PHY (the "PHY TX" captures are its per-lane DBBUDLN_CLK_CTL / SOFT_RST_CTL /
  TX_TIMING_CTL0-2; 0x162030 = CBBS_CLOCK_CTRL_REG); Type-C uses a **DKL** PHY + PG3 (not ICL's
  MG); PSR_IMR is per transcoder (0x60814, i915's `TRANS_PSR_IMR`). GT: 64 EU, 2 VDBox, 36-bit
  GVA. CS timestamp is 19.2 MHz (vulkaninfo timestampPeriod 52.08 ns; the old "reads 0 Hz" note
  was wrong). Check the PRMs before hand-deriving any register behaviour.

## Current state (2026-09-30)
- **Working:** display on i915 incl. boot handover (fastset), DPMS/lock blanking, suspend/resume
  (short + long verified), backlight. **i915 is in the initramfs** (drives the LUKS prompt; before,
  simpledrm flickered in the top ~100 px) and **panel orientation** comes from the kernel option
  `video=DSI-1:1536x1032,panel_orientation=upside_down,rotate=180` (was 1536x2048; the half mode keeps the LUKS prompt above a docked keyboard, see below) (drop-in
  `/etc/limine-entry-tool.d/lkf-panel-orientation.conf`; the VBT claims 0° and there is no DMI
  quirk). Plymouth follows the property (and clears plane rotation itself). `rotate=180` cancels it
  for the kernel console (fbdev client), which otherwise sets the PRIMARY PLANE `rotation`=180
  (value 4 in `modetest -M i915 -p`); aquamarine never sets `rotation` (knows the prop, doesn't
  commit it), so Hyprland inherited a hardware-flipped scanout: desktop upright with transform 0
  but mouse motion inverted (author report 2026-09-30). `rotate=` only applies with a mode given.
  So `~/.config/hypr/monitors.lua` keeps `transform=2`; the text console is upside down.
  Verified after reboot 2026-09-30 (author): no flicker, splash + desktop upright, mouse correct; plane 35 rotation 1. Kernel cmdline lives in the UKI: `sudo /usr/bin/limine-mkinitcpio linux-omarchy`.
- **GPU rendering works (2026-09-30)** since the patch gives 0x9840 a 36-bit PPGTT
  (`lkf_info`): `gpu-probe` clean, `gpu-gl` 5000 frames OK, 0 hangs (with the shim started
  manually). The earlier rcs0 hangs came from Mesa placing batches above the 64G the GPU can
  translate. Single-app test: isolated Chromium (GPU env only for it) ran WebGL2 via ANGLE on
  Iris correctly, 0 hangs; only ~18 fps because Hyprland composites on llvmpipe (~390% CPU).
  VA-API: `iHD_drv_video.so init failed` (intel-media-driver reads the real ID 0x9840 via ioctl,
  the sysfs shim doesn't help) — video decode needs separate work. `gputest/webgl-test.html`
  puts its verdict in the tab title (read via `--remote-debugging-port` /json/list).
- **Desktop runs on GPU rendering (verified 2026-09-30 after reboot):** Hyprland CPU 3% (was
  ~400% on llvmpipe), WebGL page steady 60 fps (vsync; was ~18), 0 GPU hangs. Truly idle
  desktop (`gputest/idle-gpu-sample.sh`, run in background so Claude Code's spinner doesn't
  cause redraws): RC6 99%, 300 MHz (min; max is 500), Hyprland 12 ms GPU in 30 s. Higher
  readings came from post-boot activity / a redrawing terminal, not a leak.
- **Vulkan (ANV) works (2026-09-30):** `vulkaninfo --summary` shows one device, Intel(R) Iris(R)
  Plus Graphics (ICL GT2), Vulkan 1.4.354 (via the 0x8a52 shim); `vkcube --wsi wayland --c 600`
  ran at vsync (~60 fps), exit 0, 0 hangs. `vulkan-tools` was installed for this.
  Setup:
  `lkf-mesa-pciid.service` (bind-mounts 0x8a52 over the GPU's sysfs `device` file so Mesa
  accepts the GPU) is **enabled**; the software-rendering exports in `~/.config/uwsm/env` are
  commented out. Verify with `i915-lkf/gputest/check-desktop-gpu.sh` (Hyprland's
  `drm-engine-render` fdinfo time must grow; baseline on llvmpipe was 0 ms and ~400% CPU).
  **Revert to display-only mode** (i915 scanout + llvmpipe): `cp ~/.config/uwsm/env.bak-display-only
  ~/.config/uwsm/env && sudo systemctl disable lkf-mesa-pciid.service`, then reboot (if the desktop is unusable: boot with `module_blacklist=i915` and run it there).
- **Video decode (VA-API) works in apps (verified 2026-09-30 after reboot):** intel-media-driver 26.2.4 +
  one-line patch registering 0x9840 as `icllpGt2Info` (`media-lkf/lakefield-9840-media.patch`).
  From the build tree: `vainfo` lists ICL's profiles (42 entries); `media-lkf/test/run-decode-test.sh`
  H.264/HEVC/HEVC10/VP9 GPU decode bit-exact vs software, 0 hangs (stock driver: init failed).
  `~/.config/uwsm/env` already has `LIBVA_DRIVERS_PATH=/usr/local/lib/lkf-media/dri:/usr/lib/dri`
  (backup `env.bak-before-vaapi`). `autobuild/setup.sh` run 12:17; service build took 16 min,
  verified + installed 12:34; installed copy passes the decode test; sync is a no-op.
  Apps (1080p30 clips, `media-lkf/test/mpv-play-test.sh`, `chromium-play-test.sh`):
  mpv `--hwdec=vaapi` H.264/HEVC/VP9 hw decode, CPU 8-9% vs 31-41% software; mpv's default is
  hwdec=no, so `~/.config/mpv/mpv.conf` (new, 2026-09-30) sets `hwdec=vaapi` (not auto-safe:
  that probes CUDA first and prints "Cannot load libcuda.so.1"); AV1 falls back to software. Chromium 152 with Omarchy's stock flags already picks
  `VaapiVideoDecoder` (no extra flags needed): H.264/VP9/HEVC 10.5 s in 10 s, 0 dropped, ~21% CPU.
  `chromium-play-test.sh` occasionally reports 0 frames AND 0% CPU (finds no Chromium
  processes) on a run right after another; rerun — a harness flake, playback was fine on rerun.
- **Bluetooth works, operational UART at 3686400 → A2DP headphones work (author, 2026-10-01).**
  Patched `hci_uart.ko` INSTALLED via `bt-lkf/autobuild/setup.sh` (re-run 2026-10-01 22:01 for the
  0xfc10 speed change: setup complete at 3686400). The 115200 history below still applies to the
  bootloader/download part; operational speed: see open item 3 and ROADBLOCKS #7.
  First install
  (2026-09-30; 5/5 reloads up in ~8 s, `bt-lkf/test-logs/reload-20260930-124702.log`). Verified
  after reboot: autoloads (setup complete ~5 s after the driver registers), top-bar widget shows,
  mouse (MX Vertical) paired and connected. Suspend/resume works (2/2 s2idle cycles, back ~8 s
  after wake, mouse reconnects: `bt-lkf/test-logs/suspend-20260930-133622.log`). Earlier manual test
  (`bt-lkf/test-logs/hci-intel-20260930-123011.log`: hci0 powered, scan finds
  devices). Firmware download at 3M with RTS/CTS takes 4.8-6.7 s (82 s at 115200; 6M: ~3.5 s). The CcP operational
  firmware always boots at 115200 and answers 0xfc06 with Command Disallowed (-EBUSY); it takes
  0xfc10 instead (what Windows sends), now done right after boot. The kill GPIO doesn't reliably reset the
  firmware (once it survived rmmod/insmod); setup then just accepts the running firmware
  (fw_variant 0x23 path; 0xfc10 is sent there too). Upstream series for the same machine:
  bluez/bluetooth-next PR #821 (Cai Yu, 2026-09-26): 921600 download without flow control,
  115200 operational. See ROADBLOCKS #7.
- **Battery works (2026-09-30), INSTALLED via `ish-lkf/autobuild/setup.sh` 13:59** (loaded module = updates/ copy, 0 ACPI errors; first tested by hand:
  `new_id` bind + `insmod` of the patched module, `ish-lkf/test-eclite.sh`): BAT1 with no ACPI
  errors, UPower shows %, rate, time left; AC online is now real (was a stale 1). Two driver
  problems: eclite only matched `INTC1035` (EHL), and `ECL_DATA_OPR_BUFLEN` 384 < 0x1A8 (BAT1
  `_BIF`/`_BIX` read 0x186+0x10 → cmd handler -EINVAL = "ACPI Error: Unknown exception code
  0xFFFFFFEA"). If BAT1 probed against a broken module first, rebind:
  `echo PNP0C0A:01 > /sys/bus/platform/drivers/acpi-battery/bind`. Firmware never does
  `Notify(\_SB.AC)` (`AC._PSR` = hard 1 until `ECLT.ECLA`; `_DSM` events 1/2 = AC in/out only
  set PWRS), so UPower kept "online: yes" → bar showed "charging" at the discharge rate and the
  low-battery warning was off; the patch now `power_supply_changed()`s AC + BAT1 after init
  and after `_DSM` events 1-3 (fixed OnBattery live 13:54). Plug/unplug verified 13:55 (`ish-lkf/test-logs/plug-20260930-135506.log`: AC uevent ≤1 s, BAT1 Charging after a few s with a brief firmware "Not charging", UPower OnBattery follows in 2-6 s). **Verified after reboot** (14:02: udev rule binds the ISH,
  BAT1 up 15 s after boot) **and s2idle** (14:03, indicator fine after resume; author report).
  Known noise per s2idle cycle: LPS0 `\_SB.PEPD._DSM` fn 3/4 (display off/on) write
  `ECLT.PLON`/`HLCL` and call `\_GPE.SDOS` (reads `KBDT` → `\_SB.DEVD.DOST`, keyboard-attached
  flag) while the ISH is in D0i3 → "ishtp-eclite … [ish_rd] No response from firmware" + ACPI
  Error 0xFFFFFFFB (-EIO; the driver returns raw errnos as acpi_status) aborting SDOS. Writes
  are fire-and-forget, probably lost too. Low impact; not fixed. Other boot ACPI errors
  (`HDAS.SNDW.SWDx.EPNx` wrong return type, 16) are audio/SoundWire and predate this.
  **Lost ISH events (2026-09-30 evening):** upstream eclite keeps ONE `dsm_event_id` + one work
  item, so of a burst only the last `_DSM` ran. Plug/unplug bursts (dyndbg `module
  intel_ishtp_eclite +p`): 0x11 ×~6 (power source: `ECLC` PSRC → PWRS, `PWSC` = Sleep 500 ms +
  `Notify(AC)`; this, not 1/2, is the real AC event here), 0x03 (`Notify(BAT1)`), 0x12, and
  0x0C = UCSI (`\_SB.UBTC.UCEV`, SSDT10: MGI/CCI read via ECLT → `Notify(UBTC, 0x80)`;
  UCSI (`USBC000:00`, `ucsi-source-psy-USBC000:00{1,2}`) rides on the ISH too), plus ~20 more
  0x0C after a PD plug-in. A lost 0x0C left `ucsi-source-psy-USBC000:002` online (20 V PD), so
  UPower `OnBattery`=false (it counts any online line power) → the bar said charging. Firmware
  showed conn 2 disconnected with connect-change bit 14 un-acked (debugfs
  `usb/ucsi/USBC000:00/command` 0x20012 = GET_CONNECTOR_STATUS conn 2; that query itself made
  the PPM re-notify and unstuck it; s2idle also does, `ucsi_resume` re-checks every connector).
  Patch: kfifo + pending bitmap (coalesce an id already waiting; clear before its `_DSM`),
  AC/BAT1 uevent right after each 1-3 event. Tested loaded-by-hand (repeated plug/unplug,
  quick in-and-out: always correct, sysfs ≤2 s). Left: bar shows the plain icon ~10 s after
  plug-in: UPower reports `energy-rate` 0 until its next refresh ~10 s after a state change,
  and Omarchy's `chargeThresholdActive()` (panels/power/Model.js) treats charging with rate
  ≤ 0.2 W (or PendingCharge = sysfs "Not charging") as a charge limit. Not a driver problem.
- **Keyboard on the screen → top-half desktop (2026-09-30, verified by the author after reboot;
  1000 rows verified by the author 2026-09-30; 1032 since 2026-10-26, see below).** `\_SB.DEVD` (`LEN009E`, SSDT3): the ISH sends EC-Lite
  event 0x2B → `_DSM` runs `SDOS` + `Notify(DEVD, 1)` (a *system* notify <0x80: needs
  `ACPI_SYSTEM_NOTIFY`, a DEVICE handler never fires). `GDST` returns DOST: **1 = keyboard on
  the screen** (KBDT 0); `GDSZ` = {0, 1006, 1536, 1042} (visible area, panel coords; panel
  upside down → physical top). `fold-lkf/lkf_fold_dock.c` exposes sysfs
  `LEN009E:00/docked` (pollable + change uevent; waits for `\_SB.ECLT.ECLA`, re-reads 2 s after
  resume) and `half_area`. The i915 patch adds a 1536x1032 mode on DSI (`LKF_HALF_VDISPLAY`;
  `gen11_dsi_get_modes`/`mode_valid` let it through, since 7.2's `intel_panel_mode_valid` only
  takes the fixed size) and `lkf_place_half_mode()` moves the pfit window to the last 1032 panel
  rows; the rest is pipe background (black); switching is a fastset. Height must be a multiple
  of 8 for Hyprland scale 1.6 (1042 allowed only 1/2); 1040 reached past the crease (row 1024,
  distorted), 1024 looked too tall (author, by eye); author chose 1000; 2026-10-19 the author raised it to 1040 (650 logical rows) to reach slightly into the fold; 2026-10-26 lowered to 1032 (645 logical rows): at 1040 the bottom was slightly cut off (deployed; verified on screen by the user 2026-10-26). `/usr/local/share/lkf-fold/fold-dock.lua` (from `~/.config/hypr/monitors.lua`,
  pcall/dofile with plain `hl.monitor` fallback) reacts to the dock module's input switch "Lenovo X1 Fold keyboard dock" (`SW_TABLET_MODE`, `switch:on/off` binds, near-instant since 2026-10-05; fallback `hl.timer` poll of sysfs every 5 s, 1 s if the bind fails) and
  switches `DSI-1` to the half mode (found as "width 1536, height < 2048"). The timer compares the wanted mode with the applied one, not the dock state: at the first config load the panel isn't registered yet (no modes), so a docked boot first got full screen and never retried (fixed; docked boot verified by the author 2026-09-30). A Hyprland reserved
  area was tried first: only moves windows. Fullscreen video while docked (tested 2026-09-30, mpv --fs + Chromium --start-fullscreen, 1080p H.264): the window is 960x625 = the whole half output (645 rows since the 1032 mode), 16:9 letterboxed, bar hidden, 30 fps, mpv ~11% CPU with VA-API. Dock/undock *while* fullscreen (simulated by forcing the mode): the window follows (960x1280 / 960x625, stays fullscreen), but Hyprland then drew the `top` layer (omarchy-bar) over it until fullscreen was re-entered; setting the same fullscreen_state is a no-op. The helper used to reset Hyprland's internal fullscreen 1 s after each mode change; REMOVED 2026-10-16: the cause was Omarchy's ScreenMoveRemap re-mapping the bar (see the flash entry), and with that patched a red fullscreen mpv stayed clean after a quarter turn and a 1536x1000 switch (grim, 2.5 s after each).
  **Boot splash always half (verified by the author 2026-09-30):** the kernel option now names 1536x1032;
  drm_probe_helper marks the matching probed mode `USERDEF` and Plymouth's DRM renderer
  (`get_preferred_mode()`) takes a USERDEF mode before PREFERRED, so the LUKS prompt sits in
  the top half even with the keyboard on the screen. Hyprland's
  "preferred" is still 1536x2048 (checked: the fixed mode keeps `PREFERRED`; the half mode has it
  cleared and gains `USERDEF`).
- **Automatic rotation (2026-09-30, verified by the author: all 4 orientations upright).** ISH
  sensors appear as IIO (accel_3d, gravity, 2× gyro_3d, relative_orientation, hinge; hinge
  raw reads are 0, the buffer works: see the fold-to-close entry). `iio-sensor-proxy` 3.9 (extra) needs no hwdb mount matrix (none exists for
  this DMI): laptop pose = `normal`. `fold-lkf/lkf-rotate` (Python/GDBus user service
  `/etc/systemd/user/lkf-rotate.service`, global-enabled) claims the accelerometer, writes the
  orientation to `$XDG_RUNTIME_DIR/lkf-orientation` and runs `hyprctl eval "lkf_fold.poll()"`
  (Hyprland 0.56 `hyprctl eval` runs Lua in the config state; globals persist). `fold-dock.lua`
  reads the file on its 1 s poll too (survives `hyprctl reload`): transform = (spec 2 +
  quarters) % 4 with normal 0, left-up 1, bottom-up 2, right-up 3; while docked forced to the
  spec's 2. Don't read `in_accel_*_raw` from Lua: each read is a synchronous ISH HID request.
  `lkf-rotate lock|unlock|toggle|status` (lock file `~/.local/state/lkf-rotate/locked`; no key
  bound yet). Touch/pen input follows the rotation (see the touch entry). Logs:
  `journalctl --user -u lkf-rotate`.
  **Slow rotation after a reboot (2026-10-16, INSTALLED, verified by the author):** the
  picture turned only on fold-dock.lua's 5 s fallback poll (recorded: Hyprland transform changes
  exactly on a 5 s beat, lkf-rotate's log seconds earlier). The service had no
  `HYPRLAND_INSTANCE_SIGNATURE` (unit lacked `After=graphical-session.target`, so it can start
  before uwsm imports the env); every `hyprctl eval` nudge failed silently. Fast on 10-14 only
  because setup.sh restarted it inside the session. Fix: unit ordering + lkf-rotate falls back to
  the newest `$XDG_RUNTIME_DIR/hypr/*/.socket.sock` and logs a failing nudge once.
  **Bar/wallpaper flash ~250 ms after each turn/dock change (2026-10-14, INSTALLED, verified by the author: flash gone):**
  Omarchy shell `Ui/ScreenMoveRemap.qml` pulses unmap/remap of omarchy-bar + omarchy-background
  on screen `xChanged`/`yChanged`, and Quickshell emits those on any geometry change (measured:
  x,y stay 0,0 on a 90° turn). `fold-lkf/omarchy-shell-remap.patch` compares with the last origin;
  side-by-side test shell: turn 0 remaps (orig 2), real move to 200x100 remaps (both). Deployed
  by fold setup.sh (`/usr/local/lib/lkf-fold/lkf-omarchy-shell-patch [--status|--revert]`, hook
  `92-lkf-omarchy-shell.hook`; omarchy-update restarts the shell after pacman). Measure: socket2
  `closelayer>>omarchy-bar` per change. It was also the bar-over-fullscreen bug: `refresh_fullscreen`
  removed from fold-dock.lua 2026-10-16 (if Omarchy rewrites the file and the hook can't patch it, both come back).
- **Webcam turns with the device (2026-10-01, ROADBLOCKS #12; installed via `cam-lkf/setup.sh`).**
  SunplusIT "Integrated RGB Camera" `174f:118e`, UVC, `usb-0000:00:14.0-2.1` (internal hub):
  /dev/video0 (+ metadata video1) = RGB, USB interface 00; /dev/video2/3 = IR camera (GREY
  640x480, interface 02, left alone). MJPEG up to 2592x1944 @30, YUYV only ≤640x480 (USB 2.0);
  JPEGs: baseline, 4:2:2 (Y h2v1), full range, DHT included, DRI 80, an APP1. The 1280x720
  mode = centre crop of 1280x960 (same field of view), so the relay always captures 1280x960.
  Sensor upright for **right-up**; quarter turns CCW per orientation: normal 1, left-up 2,
  bottom-up 3, right-up 0 (verified in all four poses, twice).
  **Relay = Rust `cam-lkf/relay/`** (system service `lkf-camera-relay@<user>.service`, `User=%i`,
  groups video+render, `LIBVA_DRIVERS_PATH` = media-lkf's driver): V4L2 mmap capture (camera
  opened only while an app streams) → own JPEG header parser (`jpeg.rs`, fills VA JPEG
  picture/IQ (zig-zag order)/Huffman/slice buffers) → VA-API decode into 2 surfaces created
  with pixel-format attrib **422H** (without it iHD picks packed YUY2), each exported once
  (`vaExportSurfaceHandle` DRM_PRIME_2, separate layers: 1 object, 3 layers, modifier
  0x100000000000002 = I915 Y-tiled) → Vulkan (ash; ANV via the 0x8a52 shim) imports each plane as
  an R8 image (`VK_EXT_image_drm_format_modifier` explicit layout + dma_buf import, dedicated
  alloc, `QUEUE_FAMILY_FOREIGN_EXT` acquire/release per frame) → compute shader
  (`shaders/turn.comp`, glslc at build): turn, landscape crop (0,120,1280,720) / portrait fit
  540x720 at x=370 (`LKF_CAMERA_PORTRAIT=fill`: middle 16:9 band), 4:2:2→4:2:0, full→limited,
  black bars, bilinear via texelFetch → host-cached buffer → one `write()` to v4l2loopback
  `/dev/video10` "Integrated Camera" (1280x720 I420 30 fps; modprobe `exclusive_caps=1
  max_buffers=8 video_nr=10`, default 2 buffers gave readers 15 of 30 fps). Orientation re-read
  every 250 ms; a change only changes push constants (no gap: 150 frames/5 s straight through).
  Reader events: v4l2loopback `V4L2_EVENT_PRI_CLIENT_USAGE` on the O_NONBLOCK writer fd, 2 s stop
  grace, re-subscribe every 5 s, black filler frames until the first camera frame, camera
  reopened after 1 s on errors. Cost: **~4% of one core** while streaming (3.6-3.9% in all
  poses), ~4.2 ms wall per frame, 0 dropped; Chromium (isolated profile, `track.stats`): only
  "Integrated Camera", 29.9 fps delivered, 0 discarded. `lkf-camera-relay --test in.jpg out.yuv
  <turns> [fill]` runs the GPU path on a file (no camera, no root): 3.5-3.9 ms/frame; output vs
  an ffmpeg reference 50-67 dB PSNR in all variants.
  Measured on the way (root, 8 s runs, % of one core): ffmpeg capture only 6% (lean v4l2-ctl
  reader 0.5%); + VA-API decode 9%; + VA-API hwdownload 22% (reading tiled GPU memory);
  ffmpeg+Python first version 187%+40% all-CPU, 40-50% with VA-API decode; Vulkan
  `transpose_vulkan` + download 15%; raw YUYV 640x480 one-pass C turn 1.3-4.3%. ffmpeg's
  `libplacebo` refused ffmpeg's own Vulkan device (silent init error). Udev `72-lkf-camera.rules`
  drops `uaccess` from interface 00 so apps only see the loopback (setup.sh also `setfacl -b`s
  the live nodes). ffmpeg `-t N` readers stop early on the loopback (first buffer is a stale
  frame with an old timestamp; test artefact). **Verified by the author after reboot and s2idle**
  (2026-10-01; journal: autostart at boot, sessions before/after resume, 0 errors/drops/hangs).
  Logs: `journalctl -u lkf-camera-relay@$USER`; `LKF_CAMERA_DEBUG=1`: reader events, frames/5 s.
- **Audio works: speakers + internal mics (2026-10-01), DSP mode INSTALLED via
  `audio-lkf/autobuild/setup.sh`, verified after reboot** (ROADBLOCKS #13). avs DSP driver
  (`/etc/modprobe.d/lkf-audio.conf`: `snd_intel_dspcfg dsp_driver=4`; intel-dsp-config has no LKF
  entry → would say legacy; snd_hda_intel then declines 98c8 by itself). Stock avs module.
  **Firmware = Lenovo's** `dsp_fw_release.bin` 10.28.0.5995 (n2pa115w.exe, sha256 d266d6c7…,
  `IntelHDASST/Fw/`, extracted with innoextract; fw sha256 1d81fd4e…) at
  `/usr/lib/firmware/updates/intel/avs/lkf/dsp_basefw.bin`. Intel's linux-firmware LKF image
  (10.28.00.12823) is rejected by the CSE on a cold boot (ROM `0x80000012`, lec 44
  CSE_VALIDATION_FAILED; same key, `$MN2` flags 0 vs Lenovo 1). Runtime load after snd_hda_intel
  had the device stalls at ROM status 3 / DMA 32 KiB (misleading; cold boot is the real test).
  Cards: `AVS HD-Audio` (ALC287, fallback `hda-generic-tplg.bin`), `AVS DMIC`, `AVS PROBE`.
  `DMIC Volume` starts at 0 → `/etc/udev/rules.d/91-lkf-audio-dmic.rules` sets 2147483647 (unity).
  **32-bit DMIC capture freezes when any playback pipeline (host side) goes RUNNING** (FW also
  reports a DMIC gateway overrun every 8 ms); **16-bit works alongside playback** →
  `/etc/wireplumber/wireplumber.conf.d/51-lkf-dmic.conf`: S16LE, node renamed `lkf_dmic_raw`,
  codec analog input hidden. `/etc/pipewire/pipewire.conf.d/51-lkf-mic.conf`: filter-chain
  "Built-in Microphone" (`lkf_builtin_mic`, default source) = 4-mic average, +30 dB (raw speech
  ~-60 dBFS RMS; author picked +30 by ear), then LADSPA `/usr/local/lib/lkf-audio/lkf-mic-fadein.so`
  (`autobuild/lkf-mic-fadein.c`: mutes 150 ms + 50 ms fade-in per stream start; every capture
  starts with a ~-18 dBFS DC offset decaying over ~150 ms = audible pop at +30 dB). Capture side
  passive (DSP idle when nothing records). Verified by ear (clear, no pop) + loopback tests
  (speaker tone on the mics, both start orders). `setup.sh --check | --legacy | --remove`;
  `--legacy` = old speakers-only snd_hda_intel `new_id` bind (`90-lkf-audio.rules`). HDMI/DP audio
  not possible (GPU 0x9840 on `sound/hda/core/i915.c` denylist). Audio survives s2idle.
  Local tools (`audio-lkf/`, git-ignored): `test-avs*.sh`, `test-avs-split.sh` (debug-avs
  switches), `test-pw-loopback.sh`, `test-mic-onset.sh`, `test-suspend.sh`,
  `test-suspend-net.sh`; `intel/avs/` = debug avs (7.2.5 + 7.3 component-API commits
  6105b0c10c57/825521664559, which Omarchy's kernel has; module params lkf_*), build `make -C
  /lib/modules/$(uname -r)/build M=$PWD/audio-lkf/intel/avs modules`; `fw/` both images.
- **Touch/pen works (ROADBLOCKS #14, INSTALLED via `touch-lkf/setup.sh` + fold-lkf setup, verified by the author 2026-10-04: 4 poses, docked pen area, undock, s2idle, reboot):** THC `00:11.0`
  `8086:98d0` (IPTS mode, Wacom `WCOM5102`; no HID-over-SPI ACPI data, so in-tree quickspi
  doesn't apply) → out-of-tree `ithc` (quo/ithc-linux `6d53c9c`) + `touch-lkf/ithc-lkf.patch`;
  in-tree `wacom` binds (`0001:056A:5102`, Pen + Finger nodes): finger multitouch ~100 Hz, pen
  ~160-230 Hz (pressure 0..2157, tilt, eraser). **Interrupts:** the LKF THC signs MSIs as
  01:05.0 (nonexistent; not in DMAR; TGL same, ADL fixed) → IOMMU blocks them. INTx (what
  Windows' IntelTHCBase.inf uses: no MSISupported) loses ~0.3-0.9/1000 interrupts → RX ring
  (16 bufs) fills, DMA stalls silently (also the "keyboard on screen kills touch" symptom).
  **Default now: MSI + requester-ID fix** (`ithc.msisid`, auto 0x0128 for 98d0): after
  `pci_alloc_irq_vectors` the module patches the high word of the IR domain's cached IRTE
  copy (`struct intel_ir_data`, private to drivers/iommu/intel/irq_remapping.c; copied
  layout + static_assert, sanity checks: chip "INTEL-IR", DOMAIN_BUS_DMAR, present, sid
  00:11.0, SVT 1, SQ 0, vector; else INTx fallback) to verify 01:05.0; `request_irq` + one
  `irq_set_affinity` (same mask) write it with IEC flush. Verified: 25742 IRQs, 0 lost, 0
  faults. This edits an IOMMU entry: explain it and get your user's explicit OK first
  (`touch-lkf/README.md`). `ithc.rescue` (100 ms after the last IRQ: drain ring / toggle RX
  enable / reset) kept as backstop. `setup.sh --intx` = INTx; `intremap=nosid` documented only.
  Dropped: ack-all (broke pen input), recheck/gate/GBL variants (no effect). Keyboard dock:
  `90-lkf-touch.rules` → `lkf-touch-reprobe.service` (2 s, unbind+bind) is installed only with `--intx` since 2026-10-05 (MSI: 10/10 undocks fine with it disabled; a default setup.sh run removes it).
  Hyprland never applies the monitor transform to input: `fold-dock.lua` sets
  `input.touchdevice/tablet.transform` = (monitor transform + 2) % 4 (digitizer upright in
  the laptop pose), output DSI-1; docked: pen `active_area` = visible top part; touch stays on: ithc rescales finger Y
  (`ithc.lkf_visible_rows`=1032, set by udev `91-lkf-touch-dock.rules` → `lkf-touch-dock` from
  the dock state; report 12 Y × 2048/1000, contacts below the band become lifts). Verified 2026-10-06.
  `touch-lkf/hypr-lua.py '<lua>'` = `hyprctl eval` via the socket. `touch-lkf/rdesc.py <report_descriptor>` decodes the descriptor (pen = report 20).
- **Face unlock (IR camera + howdy-next), INSTALLED
  2026-10-25 (`--check` all ok, emitter on)** (ROADBLOCKS #16). **Rebuilt on the fingerprint path 2026-11-05 (Omarchy 4.5.0; DEPLOYED, all 7 tests verified by the author + journal):**
  4.0.6 → 4.5.0 rewrote the lock plugin (Service.qml 381 changed lines); the old ~150-line separate
  face context stopped fitting, the hooks refused at 10:43:45 (only pacman output + journal), so the
  lock lost face while howdy itself kept working. `omarchy-lock-face.patch` (LockView + Service) now only:
  `faceMode` (FileView on `/etc/pam.d/omarchy-lock-face`, async, so `onFaceModeChanged` also pauses a
  lock already taken); probe prints `- #0: lkf-face` (no fprintd needed); `fingerprintPam.config` switches
  to `omarchy-lock-face`; face glyph U+F0C7B in the fingerprint icon, no pulse (IR + LED show the scan,
  author choice). Inherited: pause while blank, resume handling, backoff, "unavailable" icon, reach
  timeout, cleanup. Omarchy blanks 5 s after the last input whatever a scan is doing, so a failed scan
  ends about as the screen goes dark; re-arming the timer on failure was offered and declined.
  **No scan at lock:** `beginLock` starts face paused + `noteSleepRequested()`. A wake arrives 1-3 ms after
  `secure=true` with no kernel input event at all (`face-lkf/test-stray-wake.py`, local: 6/6 locks, none within 600 ms before; lead,
  unproven: surface mapped under the pointer → `MouseArea` position change), and that first build unlocked 3 s after locking. No other stray wakes in
  that run: every later wake followed a key press by 369-374 ms (cause of the lag unknown; all on a blanked lock), 3 full 15 s holds silent. The one
  unexplained sample (1150 ms, during typing test 4) didn't recur, so probably a key press. No pointer moved during the run. So `resumeFingerprint` ignores
  wakes until 1.5 s after secure (a seen sleep is exempt); journal `face-wake-ignored`/`face-wake`/`face-start`/
  `face-unlock`/`face-fail`. **`pam_echo` line in the PAM file:** Omarchy counts an attempt as reaching the
  device only on a non-error PAM message; howdy sends none before a timeout, which would mean backoff + red icon
  (3 timed-out scans: no `fingerprint-unreached`). Failed scan = `onCompleted`, about 5 s. While the lock is
  awake a failed scan retries at once (18:58:54 during typing). A suspend under ~3 s isn't seen as a sleep
  (`spannedSleep`: 2 s suspend → no scan until input; 12 s → scanned by itself).
  Polkit: `omarchy-polkit-face.patch`: pam_howdy.so also sets `fingerprintConfigured`, so the stock
  square card shows, with the face glyph. `blockLoading` only blocks once `text()` is read (see I18n.qml).
  Patch tool: non-fitting patch now also sends a desktop notification (root, `LKF_USER`; deployed to
  `lkf-face/` by setup.sh and to `lkf-fold/` by fold setup.sh).
  Known noise, left in by the author's choice: first sudo of a session prints two OpenCV
  `setPreferableTarget ... new graph engine` WARN lines (YuNet + SFace load; OpenCV 5.0's
  FaceDetectorYN/FaceRecognizerSF set a target). Can't be silenced locally: howdy-next execs its
  compare process with an empty env (no `OPENCV_LOG_LEVEL`), no config key. Fix = upstream. IR camera = `/dev/video2`, `/dev/v4l/by-path/pci-0000:00:14.0-usb-0:2.1:1.2-video-index0`,
  GREY 640x480 15/30 fps. **Emitter: MS UVC XU unit 7 selector 6** (len 9, cur `01 03 01 00…`,
  max `01 03 03`): byte 2 = 0x01 normal/emitter off (default), 0x02 alternate-frame illumination
  (lit/unlit alternate, measured face ~150 vs 1–3 counts under LED room light). AFI caps the
  stream at **15 fps** (`--set-parm=30` ignored; normal mode does 29.9). No IR torch control
  (selector 10 absent). Unit 5 (GUID `52182091-…`) sel 2 = 0..100 cur 25: unknown, untouched.
  Survives USB autosuspend, resets at boot. howdy-next 3.4.2 (AUR, codeberg nathawat; PKGBUILD
  reviewed; system opencv 5.0.0; YuNet 2026may + SFace int8 ONNX; setuid `howdy-auth-helper`
  for user-run PAM like the lock screen; `howdy set <key> <value>`; defaults timeout 4,
  dark_threshold 75; `rotate=1` cycles 0°/90°CCW/90°CW per frame). Omarchy's fingerprint PamContext is gated on `fprintd-list`, retried every 250 ms while the lock is awake. `omarchy plugin clone` could
  replace the lock plugin (clones inherit the `authentication` capability via `clonedFrom`) but
  would freeze it; we patch in place like fold's remap fix. Lid state: `/proc/acpi/button/lid/LID0`.
  Liveness tests (2026-10-25): lit−unlit doesn't reject prints; ratio map
  needs ambient IR (none under LEDs); blink via eye dark-pixel share 8/11 at 7.5 lit fps, dropped.
  Not yet checked explicitly: recognition in the other poses (rotate=1 covers normal/right-up/
  bottom-up, not left-up) and per-attempt timing in `journalctl -t pam_howdy`.
- **Fold-to-close effect (ROADBLOCKS #17; INSTALLED 2026-10-25 via fold setup.sh, final look and feel verified by the author (no flicker, smooth in and out);
  s2idle verified 2026-10-25 23:15: lid close with the effect on, suspend held 47 s (wake = ISH
  IRQ 26 at lid open), effect off on resume (first sample reads 180), folds after resume fine
  (3/3); still to check: reboot = no dim at login).** Hinge = IIO `name` `hinge` (device number changes between boots: find by name).
  `in_angl*_raw` always 0; buffer works: enable `scan_elements/in_angl{0,1,2}_en` +
  `in_timestamp_en`, `buffer/length` 64, `buffer/enable` 1 (root). Kernel says `le:s16/32>>0` but
  records are packed s16: hinge @0, screen @2, keyboard @4 (both 1-2° above hinge), counter @6,
  s64 timestamp @16, 24 bytes. Whole degrees; samples only on movement (hysteresis 1°);
  `in_angl_sampling_frequency` 10 → 30 accepted (reads 30.3). Matches the gravity-derived opening
  (90 + atan2(gz, gy), base flat) within ~2° when still; the gravity sensor lags 0.3-0.5 s while
  moving (useless for live calibration). Hyprland screen shaders: no custom uniforms; `time`
  stays 0 unless `debug:damage_tracking` is off (and using it pops a sticky error bar that only
  `hyprctl reload` clears); shaders run in panel coords (full mode crease y=0.5, half mode
  y=0.0154, y up); `grim` captures include the shader; set via Lua `hl.config({ decoration = {
  screen_shader = path } })` (alternate two paths), remove with `''` then
  (a shader change forces 2 full frames via PropRefresher; Hyprland compiles the file synchronously
  next frame: replace it atomically; the extra force_renderer_reload was dropped). Flicker fixes
  2026-10-25: atomic files, angle quantised to 0.5° (Mesa cache hits), on 105 / off 110, hold-offs
  0.5 s after off and 0.3 s after on, on/off + slow-IPC (>50 ms) logged to the journal. Remaining
  flicker = blur reading stale pixels: Hyprland renders only damaged rects into a recycled work
  buffer and the screen shader runs only there (OpenGL.cpp end(): damage = finalDamage), so taps
  outside the rect read old frames; fix: `debug:damage_tracking` 1 (monitor) while the effect is
  on, saved value restored on off/exit (verified 2 → 1 → 2). That left blurred frames in the
  output buffer rotation (2 forced full frames < swapchain length): other windows flashed blurred
  when typing after the effect ended. Fix: on removal toggle a pass-through shader / none 3× (each
  change = 2 full frames), then restore damage tracking. (force_renderer_reload = re-apply monitor
  rules, reallocates buffers: heavier.) Verified by the author: flashes gone. Entry felt like a step
  (engage at 105 skips the 110-105 part of a curve steepest at its start): entry glide
  (SMOOTH_IN_S) 0.15 s until caught up, dim curve now ease-out 1-(1-x)^2 (gentler start). Still
  abrupt (author): the fade now starts from ZERO at the switch-on angle (start - ENGAGE_BELOW 2
  = 108); `--start` (110) is only the switch-off point. Strength 108→105: dim 0→10.5%, blur 0.7→4.7 px.
  Options trimmed (author): only `--start`, `--full-at` (55, dim + blur), `--dim`, `--blur`,
  `--simulate`, `--shots`; the rest are module constants (ENGAGE_BELOW, SMOOTH_S, SMOOTH_IN_S,
  QUANT, HOLD_*, FLUSH_*); warp modes deleted (in git history before 2026-10-25 trim).
  Update cost: eval 0.3-2 ms; Hyprland ~22% of a core at 30-60 Hz updates, ~52% during a
  continuous 60 Hz sweep; zero at rest. Install: udev `70-lkf-hinge.rules` (buffer at boot, 30 Hz,
  `uaccess`; must sort before 71-seat; the TAG must apply on EVERY event, not only add: after a
  reboot the node stayed 0600 because a later boot event left CURRENT_TAGS empty and logind only
  grants ACLs at login to devices whose current tags include uaccess; fixed 2026-10-25, setup.sh
  now also triggers a change event, --check reports readability) + user service `lkf-fold-anim` (flushes stale queued
  samples at start). Settled look (author): blur + dim only; defaults since 2026-10-26 `--start 95`
  (off 95 / on 93), then `--start 107` (on 105), `--start 102` (on 100), now `--start 97` (off 97 / on and fade zero at 95, author 2026-10-26), `--full-at 30` → 20 (author 2026-10-26)
  (were 110/108 and 55); since 2026-10-26 one
  shared curve (author: simplicity; key rule = start from exactly 0 at switch-on): strength =
  quadratic EASE-OUT 1-(1-u)^2, u = fraction from switch-on to --full-at (tried 2026-10-26: smoothstep
  4% at 85°, then linear 13%: both too subtle at the start, author);
  dim = 0.95·s, blur = 48 px·s (85°: 24%,
  70°: 60%, 62°: 74%, 45°: 94%). Before: dim ease-out 1-(1-u)^2, blur a separate S-ramp + 15%
  linear (blur ~89% at 68° vs dim 64%). 32 per-pixel-rotated taps. Tried and dropped: page tilt and perspective
  "hold at 90°" (crops/magnifies). Hinge folding is one-way (no tent pose).
  **False triggers on the stand (2026-10-28):** flat + propped landscape puts the hinge axis
  vertical (gravity x = 9.46 of 9.80 m/s²; gravity sensor x runs along the hinge, ~0 in laptop
  pose) and the ISH hinge angle (computed from gravity) turns to noise: jumps 180 → 24-40 →
  180, several per hour. Fix: ignore the hinge while |gx| ≥ VERTICAL_GX 8.5 (axis within ~30° of
  vertical): checked before switching on (x only, ~10 ms; a 3-axis read is ~30 ms, up to 240),
  re-checked every 0.5 s by a thread while on (no reads at rest); fails open. Closing like a book
  (crease vertical) therefore never triggers the effect.
- **Untested:** USB-C external displays. Per the PRMs expect failure, not just "no output":
  i915's ICL Type-C path programs MG PHY registers, but LKF has a DKL PHY and pipe B/C sit in
  PG3/PG4; needs the power-well fix (open item 2) and DKL paths ported first. Run
  `i915-lkf/debug-logging.sh` before any plug test.
- Kernel: `linux-omarchy 7.2.15-1` (upstream 7.2.15; since 2026-11-05, was 7.2.8-9). Omarchy 4.5.0-2. Mesa 26.2.2.

## Layout
Git tracks only what a fresh clone needs to install (turn-key goal): patches, `install.sh`/
`uninstall.sh`, `lkf-mesa-pciid.service`, each `autobuild/`, docs. Per-directory **allow-list**
`.gitignore`s (`/*` + `!` entries) keep everything else local: upstream trees, builds, and all
test/diagnostic tools, scripts and logs (dsi/, gputest/, media-lkf/test/, bt-lkf/probe/,
test-logs/ …) are not published. New installable files need a `!` entry.
- `i915-lkf/lakefield-9840.patch` — THE patch (a/ b/ paths, apply with `patch -p1` inside
  `drivers/gpu/drm/i915`). All hacks are gated on PCI device 0x9840 and marked "local hack".
- `i915-lkf/linux-7.2.5/` — patched working tree (build here); `i915-lkf/i915.orig/` — pristine
  7.2.5 i915 for regenerating the patch:
  `cd /tmp && ln -s …/i915.orig a && ln -s …/linux-7.2.5/drivers/gpu/drm/i915 b && diff -ruN -x '*.o' -x '*.ko' -x '*.mod*' -x '.*' -x modules.order -x Module.symvers a/ b/`
- Manual build: `make -C /lib/modules/$(uname -r)/build M=$PWD/linux-7.2.5/drivers/gpu/drm/i915 KCFLAGS="-I$PWD/linux-7.2.5/include/trace-shim" -j5 modules`
  (the trace-shim include dir makes i915's `../../drivers/...` tracepoint includes resolve; also
  needs `drivers/platform/x86/intel_ips.h` from the source tree).
- `i915-lkf/install.sh` / `uninstall.sh` — install to `/lib/modules/<kver>/updates/i915.ko.zst`
  (overrides stock i915; takes a snapper snapshot first; refuses on a snapshot/overlay boot);
  both also (un)install `lkf-panel-orientation.conf` and rebuild the initramfs/UKI.
- `i915-lkf/autobuild/` — automatic rebuild on kernel updates. `setup.sh` installs
  `/usr/local/lib/lkf-i915/{lkf-i915-build,lkf-i915-sync,lakefield-9840.patch}`, pacman hook
  `/etc/pacman.d/hooks/85-lkf-i915.hook`, `lkf-i915-sync.service` (boot) and
  `lkf-i915-build@<kver>.service`. Build = sparse git fetch of i915 from github.com/gregkh/linux
  tag v<ver> (~5 s), patch, build (~3.5 min), verify, install, desktop notification.
  **The pacman hook builds synchronously (since 2026-10-18)**: `lkf-<c>-sync --hook` runs the
  build in the foreground (output on the terminal + `systemd-cat -t lkf-<c>-build`), so pacman
  and Omarchy's "Reboot?" prompt wait for it, and hook 85 sorts after `70-dkms-*` and before
  `90-mkinitcpio-install`, so pacman's own UKI build already contains the new i915
  (`LKF_INITRAMFS_FOLLOWS=1` when linux-omarchy is a target; headers-only/setup.sh/boot runs
  still `limine-mkinitcpio` themselves; `LKF_IN_PACMAN=1` skips the db.lck wait, which would
  stall in a hook, and caps the network wait at 1 min). Before: the hook only queued the
  service, Omarchy offered the reboot at once and rebooting killed the build (7.2.5 → 7.2.8,
  2026-10-18: booted on simpledrm + llvmpipe, load 16, keys repeating). The boot sync service
  stays as the fallback (`lkf-<c>-sync --queue`, the only background mode; since 2026-10-19 a plain `lkf-<c>-sync` builds in the foreground for i915/bt/ish); the per-kernel flock serialises both.
  **Deployed + verified 2026-10-18 20:25** (same-version reinstall of linux-omarchy + headers):
  hooks 5/9 i915 (4.3 min) and 6/9 bt ran in the foreground before 7/9 "Updating linux
  initcpios", one UKI build, it contains `updates/{i915,hci_uart}.ko.zst`, pacman returned after
  339 s, no background units. Side effect of reinstalling the RUNNING kernel version only:
  Omarchy's "Restoring Linux kernel modules" hook puts the files back before DKMS, so `dkms
  install` exits 6 ("already installed") and `dkms status` says built, not installed (files
  fine); `sudo dkms install --force <mod>/<ver> -k <kver>` fixes the bookkeeping.
  `setup.sh` also installs `../lkf-panel-orientation.conf` and (since 2026-10-19) builds in the foreground
  (plain `lkf-i915-sync`; `--foreground` is kept as an alias; before, it only queued the service and a reboot right after
  setup.sh killed the build: the 1040 half mode went missing that way).
  **After changing the patch, re-run `autobuild/setup.sh`** to deploy it (triggers rebuild).
  Logs: `journalctl -t lkf-i915-build` (the `-u 'lkf-i915-build@*'` glob form errors).
- `i915-lkf/prm/` (local) — Intel Lakefield PRMs (`vol04`, `vol08`, `vol12`, `vol2c1/2` .pdf +
  pdftotext .txt; grep the .txt for register names/offsets).
- `i915-lkf/dsi/` — display debugging: `lkf-regdump`/`lkf-regwrite` (direct MMIO via PCI BAR),
  snapshot/test scripts and their results. `i915-lkf/gputest/` — GPU tests (`gpu-nop`: raw
  empty batch via i915 ioctls; `gpu-gl`: surfaceless EGL/GLES triangle; `gpu-probe`: softpinned
  MI_STORE_DWORD_IMM at chosen PPGTT addresses / write paths, `gpu-probe <node> <addr>...`
  for ad-hoc addresses; runs as the user, no Mesa) and results. `gputest/decode/` holds
  decoded hang dumps.
- `mesa-lkf/` — Mesa 26.2.2 source (research). `mesa-lkf/build/src/intel/tools/aubinator_error_decode`
  decodes i915 error states (built with a `nir_print_instr` stub, since a no-driver Mesa
  build only has a NIR stub; `mesa-lkf/venv` has meson/ninja/mako). Mesa doesn't know 0x9840:
  sed the dump's `PCI ID:` line to 0x8a52 first.
- `media-lkf/` — VA-API: `media-driver/` = upstream tag intel-media-26.2.4 + patch, `build/`
  (Gen11-only cmake build, 16+9 min; `-DGEN8/9/12,MTL,ARL,BMG,LNL,NVL,CRI,PTL=OFF`; CMake 4 needs
  `-DCMAKE_POLICY_VERSION_MINIMUM=3.5.0`), `test/` (clips + `run-decode-test.sh [driver_dir]`).
  `autobuild/`: `setup.sh` installs `/usr/local/lib/lkf-media/{lkf-media-build,lkf-media-sync,patch}`,
  pacman hook `91-lkf-media.hook` (intel-media-driver/intel-gmmlib/libva), `lkf-media-sync.service`
  (boot), `lkf-media-build.service`; driver → `/usr/local/lib/lkf-media/dri/iHD_drv_video.so`,
  stamp `built-for`. Sync moves a stale driver to `.stale` before rebuilding (media-driver and
  gmmlib must match). Logs: `journalctl -t lkf-media-build`.
- `bt-lkf/probe/` — `bt-probe.ko`, a serdev driver for `INT33E4`: `power=0` (default) only
  reports GBTK/GNUM/kill level; `power=1` pulses `\_SB.BTRK` and sends HCI_Reset, Intel Read
  Version (0xfc05) and Read Local Version, hex-dumping replies. `run-bt-probe.sh` (sudo) runs
  both stages with a pad-name safety check; `bt-probe.log` is the 2026-09-30 result. Build: `make`.
- `bt-lkf/hci-intel-int33e4.patch` — the Bluetooth driver: patch to 7.2.5 `drivers/bluetooth/
  hci_intel.c` (a/ b/ paths, `patch -p1` inside drivers/bluetooth): serdev driver for `INT33E4`,
  `intel_hu_to_idev()` instead of tty-parent matching, CcP/JfP/HrP variants, serdev baud changes,
  operational-firmware handling. Param: `hci_uart.serdev_oper_speed` (default 6000000, used for
  the firmware download; bootloader switched with 0xfc10 via `intel_set_run_speed()`, fallback
  0xfc06 at 3M). Serdev boot sequence: download at 6M, send the Intel reset at 6M, wait
  until sent, switch the host to 115200 (the firmware always boots there), 50 ms, then
  `intel_set_run_speed()` = 0xfc10 to `serdev_run_speed` (3686400). Don't use upstream's
  "0xfc06 back to 115200 before the reset" dance on serdev: it garbled the boot notification
  (setup failed on the first install, 2026-09-30). Serdev uses `intel_serdev_proto` (no generic
  set_baudrate; the download speed is set inside `intel_setup()` while the bootloader runs) and
  `HCI_QUIRK_NON_PERSISTENT_SETUP`, so setup reruns on every open. **Suspend:** the controller
  loses its firmware in s2idle and wakes in its bootloader; the serdev resume callback schedules
  `hci_reset_dev()` 1 s later (close/open → setup reloads the firmware). Resetting from the
  callback itself was too early (boot event arrives, then 0xfc05 tx timeout). The HCI core's own
  resume commands fail with -56 before that; harmless. `bt-lkf/src.orig/` (pristine) and
  `bt-lkf/src/` (working) are git-ignored copies of 7.2.5 `drivers/bluetooth` (sparse fetch from
  github.com/gregkh/linux). Build only hci_uart.ko: `cp bt-lkf/Kbuild.hci_uart bt-lkf/src/Kbuild`
  then `make -C /lib/modules/$(uname -r)/build M=$PWD/bt-lkf/src modules`. Regenerate the patch (the
  working copy has `#ifdef LKF_FAULT_INJECT` test code, param `lkf_fail_setup` = fail N setups
  after the download-speed switch; build it with `KCFLAGS=-DLKF_FAULT_INJECT` →
  `src/hci_uart-inject.ko` for `test-setup-retry.sh`): `python3 bt-lkf/strip-inject.py
  bt-lkf/src/hci_intel.c /tmp/h.c`, then `diff -ruN --label a/hci_intel.c --label b/hci_intel.c
  bt-lkf/src.orig/hci_intel.c /tmp/h.c`.
  Tests (sudo), logs in `bt-lkf/test-logs/`: `test-hci-intel.sh` (loads the working-tree module
  without installing), `test-reload.sh [N]` (reloads the installed module N times),
  `test-suspend.sh [N]` (N s2idle cycles, then a real scan and the connected devices).
  `pair-fold-keyboard.sh` (as the user, no sudo): pairs the Fold's own keyboard ("Lenovo Fold
  Mini Keyboard"). It advertises LE-only, limited-discoverable (a short window), with NO name
  field: the name is only in Microsoft Swift Pair manufacturer data (company 0x0006, "Lenovo
  Fold"), so pickers show it as a bare address; it also takes a new random address each pairing
  session. The script keeps a scan running, finds it
  by that data, pairs with a KeyboardDisplay agent (type the passkey on the keyboard), trusts,
  connects and sets alias "Fold Keyboard". Paired + working 2026-09-30. Superseded for normal use
  by `lkf-swiftpair-alias` (see autobuild below): Omarchy's Bluetooth panel hides devices whose
  label (BlueZ `Name` || `Alias`) looks like an address (`Model.js` `hasHumanName`), and pairs via
  Omarchy's `bt-agent -c NoInputNoOutput` user service (Just Works, no passkey).
- `bt-lkf/autobuild/` — install + automatic rebuild, same design as the i915 one: `setup.sh`
  (run as the user; uses sudo) installs `/usr/local/lib/lkf-bt/{lkf-bt-build,lkf-bt-sync,
  hci-intel-int33e4.patch,Kbuild.hci_uart}`, pacman hook `/etc/pacman.d/hooks/86-lkf-bt.hook` (synchronous, before mkinitcpio: see i915),
  `lkf-bt-sync.service` (boot) and `lkf-bt-build@<kver>.service`, builds the running kernel in
  the foreground (~1 min: sparse fetch of drivers/bluetooth, patch, build, verify) into
  `/lib/modules/<kver>/updates/hci_uart.ko.zst`, then reloads hci_uart. `setup.sh --remove`
  undoes everything including the modules. **After changing the patch, re-run `setup.sh`.**
  Also installs `lkf-swiftpair-alias` (Python/GDBus, `/usr/local/lib/lkf-bt/`) as a global
  systemd **user** service (`/etc/systemd/user/lkf-swiftpair-alias.service`): it sets the BlueZ
  `Alias` of devices with Swift Pair data (mfr 0x0006, beacon 0x03, name at offset 3 for
  sub-scenario 0x00, 12 for 0x01) to that name, only while `Name` is absent and `Alias` is the
  address default, so the Fold keyboard shows as "Lenovo Fold" in the panel.
  `setup.sh --alias-helper` installs only that. Logs: `journalctl --user -u lkf-swiftpair-alias`.
  Verified 2026-09-30: the keyboard (at yet another address) showed as "Lenovo Fold"
  in the panel and paired from it (Just Works via bt-agent; no passkey needed).
  **Bluetooth keyboard at the LUKS prompt (opt-in):** `setup.sh --initramfs` installs the
  mkinitcpio hook `lkf-bluetooth` (`/etc/initcpio/{install,hooks}/lkf-bluetooth`, from
  `lkf-bluetooth.initcpio-{install,hook}`), `/usr/local/lib/lkf-bt/initramfs-dbus.conf` (root-only
  bus, no user switch) and `/etc/mkinitcpio.conf.d/zz-lkf-bluetooth.conf` (sorts after Omarchy's
  conf.d, inserts the hook right before busybox `encrypt`; `LKF_BT_INITRAMFS_MATCH="Lenovo Fold"`).
  The image gets the LPSS UART chain, pinctrl_lakefield, bluetooth/btintel/patched hci_uart/uhid,
  `intel/ibt-20-1-3.{sfi,ddc}`, dbus-daemon, bluetoothd, main/input.conf and ONLY the
  `/var/lib/bluetooth/<adapter>/<dev>` dirs whose Name/Alias matches (+ adapter settings/identity,
  cache). run_hook starts dbus-daemon + `bluetoothd -n` in the background; run_cleanuphook kills
  them and removes `/run/dbus/system_bus_socket` (/run moves into the real root). setup.sh test-
  builds with `mkinitcpio -g` and checks the contents before `limine-mkinitcpio`; on failure it
  drops the conf.d file. `lkf-bt-build` rebuilds the initramfs after a module rebuild when the
  conf.d file exists. **Re-pairing the keyboard needs `setup.sh --initramfs` again** (new keys).
  SECURITY: this puts the keyboard's LTK/IRK in the unencrypted UKI on the ESP, so it is opt-in:
  explain that and ask before enabling it. Undo: `setup.sh --remove-initramfs`.
  Boot-time logs land in `/run/lkf-bt/` (bluetoothd -d, dbus, input devices at handover,
  power-off) plus `lkf-bluetooth:` kmsg markers. History: (1) first boot: no bluetoothd output,
  and afterwards the real bluetoothd's HoG setup failed on the link inherited from the initramfs
  (uhid_create getpeername ENOTCONN) and stayed stuck until `systemctl restart bluetooth` →
  cleanup now does `btmgmt --index 0 power off` (verified: desktop keyboard fine after boot);
  also cmac/ccm/aesni added for SMP. (2) dbus-daemon: "Could not get password database
  information … user ID 0" → bluetoothd "Did not receive a reply" → exit: the busybox image has
  no /etc/passwd (only the systemd hook adds one), so the install hook writes root-only
  passwd/group. **Verified 2026-09-30 (author):** the Fold keyboard typed the LUKS password at the
  Plymouth prompt and kept working after login; `/run/lkf-bt/input-devices.txt` listed "Lenovo
  Fold Mini Keyboard" at handover, and power-off at handover was clean.
  Logs: `journalctl -t lkf-bt-build`. Dry run as the user (same for i915/ish): copy lkf-<comp>-build, the
  patch, the Kbuild (bt/ish), `lib/lkf-build.sh` and `lib/keys/gregkh.asc` (into `keys/`) into one dir,
  then `LKF_CACHE=<dir>/cache <dir>/lkf-<comp>-build $(uname -r) --no-install`.
  **Shared build library (2026-10-05):** `lib/lkf-build.sh` (installed to `/usr/local/lib/lkf/`, kept
  while any component still uses it) runs fetch → **signed-tag check** (tag must be an annotated
  `v<ver>` signed by Greg Kroah-Hartman, key `lib/keys/gregkh.asc`, pinned fingerprint
  647F28654894E3BD457199BE38DBBDC86092693E, never expires; fails closed) → patch → build → verify →
  install, with per-component hooks; a flock per kernel stops parallel builds. i915's unsigned
  kernel.org tarball fallback is gone. fold-lkf builds via DKMS now (`dkms.conf`); touch-lkf fetches
  the pinned ithc commit by hash instead of a tarball. i915 via DKMS: deferred until the fold DKMS
  module has survived one real kernel update. **Deployed 2026-10-05 19:15** (bt/ish/fold/touch
  setup.sh + the i915 build script copied by hand): all five `--check` installed; hci_uart and
  eclite rebuilt through the library (tag check passed, same srcversion as before); fold module
  from `updates/dkms/`, old autobuild pieces gone; s2idle afterwards fine. Foreground setup.sh
  builds print to the terminal, only service builds land in `journalctl -t lkf-<comp>-build`.
  **Kernel-update recorder (local, `i915-lkf/kupdate/`, installed 2026-10-05):** pacman hooks on
  `linux-omarchy` (94 pre snapshot + journald 1 s sync, 95 → `lkf-kupdate-watch.service`: waits for
  our builds/DKMS, reports modules, build logs, UKI contents (i915 srcversion inside the .initrd),
  cmdline; verdict + notification) and `lkf-kupdate-boot.service` (90 s after the first boot into
  the new kernel: loaded module paths, DSI, BT, battery, touch, warnings). Reports in
  `/var/log/lkf-kupdate/`. Test run on 7.2.5-3: both OK. `uninstall.sh` removes it.
- `ish-lkf/` — battery. `ishtp-eclite-lkf.patch` (a/ b/ paths, `patch -p1` inside
  `drivers/platform/x86/intel`): `INT3538` fallback + 0x1A8 buffer + AC/BAT1 change uevents + event queue (no lost ISH events). `Kbuild.eclite` builds only
  `intel_ishtp_eclite.ko`. `src.orig/`, `src/` (local): pristine/working `ishtp_eclite.c`;
  regenerate with `diff -ruN --label a/ishtp_eclite.c --label b/ishtp_eclite.c src.orig/ishtp_eclite.c src/ishtp_eclite.c`.
  `autobuild/` = same design as bt-lkf: `setup.sh [--remove]` installs
  `/usr/local/lib/lkf-ish/{lkf-ish-build,lkf-ish-sync,ishtp-eclite-lkf.patch,Kbuild.eclite}`,
  `/etc/udev/rules.d/90-lkf-ish.rules` (modprobe intel_ish_ipc + `new_id` "8086 98fc"; no ISH
  rebuild needed; also `power/wakeup=enabled`, since 2026-10-06: the lid comes through the ISH and
  intel_ish_ipc only arms the ISH as an s2idle wake source if `device_may_wakeup()`, so without it
  unfolding never woke the machine), hook `91-lkf-ish.hook` (synchronous like i915/bt; not in the initramfs, so after mkinitcpio is fine), `lkf-ish-sync.service`, `lkf-ish-build@<kver>.service`
  (sparse fetch of the one file, ~20 s) → `/lib/modules/<kver>/updates/intel_ishtp_eclite.ko.zst`.
  Logs: `journalctl -t lkf-ish-build`. Local tests (root): `test-ish-bind.sh`, `test-eclite.sh`.
- `fold-lkf/` — keyboard on the screen. `lkf_fold_dock.c` + `Kbuild`: standalone out-of-tree
  module (no upstream source; build `make -C /lib/modules/$(uname -r)/build M=$PWD/fold-lkf
  modules`). `fold-dock.lua`: the Hyprland helper. `autobuild/` = same design as ish-lkf:
  `setup.sh [--remove]` (as the user; sudo) installs `/usr/local/lib/lkf-fold/{lkf-fold-build,
  lkf-fold-sync,lkf_fold_dock.c,Kbuild}`, `/usr/local/share/lkf-fold/fold-dock.lua`, hook
  `91-lkf-fold.hook`, `lkf-fold-sync.service`, `lkf-fold-build@<kver>.service` (a few seconds)
  → `/lib/modules/<kver>/updates/lkf_fold_dock.ko.zst`, then `hyprctl reload`. Autoloads by
  modalias `acpi:LEN009E:`. Logs: `journalctl -t lkf-fold-build`. setup.sh also installs
  `iio-sensor-proxy` (pacman), `/usr/local/lib/lkf-fold/lkf-rotate` and its user service
  (`--remove` undoes the service, keeps the package). The half-screen mode itself
  is in the i915 patch (redeploy with `i915-lkf/autobuild/setup.sh`).
- `cam-lkf/` — webcam turned with the device (see Current state). `setup.sh [--remove]` (as the
  user; sudo): pacman `v4l2loopback-dkms` (DKMS rebuilds it on kernel updates, no own autobuild)
  + build tools `rust shaderc clang libva`, `cargo build --release --locked` in `relay/`
  (bindgen for libva/V4L2 in build.rs; links libva, dlopens libvulkan, so no rebuild on kernel
  updates), `/usr/local/lib/lkf-cam/lkf-camera-relay`, `/etc/systemd/system/lkf-camera-relay@.service`
  (enabled as `@$USER`), `/etc/modprobe.d/lkf-camera.conf`, `/etc/modules-load.d/lkf-camera.conf`,
  `/etc/udev/rules.d/72-lkf-camera.rules`. Re-run after changing any file there.
  The real camera is hidden from the user, so tests on it need root (pkexec).
- `touch-lkf/` — touch/pen (#14). `ithc-lkf.patch` (a/ b/ paths, `patch -p1` inside ithc's
  `src/`); `setup.sh [--remove]` (as the user; sudo): tarball of quo/ithc-linux at the pinned
  commit + patch → `/usr/src/ithc-0.1.lkf2`, `dkms install` (pacman's dkms hook rebuilds on
  kernel updates; bump `VER` when the patch changes), plus `90-lkf-touch.rules`,
  `lkf-touch-reprobe.service`, `/usr/local/lib/lkf-touch/lkf-touch-reprobe` (dock re-probe).
  `setup.sh [--intx|--remove]`; `README.md` (author-facing, security note).
  Touch/pen mapping lives in `fold-lkf/fold-dock.lua` (redeploy with fold-lkf's setup.sh), except
  the docked finger rescale (ithc patch + `lkf-touch-dock` + `91-lkf-touch-dock.rules`, installed by
  setup.sh in both modes; 1032 must match `LKF_HALF_VDISPLAY`). DKMS version now `0.1.lkf4`.
  `test-dock-touch.sh` (sudo, local): finger/pen counts per phase, docked vs undocked (hidraw + evdev + IRQs).
  Local: `src.orig/`, `src/` (pristine / working ithc `src/`, working copy includes the
  `#ifdef LKF_EXP` experiment code: build `make -C /lib/modules/$(uname -r)/build
  M=$PWD/touch-lkf/src CONFIG_HID_ITHC=m KCFLAGS=-DLKF_EXP modules`). Regenerate the patch:
  copy `src` elsewhere, `strip-exp.py <copy>`, then per file `diff -uN --label a/F --label b/F
  src.orig/F <copy>/F` (ithc-main.c, ithc.h, ithc-debug.c). Tests (sudo, logs in
  `test-logs/`): `load-debug.sh [params] | --report` (mode, IRQ type, counters, rescue
  events), `test-irq-variants.sh [secs] [variants]` (+ `EXTRA=`), `test-ithc.sh`,
  `test-dock-rebind.sh`, `test-idle.sh`, `test-pen-stall.sh`, `thc-stalled.sh` (dump +
  recover), `test-msi.sh`, `hid-feature.py`; as the user: `check-desktop-input.sh`,
  `irq-watch.sh`; `evcount.py`, `rdesc.py`, debugfs `ithc/*/regs` (register dump).
- `audio-lkf/` — audio (#13). `autobuild/setup.sh [--check|--legacy|--remove]` (as the user; sudo):
  DSP mode installs the modprobe option, Lenovo's DSP firmware (downloads n2pa115w.exe once to
  `~/.cache/lkf-audio/`, checksummed, `innoextract`), `91-lkf-audio-dmic.rules`,
  `51-lkf-dmic.wireplumber.conf`, `51-lkf-mic.pipewire.conf`, builds `lkf-mic-fadein.c`; takes
  effect after a reboot. `--legacy` = `90-lkf-audio.rules` only. No module build. Local only:
  `src.git/` (sparse kernel `sound/`; not exactly Omarchy's 7.2.5), debug avs in `intel/avs/`,
  test scripts, `fw/`, `test-logs/` (NHLT.dat, suspend/A-B logs).

- `lpss-lkf/` — S0ix fix (#18): `intel-lpss-pci-lkf.patch` adds `0x98ab` (`bxt_spi_info`) to
  `drivers/mfd/intel-lpss-pci.c` (a/ b/ labels, `patch -p1` inside drivers/mfd); `Kbuild.lpss`;
  `autobuild/` = same design as ish-lkf (shared lib, signed tag, sparse fetch of intel-lpss-pci.c +
  intel-lpss.h) → `/lib/modules/<kver>/updates/intel-lpss-pci.ko.zst`, hook `87-lkf-lpss.hook`
  (synchronous, before mkinitcpio: the module is in the UKI via the BT initramfs hook), always
  rebuilds the UKI; never reloaded live (drives the BT UART + I2C) → reboot. `setup.sh
  [--check|--remove]`; `--check` also reports whether 00:1e.3 has a driver. Logs: `journalctl -t lkf-lpss-build`.
- `pm-lkf/` — suspend power. Tracked: `suspend-log/` = per-suspend battery logger, `setup.sh [--check|--remove [--purge]]`
  installs the system-sleep hook `/usr/lib/systemd/system-sleep/lkf-suspend-log` (pre/post TSV lines in
  `/var/log/lkf-suspend.tsv`: energy, %, status, AC, LPIT us, wake IRQ; journal tag `lkf-suspend-log`) and
  `/usr/local/bin/lkf-suspend-report [--since D] [--min-minutes N]` (pairs pre/post, avg W only for battery
  suspends >= 10 min, S0ix % from LPIT). Only systemd suspends are logged (rtcwake bypasses hooks).
  Local, git-ignored: `test-s2idle-residency.sh` (`LKF_D3=` forces functions to D3hot), `test-s0ix-blockers.sh`, `trace-suspend-power.sh` (which power resources switch in a suspend; see open item 5c).
- `face-lkf/` — face unlock (#16). `setup.sh [--check|--remove|--add]` (as the user; sudo):
  `yay -S howdy-next`, `howdy download-models`, `lkf-ir-emitter` (C, `--on|--off|--status`) to
  `/usr/local/lib/lkf-face/` + udev `73-lkf-face-ir.rules`, howdy config, enrolment (`--add` = another
  pose), PAM blocks marked `# lkf-face:` in `/etc/pam.d/sudo` and `polkit-1` (+ `omarchy-lock-face`),
  lock-screen patch `omarchy-lock-face.patch` applied by a copy of `fold-lkf/lkf-omarchy-shell-patch`
  (now takes `--patch/--target/--name`) + hook `92-lkf-face-shell.hook`; polkit dialog patch `omarchy-polkit-face.patch` + hook `92-lkf-face-polkit.hook`; lock PAM file in `pam.d/`. `--remove` takes PAM out
  first; keeps the package and face models.

## Hard-won lessons (read before experimenting)
- **Direct MMIO can hang the machine**: reading display registers while the display is in
  DC5/DC6 locks the CPU. Only use the dsi/ MMIO tools when booted with `i915.enable_dc=0`
  (the tools enforce this; `LKF_MMIO_FORCE=1` overrides — don't).
- A hard hang loses recent logs (btrfs commits every 30 s). `debug-logging.sh` installed
  `/etc/systemd/journald.conf.d/lkf-debug.conf` (SyncIntervalSec=1s); removed 2026-09-30
  (default 5 min again). Re-run `i915-lkf/debug-logging.sh` before crash-prone experiments.
- When the screen is dark the user types blind and there is no audio: tests must be single
  scripts, time-staged, that log to disk/journal, `sync`, and auto-reboot at the end (with
  a Ctrl+C window). Hyprland DPMS: `hyprctl dispatch 'hl.dsp.dpms({ action = "disable" })'`.
- Suspend without the user: `sudo rtcwake -m freeze -s 15` (s2idle, auto wake).
- Runtime display debug: `echo 0x1e | sudo tee /sys/module/drm/parameters/debug`.
- Recovery: at the Limine menu press E and add `module_blacklist=i915`, or boot a Snapshots entry.
  Ctrl+Alt+F<n> VT switching does NOT work on this machine (author report 2026-09-30), so a TTY is
  not a recovery path; with i915 blacklisted Mesa falls back to llvmpipe, so config reverts can be
  done from the (slow) desktop.
- Omarchy masks NetworkManager-wait-online, so `network-online.target` is meaningless at boot.
- `set -o pipefail` + `cmd | grep -q` gives false failures (SIGPIPE) — capture output first.
- **VA-API VPP hangs the GPU**: ffmpeg `scale_vaapi`/`transpose_vaapi` (render engine) gave
  "GPU HANG ... Resetting rcs0" every time (2026-10-01, recovered). VA-API *decode* (JPEG,
  H.264, …) is fine, and so is Vulkan compute (ANV) on VA-API surfaces: do scaling/rotation there.
- git.kernel.org doesn't support partial clone; cdn.kernel.org tarballs (160 MB) were very slow.
- `/dev/mem` is useless for ACPI NVS (`CONFIG_STRICT_DEVMEM`/`IO_STRICT_DEVMEM`), and there's no
  ACPI debugger. To read GNVS fields or call ACPI methods, use a small module
  (`acpi_evaluate_integer(NULL, "\\GBTK", …)`), as `bt-lkf/probe/` does. DSDT disassembly:
  the `acpica` package's `iasl -d` (unpack the Arch package if it isn't installed).
- Pad states: `/sys/kernel/debug/pinctrl/INT34C4:00/pins` (root). Its third field is the
  ACPI/gpiochip line number that `GNUM()` returns, not the pin index.
- **Look for vendor documentation first** (a lesson from 2026-10-04): Intel's public PRMs
  (`i915-lkf/prm/`) and the Windows driver package (INF, registry, binaries; innoextract) each
  answered questions that took days of probing (0xfc10, Lenovo DSP firmware, THC INTx, no PG2).
  Revisit "harmless" warnings: power well 2 and 0x64834 had findable root causes.
- **One active i915 change per reboot.** A build bundling three display experiments hung on the
  second suspend (2026-10-05) and the cause could not be attributed. Enable lockup panic + pstore
  for i915 tests.
- i915 reports only the FIRST unclaimed MMIO access per boot (unless `i915.mmio_debug` is on): a
  new "Unclaimed ..." warning may be old behaviour that an earlier, now-fixed one used to mask.
- `systemctl mask --runtime` (a /run symlink) can't override a unit file in `/etc`; to keep a
  udev-triggered service from running in a test, move its rule aside.
- Omarchy specifics: use the `omarchy` skill before editing ~/.config/hypr etc. Privileged steps:
  give the user a script to run with sudo in their terminal; agent-side use `pkexec`.

## Open items / next steps
1. Desktop on GPU verified; s2idle suspend/resume with WebGL running verified 2026-09-30
   (`gputest/run-suspend-test.sh`: 60 fps after resume, 0 hangs); idle GPU load fine; Vulkan fine; video decode works (Chromium out of the box, mpv via mpv.conf).
   (Background: LKF PPGTT is 36-bit like EHL; above 0x10_0000_0000 the CS fetched wrong pages.
   Fixed via `lkf_info` with `.__runtime.ppgtt_size = 36`. icl_info's VCS2 is still assumed.)
2. Power well 2 timeout and "Unclaimed write to register 0x64834": fixed 2026-10-04 (LKF has no
   PG2, and its PSR_IMR is per transcoder); see item 7.
3. Bluetooth: installed, operational UART at 3686400, **A2DP headphones verified (author, 2026-10-01)**
   (reboot, mouse + Fold keyboard pairing, suspend/resume verified at 115200 earlier).
   Resume: ready ~4 s after `PM: suspend exit` (was ~14.6; see below).
   **A2DP stalls until reconnect (2026-10-26, under investigation, ROADBLOCKS #7):** 13:39:27
   (boot -1) and 14:07:44: wireplumber `spa.bluez5.sink.media: Missing completion reports for
   packet` ×8 (no NOCP for the A2DP ACL), then AVDTP Suspend timeout (110) and a late reply
   ("Transaction label doesn't match", Bad State) = remote link alive. Kernel: no hci_uart
   error during either (no Frame reassembly, so RX byte loss unlikely). Boot -1 escalated:
   13:42 0x2042/0x2041 tx timeouts with "unexpected event for opcode 0x2042" 0.5 s after the
   timeout (Command Complete >2 s late), 13:44 0x0c1a timeouts, transport error, reboot.
   Ruled out: LPM (serdev has no wakeup → `STATE_LPM_ENABLED` never set); RTS/CTS is on after
   the 0xfc10 switch (`hci_uart_set_flow_control(hu, false)`). Concurrent links at the time:
   Fold keyboard LE (7.5 ms interval), WH-1000XM6 A2DP + HFP + head-tracking HID
   (`hid-sensor-hub 054C:0F8A`); a Wi-Fi burst 37 s before.
   **Captured 14:19 (`/var/tmp/lkf-bt-stall/20261026-141930/bt.btsnoop`, `bt-lkf/capture-stall.sh`,
   local):** codec LDAC, 677 B ACL every 8 ms (one 2-DH5 each), NOCP 1-5 ms later. 14:19:33.218
   last normal NOCP; #602-605 sent, never completed (credits gone); then 1 NOCP at 38.14 and 1 at
   46.41 (1 packet per 5-8 s). No vendor/mode-change/disconnect event; keyboard LE RX kept
   arriving (RX path fine; TX/CTS unproven); keyboard nearly idle at onset; Wi-Fi a few KB/s.
   PipeWire's 8 warnings fire at the first late NOCP (5 s after onset). First commands after
   (14:19:55, panel discovery: 0x2005/0x2041/0x202d) all timed out → firmware wedged by then.
   **Probe during the stall (14:27, `probe-20261026-142726/`, `bt-lkf/probe-stall.sh`):** local
   Read RSSI (0x1405) → no reply at all; Disconnect, LE Set Ext Adv Enable (power off), Create
   Connection → no Command Status/Complete either; keyboard LE ACL still arriving 8 min into the
   stall. So host→controller is the stuck direction (CTS low vs host TX stuck vs firmware
   swallowing still open). `bluetoothctl power off` fails (its commands time out); disconnect
   doesn't restore commands. **`rfkill block bluetooth; sleep 3; rfkill unblock` recovers fully**
   (close → `intel_serdev_shutdown` → fresh firmware; as the user). UART is PIO (00:1e.1 DMA
   chans in_use 0; IRQ 21 ttyS5 alive); `/proc/tty/driver/serial` doesn't exist on this kernel.
   Core watchdog useless here: `hci_link_tx_to` needs 45 s since `acl_last_tx`, refreshed by each
   late NOCP. No multipoint (author). linux-firmware 20260916 is current (CcP fw 193-33.24 = 2024);
   Lenovo's BT package n2pww13w (23.40.0.2) = ibtuart only; ibtuart.sys loads `Fw.sfi`/
   `ibtfw.dat` from `\Program Files (x86)\Intel\Bluetooth\drivers\ibtuart\` (other Intel package,
   not in the 20RL/20RK catalog) and has ETW `IoTimeout`/`RecoveryTriggered` = Windows recovers too.
   **In progress:** driver ACL-stall detector (`serdev_stall_ms` 3000: ACL outstanding, no NOCP →
   Read Local Version; timeout → log CTS/RTS/DSR, tx_skb, txq, `wait_until_sent` drain time →
   `hci_reset_dev()`, 30 s cooldown; also as `hdev->reset` on command timeouts;
   `serdev_stall_reset=N` = log only). AAC A/B started 14:35 (codec confirmed `aac`): no stall
   (author: "AAC seems to work well"). **Locked in (author choice 2026-10-26):** bt setup.sh installs
   `52-lkf-bt-codecs.wireplumber.conf` → `/etc/wireplumber/wireplumber.conf.d/52-lkf-bt-codecs.conf`
   (`bluez5.codecs = [ aac sbc_xq sbc msbc cvsd lc3_swb ]`; HFP names kept in case the list also
   filters HFP) + restarts wireplumber; `--check`/`--remove` handle it. Parse verified (no
   wireplumber errors); profile list with the XM6 not yet seen. Reconnect helper after a reset: not wanted (author: with AAC stable, resets
   should not happen). Unknown: whether 330 kbit/s LDAC would also be stable.
   **Fold keyboard wouldn't reconnect after resume (2026-10-28 12:48, not reproduced):** two
   quick resumes (12:47:17, 12:48:02); hci_uart setup completed normally both times, stall
   detector never fired, but each ended with `Opcode 0x200e failed: -16` (LE Create Connection
   Cancel → Command Disallowed) 0.2 s after setup, first ever occurrence in the journal. The
   keyboard (LE) then never reconnected, even after power-cycling it; desktop otherwise fine;
   author held the power button, so the journal after 12:48:30 is lost. Lead, unproven: an abort
   of the keyboard's LE connect (`hci_abort_conn_sync`, net/bluetooth 7.2.8) racing its completion;
   on a failed cancel the kernel drops the hci_conn anyway (`hci_conn_failed`) → host/controller
   out of sync. Next time: before rebooting run `bt-lkf/capture-stall.sh` / `bluetoothctl info
   <kbd>` + `journalctl -k | tail`, then try `rfkill block bluetooth; sleep 3; rfkill unblock`.
   Who aborts is unknown (0.2 s rules out the 20 s connect timeouts and power-off; left:
   last reference dropped → `hci_conn_timeout`, or a bluetoothd mgmt disconnect/unpair).
   Logging: `sudo bt-lkf/enable-conn-debug.sh [--remove]` (local) = dyndbg `hci_abort_conn` +
   `hci_conn_timeout` live + `/etc/modprobe.d/lkf-bt-conn-debug.conf`, rebuilds the UKI.
   Later: keyboard unpaired; head-tracking off. Parked: Windows
   DDC 0xfc8b 0x0292/0x0293/0x0186 values (Linux loads generic ibt-0040-0041.ddc = ids
   0x0128 `18`, 0x0129 `03 00`; byte hits in ibtuart.sys at 0xbbb0/0xbc50/0xbd21 for 0xfc8b).
   Watch upstream PR #821 (RFC v1, no human review yet; downloads at 921600, keeps 115200).
   Faster operational UART (needed for audio): Windows' `ibtuart.sys` (Lenovo `n2pww13w`,
   https://download.lenovo.com/pccbbs/mobiles/n2pww13w.exe, innoextract) uses vendor cmd
   **0xfc10 {00 00 <baud LE32>}**, never 0xfc06; inf `BaudRate`=3686400 (cap 6M). Sequence
   (setup fn 0x14000a1c0): 0xfc10 in the bootloader, download, CcP-only static reset
   `fc01 {00 00 00 01 00480200}` (boot_param 0x24800), host → 115200, 50 ms + purge, 0xfc10
   to the operational fw, host → target. Also sends DDC 0xfc8b ids 0x0292/0x0293/0x0186.
   Linux's installed ibt-20-1-3.sfi/.ddc are symlinks to ibt-20-0-3.sfi / generic
   ibt-0040-0041.ddc. Probe build: `bt-lkf/src` param `lkf_baud_probe` (bit 7 = 0xfc10 post
   boot, bits 0-6 = 0xfc06 variants), `lkf_probe_speed`; `bt-lkf/test-baud-probe.sh` (sudo,
   restores the installed module at the end; logs `test-logs/baud-probe-*.log`); probe source
   kept as `bt-lkf/hci_intel.c.baudprobe`. **0xfc10 at 3686400 accepted on the first try**
   (2026-10-01): the controller switches BEFORE sending its Command Complete. Patch now:
   `intel_set_run_speed()` (RTS held off, raw 0xfc10, wait_until_sent + 50 ms, host switch, RTS
   on, 0xfc05 check, fall back to the old speed) right after the boot notification, also on the
   fw_variant 0x23 path; setup retries Read Version at the run speed if 115200 times out. Param
   `hci_uart.serdev_run_speed` (default 3686400, 0 = 115200). `bt-lkf/test-run-speed.sh [N]`
   (sudo): working-tree module, N reloads + 2 power cycles + s2idle, then restores the installed one.
   `btmgmt power off/on` failed at first (hci_serdev's close only closes the port with
   NON_PERSISTENT_SETUP; proto close/reset line only on unregister → fw kept running at 3.69M;
   setup at 115200 got garbage, the 3.69M retry failed too, chip-side H4 desync likely). Fix:
   `hdev->shutdown` = `intel_serdev_shutdown()` drops the reset line; setup powers it on after
   >= 1 s low (`INTEL_SERDEV_OFF_MS`), resetting rx_skb while off; last resort power cycle.
   Result `test-logs/run-speed-20261001-215451.log`: 5/5 reloads, 2/2 power cycles, s2idle, all
   at 3686400; resume back ~15 s after wake (was ~8: the core's resume commands time out ~5.5 s
   before resume_work's reset). Installed 2026-10-01 22:01; A2DP verified by the author.
   **Resume speed-up (2026-10-01):** the core's `hci_resume_dev()` runs synchronously in the PM
   notifier (PM_POST_SUSPEND, holds req_sync_lock, delays `PM: suspend exit`) and timed out 3×2 s
   at 3.69M against the bootloader. Now the serdev resume callback sets the host to 115200 at
   once (bootloader answers "unknown command", -56, within ms) and sets `resume_fresh`, so the
   shutdown hook skips the power cycle; setup clears rx_skb at start. `serdev_resume_delay_ms`
   (default 1000): 1000 → ready 6.7/7.5 s after suspend exit, 0 errors
   (`test-logs/resume-time-20261001-221025.log`); 300 is TOO EARLY (reset runs before PM_POST_SUSPEND,
   `hci_resume_dev` sees the device down and never clears `suspended` → discovery stays paused,
   scan 0; once a garbled firmware download). Remaining time = firmware download.
   **Download at 6M (2026-10-01):** bootloader takes 0xfc10 too; `test-dl-speed.sh`
   (`test-logs/dl-speed-20261001-221829.log`, 3 loads each, all exact host speed, 0 errors):
   3M 6.5-6.7 s, 3686400 4.7-5.2 s, 4M 4.4-4.5 s, 6M 3.4-3.6 s (scales with baud: wire-bound).
   Host ceiling: LPSS UART `8086:98a9` = `bxt_uart_info` 100 MHz clock, dw8250 16x oversampling
   (divider only divides) → max 6.25M; Windows caps at 6M. Default now 6M. **Installed
   2026-10-01 22:30**; resume ready 4.1/4.2 s after `PM: suspend exit`, 0 errors
   (`test-logs/resume-time-20261001-223229.log`); module load → powered in ~4 s.
   `bt-lkf/test-resume-time.sh [N] [delays]` (sudo, restores the installed module).
   **Seen 2026-10-04 (2nd of two back-to-back s2idle cycles):** post-resume download at 6M
   failed (`command 0xfc09 tx timeout`, "Failed to send firmware data (-110)") and nothing
   retried → hci0 off until `bluetoothctl power on` (that needed the last-resort power cycle,
   then worked). **Setup retry (2026-10-04, INSTALLED 16:15; injection test 6/6 ok,
   `test-logs/setup-retry-20261004-161209.log`):**
   `intel_setup()` (serdev) = up to 3 × `intel_setup_once()`; after a non-fatal failure it
   powers the chip off (>= 1 s, fresh bootloader), the 3rd attempt downloads at 3M; after the
   final failure (or a fatal one: -ENOENT/-EINVAL/-ENODEV/…) the chip is left off so the next
   open starts clean. Test: `sudo bt-lkf/test-setup-retry.sh` (fault-injection build, see the
   bt-lkf layout entry). Injection only proves the retry mechanics, not the trigger (6M download
   dying after resume): watch real s2idle cycles for "Setup failed (…), power cycling".
   **LUKS-prompt bringup speed (2026-10-07):** first boot: early start /init+0.10, registered +0.39, pipelined download 1.55 s,
   setup complete at kernel 3.36 s (was 7.3) = /init+2.20 (was 3.8-5.4). Keyboard: host scans
   50 ms after power-on; after its first advertisement connect 52 ms, encryption +96 ms, HoG
   ~0.88 s (≈62 ATT round trips: 34 reads, 23 Read Blob = report map, 5 writes; GATT cache works,
   no rediscovery; conn interval already 7.5 ms min) → floor without BlueZ report-map caching.
   That boot the keyboard only advertised 12.3 s after the scan started (asleep: user-side).
   Before:
   15 boots: /init → hci_uart registered 0.55 or 1.05 s (udev coldplug); "Device boot timeout"
   1.0 s in 6/15 boots (probe's 20 ms low pulse never resets a controller powered since
   firmware → no boot notification); download (Firmware Version → Waiting for download)
   2.4-3.1 s for 3235 synchronous 0xfc09 of ~253 B (wire 1.37 s → ~0.4 ms host latency per
   round trip; C2 exit 151 us, C3 1034 us); setup complete → keyboard input 1.03-1.13 s.
   Branch: first boot wait `serdev_boot_wait_ms` 100 (a booting chip notifies within ~15 ms).
   DON'T detect "already powered" from the reset GPIO: GPIOD_ASIS read 1 after a reload with
   the line low → Read Version sent before the boot event → lost, UART desync, setup failed
   every time (2026-10-07). `serdev_setup_qos_us` 50 (download 3.33 → 2.94 s); pipelined
   download `serdev_dl_window` 8 (bootloader ncmd 31; 2.2 s at windows 8/16/31 = chip-bound
   ~0.68 ms/fragment); initramfs run_earlyhook loads the UART chain in the background before
   coldplug; opt-in btmon capture `LKF_BT_INITRAMFS_SNOOP` (contains the typed password!).
   Tests: `sudo KO=$PWD/src/hci_uart.ko bt-lkf/test-dl-latency.sh 3 "win1 win8"`,
   `PARAMS=... test-resume-time.sh`; btmon can't see the pipelined (raw) fragments.
   Resume (pipelined): delay 3000 → 10/10 clean, ready 5.0 s after resume; 1000 → 2/5 failed
   (bootloader status 0x1f mid-download, then the sync retry failed too = the known
   early-resume corruption); 300 → scan 0. `serdev_resume_delay_ms` default now 3000 (was 4000).
4. Test USB-C displays. Touch/pen: done (#14). Audio: done (speakers + mics, DSP mode, #13).
   Touch while docked:
   **DONE 2026-10-06 (verified by the author: taps land, drag speed 1:1)**, see the touch entries
   above and ROADBLOCKS #14.
   **Display DC5/DC6: CLOSED 2026-10-06, not supported on Lakefield** (was a author reminder). DC
   states are off by default on 0x9840 (i915 patch `enable_dc` -1 → 0; DC9 for suspend stays on).
   Research (ROADBLOCKS #5): the LKF PRM (vol12) documents only DC*co ("display clock off", screen
   on, DMC turns CDCLK/DSI PLLs/DBUF off between frames) and DC9 — no DC5/DC6 sequences (a
   cross-reference points to a missing section); PG1 holds pipe A + transcoder DSI. The Ice Lake
   DMC blob we load saves/restores registers LKF lacks (0x67400 DSS_CTL1, the whole eDP transcoder,
   ICL DSC PPS, 0x64834) → half-done restores and freezes. Windows' X1 Fold driver
   (`n2pdr16w.exe`, igdkmdn64.sys) embeds a separate LKF DMC (v1.2, DC*co only, no DC5/DC6
   code; it passes i915's parse checks). DC*co needs a DSI **command-mode** panel with TE; this panel is **video
   mode** (VBT block 52 entry 0: `is_cmd_mode` 0, video_transfer_mode 2 = non-burst sync events),
   so there is nothing left to gain: enable_dc=0 + DC9 = what Windows does here.
5. Battery: done (boot + s2idle verified). The s2idle SDOS/"No response from firmware" noise is
   not just noise: journal timestamps show each LPS0 `_DSM` (fn 3 on entry, fn 4 on exit) waits
   out eclite's 2 s timeout (`wait_event_interruptible_timeout(.., 2*HZ)`) against the D0i3 ISH →
   **~2 s added on suspend entry and ~2 s on exit**. Fix: eclite
   `.suspend/.resume` set a `suspended` flag (before the S0 early return); while set, the opregion
   handler fails fast with a real `acpi_status`. Same patch: map errnos to `AE_*` (raw errnos are an
   upstream bug), cancel `event_work` before `acpi_dev_put` on remove. Verify with
   `rtcwake -m freeze -s 15` before/after.
   **Brief wake after folding (diagnosed 2026-10-25, not fixed):** since 2026-10-06, 5-6 of 17 first
   suspends after a lid close resumed within 10 s (re-suspends: 1 of 36), then logind re-suspended
   after `HoldoffTimeoutSec` (30 s); predates the new keyboard. Wake IRQ = ISH (`/sys/power/pm_wakeup_irq` 26). Dyndbg (`module
   intel_ishtp_eclite +pt`, `module lkf_fold_dock +pt`) on one fold: 0x2B dock, 0x26 lid, then EC-Lite
   event **0x15 every 2-6 s** (also 0x0F, no _DSM case), first thing processed on the wake. 0x15 =
   `Notify(BTY1, 0x86)` only (DPTF battery participant INT3532, inert on Linux); it keeps coming while
   open. The re-suspend held (86 s, earlier 70 min). `\_SB.PEPD._DSM` fn 3 (display off) writes
   `ECLT.PLON`=1 (0x15B) + `HLCL`=0xA0 (0x14E) (fn 4: 0 / 0x80); on Linux both fail (`AE_ERROR`, ISH
   already suspended). **Ruled out as the cause (2026-10-25):** local test module
   `ish-lkf/lps0-probe/` + `sudo bash ish-lkf/test-lps0-display.sh` (60 s phases, log
   `test-logs/lps0-display-20261025-170528.log`) sent fn 3 while awake: 0x15 kept coming (A idle 1,
   B display-off 2, C after 9). 0x15 always lands on a 2 s firmware tick and follows load changes
   (bursts while the user types, silence when idle) = battery power-delta telemetry. fn 3/4 did
   reach the ISH (`[ish_wr] off : 15b` / `14e` at load and unload). Wake chain: after lid close
   0x15 comes as a continuous 2 s stream for >= 8 s, thinning to 10-14 s gaps by ~40 s; the first
   suspend lands inside it, the 30 s holdoff happens to outlast it. Linux can't drop it: any
   interrupt from the armed ISH IRQ fully resumes s2idle, and the IRQ must stay armed (lid).
   Filtering would need ishtp/eclite processing in the noirq phase (large). Mitigation (a trade,
   not applied): `HoldoffTimeoutSec` >= 10-15 s (5 s could re-suspend into the burst and bounce;
   each bounce = BT firmware redownload + its post-resume flakiness) or a sleep hook with backoff.
   Tables: `iasl` from the acpica package (unpacked), DSDT/SSDTs copied via pkexec.
5c. **s2idle power (2026-11-01): S0ix blocker FOUND = LPSS `00:1e.3` (98ab, SPI1), ROADBLOCKS #18.**
   Package PC10 100% in s2idle (RAPL package ~0.02 W) but battery ~0.24-0.29 W (600 s run: 40 mWh,
   gauge steps 10 mWh; 2.4 h suspend from UPower history). `intel_pmc_core` has no Lakefield
   (model 0x8A) → no blocker list, `total_hw_sleep` always 0; the LPIT SLP_S0 counter (MMIO
   0xfe001098, 32768 Hz, `low_power_idle_system_residency_us`) WORKS: `pm-lkf/test-s0ix-blockers.sh`
   (local, sudo, setpci D3hot per phase before rtcwake, reboots at the end) 60 s phases: baseline /
   thermal 00:04.0 / SRAM 00:14.2 / MEI 00:16.0 → 0; **lpss 00:1e.3 → 60.2 s of 59.9 s**. Phase
   `all` showed only 0.32 s: cycle 1 was an ISH wake (IRQ 26) after ~0.3 s, the kernel powers
   driverless functions back to D0 on every resume (pci_pm_default_resume_early), so the 56 s
   cycle ran with 1e.3 in D0 again → any workaround must act before EVERY suspend (rtcwake and
   direct /sys/power/state writes skip system-sleep hooks). Driverless functions stay D0 through
   suspend (`pci_pm_suspend_noirq`: `!pm` → save state only). `intel-lpss-pci` (v7.2.8) has LKF
   98a8/98a9 `bxt_uart_info`, 98aa `bxt_spi_info`, ICL 34ab `cnl_spi_info`, no 98ab → fix = add
   `{ PCI_VDEVICE(INTEL, 0x98ab), (kernel_ulong_t)&bxt_spi_info }` (one-line upstream candidate);
   `\_SB.PCI0.SPI1` has no ACPI children (SPI0 only `FPNT` with _STA 0), so binding is harmless.
   `intel_lpss_pci` is in the opt-in BT initramfs (`lkf-bluetooth` hook) → an override module
   needs the UKI rebuilt. psys is useless here (sleeping psys ~30 mW; the 60 s phases are
   dominated by ~3 s of entry/exit). NVMe goes to D3 (reset on every resume), not a suspect.
   **Measured with 1e.3 forced to D3hot** (`sudo LKF_D3=0000:00:1e.3 pm-lkf/test-s2idle-residency.sh
   1800`, battery, one uninterrupted 1799 s suspend): SLP_S0 1737.7 s = 96.6%, RAPL package
   0.019 → 0.002 W, psys sleeping ~30 → ~0 mW (12.4 J incl. entry/exit), battery 90 mWh/1802 s =
   0.18 W (vs 0.24 W ±0.05 before) → SoC saving ~30-60 mW; ~0.18 W stays outside psys scope
   (board: Wi-Fi, ISH sensors, panel rail, DRAM self-refresh). Ruled out: the WWAN modem
   (`03:00.0` behind RP07: its ACPI power resource `PXP_` is off in suspend = real D3cold) and the
   digitizer (ithc suspend disables it and holds it in reset, `CONTROL_NRESET` 0; THC → D3).
   **Fix DEPLOYED 2026-11-01 (`lpss-lkf/autobuild/setup.sh`, boot 17:30):** 1e.3 bound to
   `intel-lpss` (spi1 + idma64), runtime D3hot. First 1799 s battery suspend after that boot:
   PC10 101%, package 0.002 W, psys 0.007 W = identical to the forced-D3 run (S0ix-state SoC);
   battery 160 mWh = 0.32 W, but the battery had just been charged (gauge relaxation after a
   charge reads high; don't compare). **LPIT counter quirk:** it survives warm reboots and
   went 1798.209 → 1798.100 s across that suspend; all readings fit "the first S0ix entry after a
   reboot restarts it from 0, later entries add" (blockers test boot: lpss 0 → 60.2, all +0.32;
   next boot's first suspend 60.5 → 1798.2 = ~1798.2 of 1798.9 s, not +1737.7; this boot
   1798.10 of 1798.92 s) → both 30 min runs ≈ 99.95% SLP_S0 (the forced run's "96.6%" was
   computed as a delta). Confirmed: within one boot later suspends add (1798.1 → 1858.3 s after the
   two 30 s trace suspends).
   **Other sinks (2026-11-01, `pm-lkf/trace-suspend-power.sh`: dyndbg acpi power.c/device_pm.c/pci
   over one rtcwake cycle + NVMe read check):** in s2idle `RP08.PXP_` (Wi-Fi) and `RP07.PXP_` (modem)
   turn OFF; LPSS, xHCI, HDAS, i915 → D3hot. **NVMe keeps power:** `RP05.PXP_` "still in use", root
   port 00:1c.2 stays D0 because SSDT4 `\_SB.PCI0.RP05` has `Name (_S0W, Zero)` (RP07/RP08: 3).
   For S0, `acpi_dev_pm_get_state()` applies _S0W whenever _PRW exists (`wakeup =
   adev->wakeup.flags.valid`), NOT the sysfs power/wakeup flag, so `echo disabled >
   …/0000:00:1c.2/power/wakeup` changes nothing (tested). Only an ACPI table override (SSDT patch in
   the initramfs) could change it: rootfs on that SSD, gain maybe 5-20 mW → not pursued. The
   modem is runtime-resumed (PXP_ on) at each suspend entry and resume (ms, harmless). ISH sensors:
   hid-sensor drivers (accel_3d, custom-intel-hinge) use `hid_sensor_pm_ops` → sensors powered
   off at suspend; the ISH itself must stay up (lid wake). Digitizer held in reset, BT chip off.
   What's left (~0.2 W, if the gauge is right) = panel rails, DRAM self-refresh, PMIC/VRs, ISH
   firmware: not reachable from Linux. UPower % lags after a long rest (falls ~5-6% in the first
   ~20 min after a long suspend, then 1%/15-18 min).
   **Longer suspends (November 2026, lkf-suspend-log, 6-17.5 h each, S0ix ~100%):** keyboard outside
   the fold 0.30 W (2 runs); folded inside 0.77 W (2 runs, switched on) and 0.61 W (1 run, switched
   off, though it may not have been off throughout). Not near a 50% battery cut-off and with the
   keyboard already full, so not simply a refill; a constantly running inductive transmitter is the
   lead. Standby is thus ~0.6%/h, ~15%/day; the 0.18/0.24 W figures were 30/10 min runs (a few
   gauge steps), so a battery saving from the SPI1 fix is unproven (RAPL package 19 → 2 mW stands).
   The LPIT counter wraps at 32 bits (131072 s).
   **Keyboard-charger investigation (2026-11-04):** awake A/B, folded shut with suspend inhibited
   (`pm-lkf/test-fold-power.sh`, local, medians over 90 s, keyboard at 100%): none 1.65 W, inside + off 2.76 W,
   inside + on 2.74 W, none again 1.62 W. So inside adds ~1.1 W awake, and the switch makes no difference there.
   Asleep it adds only 0.3-0.5 W, so something already reduces it in suspend. Not separated: dock state also
   selects the half-screen mode, so part of the awake 1.1 W could be display, not charger.
   LPS0 lead tested and closed for the awake case: on Linux `\_SB.PEPD._DSM` fn 3/4 (`PLON`, `HLCL`) never reach
   the ISH in a real suspend (`AE_ERROR` from eclite's `suspended` flag, journal at each resume). `sudo
   pm-lkf/test-fold-lps0.sh inside|outside` (local; `lkf_lps0_probe max_s=0` with the lid shut, 60 s medians)
   sent them while awake, and `[ish_wr] off : 15b` / `14e` are in the journal for both runs: inside 2.814 → fn 3
   2.792 → fn 4 2.782 W; outside 1.638 → 1.614 → 1.637 W. Same 0.02 W both ways against the 1.1 W wanted, so
   fn 3 doesn't turn the load off while awake; an eclite change to send it before suspend isn't justified on this
   evidence. Not tested: fn 3 sent before a real suspend (load the probe, suspend, rmmod), in case the firmware only
   acts on it while asleep. Other dead ends: `WLCT` = WLAN PCIe link control, `WLC3` has no consumer, `WPCN` =
   SuperIO, `\_SB.PCI0.NFC` `_STA` 0; no ACPI field is named for a charger. Web search: nothing beyond Lenovo's guide.
   Windows packages (20RK/20RL catalog, 33 packages, 2026-11-04; unpacked with innoextract, not run): no charger
   references in the readmes, the dock driver VHIDDock.sys (LEN009E), Mode Switcher (dock state + touch only), eclite,
   ISH, power (LEN026A), thermal or DPR packages. No package installs a charger driver. The ISH firmware image
   (N2PHT33W.bin, 225 KB) is encrypted or compressed (entropy 7.99), so it can't be searched. LEN009F `\_SB.MSKN` is 5G-only.
   **Lead: BIOS 1.36 (N2PET64W; installed 1.35) has the strings "Wireless Charge" (ids 260/261, en-US, end of the
   table in the LZMA volume at FL1 0x2b03c8, right after "OLED Compensation Start" 258/259).** No question in that
   module references them (any-alignment search of the whole module: only x86 code and PE header bytes), so it's probably an
   orphaned string, not a setting. The valid-looking questions with ids 260/261 at 0x39fd43 belong to another module, whose table
   says "Antenna A/B Current Set" (Wi-Fi SAR). The installed BIOS's WMI list (`/sys/class/firmware-attributes/thinklmi/attributes/`,
   47 items) has no charger item, but no OLED Compensation either, so that list isn't exhaustive. Still to check by eye:
   ThinkPad Setup (F1), Config (the OLED question is grouped with the display items). Still open, zero-code: repeat the
   no-keyboard / inside rounds with the battery below 50% (Lenovo: charges only above 50%); if the +1.1 W vanishes it is
   the charger and the ISH firmware gates it. Practical answer for now: store the keyboard outside the fold.
5b. **Driver-build failure on a kernel update (later, discussed 2026-10-19).** An old kernel's
   i915.ko can't load into a new kernel (vermagic/modversions), so "fall back to the previous
   driver" means keeping the previous kernel. (a) Quick: failure notifications point to the Limine
   Snapshots entry (pre-update snapper snapshot = old kernel + old patched i915). (b) Real fix:
   PreTransaction hook on linux-omarchy with `AbortOnFail` that builds for the incoming kernel
   against `linux-omarchy-headers` unpacked from pacman's cache (find the incoming version; hooks
   only get package names), keeps the module for the post hook; failure aborts the update.
   A login notice for boot-queued builds was built and then dropped (author: with synchronous pacman
   builds a reboot mid-build is a corner case; reverted 2026-10-19).
6. **Interactive TUI installer (todo, planned)**, so other X1 Fold Gen 1 owners can
   pick what to install on top of a fresh Omarchy install. Probably a top-level `install` script
   using `gum` (2.0.0 is installed, part of Omarchy) that wraps the existing per-component
   scripts, not a replacement for them. Wants:
   - Preflight: refuse unless DMI/PCI match (GPU `8086:9840`, subsystem `17aa:22c6`); show the
     kernel version, which components are already installed (`--check`-style), snapshot/overlay
     boot (refuse, like `i915-lkf/install.sh`).
   - Component menu with dependencies enforced: i915 (base for everything graphical; panel
     orientation, half mode) → GPU rendering (`lkf-mesa-pciid.service` + uwsm env) → VA-API
     (media-lkf) → webcam relay (cam-lkf, needs VA-API + Vulkan). Independent: Bluetooth
     (+ opt-in LUKS-prompt keyboard `--initramfs`, warn about LTK/IRK on the ESP), battery
     (ish-lkf), fold dock + rotation (fold-lkf, half mode needs the i915 patch), audio (DSP mode
     vs `--legacy`). Show build time per item (media ~25 min, i915 ~4, others ≤1).
   - Steps done BY HAND today that it must automate (idempotently, with backups): enable
     `lkf-mesa-pciid.service`; `~/.config/uwsm/env` (comment the software-rendering exports, add
     `LIBVA_DRIVERS_PATH`); `~/.config/hypr/monitors.lua` (`transform=2` + pcall/dofile of
     `fold-dock.lua`; use the `omarchy` skill); `~/.config/mpv/mpv.conf` `hwdec=vaapi`.
   - Uninstall/modify mode (every setup.sh has `--remove`), a summary of what needs a reboot
     (i915, audio), the display-only revert and the `module_blacklist=i915` recovery hint, a log
     file. Runs as the user, sudo inside (like the setup.sh scripts).
   - Docs: a short README for newcomers. `README.md` exists since 2026-10-06 but only covers
     kernel updates (moved out of ROADBLOCKS.md); extend it with install/uninstall and recovery.
   - Preflight must read PCI config space (with the shim, lspci/sysfs say 8a52).
7. **Findings from the October 2026 code review** (the fixes themselves are in the patches):
   - i915: Lakefield's power wells = ICL minus PW2 (PW3 takes PW2's domains) and `TRANS_PSR_IMR`/IIR
     on 0x9840 removed the PW2/fuse WARNs (42 → 0) and the 0x64834 one. 0x6f400 =
     `TRANS_DDI_FUNC_CTL(TRANSCODER_EDP)`: LKF has no eDP transcoder; the clean fix is its own
     display descriptor without it (not done). GETPARAM CHIPSET_ID returns 0x8a52, so the STOCK
     iHD driver decodes bit-exact and `media-lkf` is retired (its setup.sh refuses to install
     unless `LKF_MEDIA_FORCE=1`).
   - Bluetooth after resume: the first 6M firmware download fails ~30% of the time when it starts
     too early (delay 1000 ms: 10/40 failed, 2000: 7/20, 3000 and 4000: 0/20). 4M, or powering the
     chip off in suspend, didn't help; a runtime power cycle always recovers it. After s2idle the
     chip never sends a boot notification on power-on.
   - Touch: a PCI DMA-alias quirk can't replace the requester-ID fix (same-bus aliases only). The
     upstream shape would be a device table in `set_msi_sid()` (linux-surface has prior art).
   - i915 autobuild: rc kernels (Omarchy builds rcN as base tag + stable-review patch) are refused
     → stock i915. Omarchy carries its own i915 patches and its 7.2.5 headers differ from
     gregkh's in 66 `include/` files.
   - Upstream candidates: `98ab` in intel-lpss-pci, eclite + the ISH PCI id, the media-driver id,
     the CSE-rejected avs firmware and 32-bit DMIC freeze (avs maintainer), feedback on bluez PR #821.
