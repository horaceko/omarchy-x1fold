# Upstreaming: bar and wallpaper flash after a rotation (Omarchy `ScreenMoveRemap.qml`)

Status 2026-10-16: PR https://github.com/omacom/omarchy/pull/15615 OPEN (live; Greptile review
addressed by the runtime test in `0002-*.patch`, checks green). Local fix since 2026-10-14:
`fold-lkf/omarchy-shell-remap.patch` (ROADBLOCKS #11).

Upstream: https://github.com/omacom/omarchy (renamed from basecamp/omarchy), default branch
`quattro`, file `shell/Ui/ScreenMoveRemap.qml`. Versions here: omarchy 4.0.4-1, Quickshell 0.3.1,
Hyprland 0.56.2, Qt 6.11.2. Upstream HEAD checked: `51bfd1d` (2026-10-16); the file there is
byte-identical to 4.0.4's.

## 1. The issue

On every rotation (monitor transform change), the picture turns at once, then about 0.25 s later
the bar and the wallpaper vanish for a moment and come back. The same happens on a mode change
(our keyboard-dock 1536x1000 switch) and on a scale change. Nothing about it is Fold-specific: any
Hyprland machine shows it on `transform`, `mode` or `scale` changes of a monitor that stays at
the same layout position. That matters to upstream now, because two open PRs add auto-rotation
for convertibles (#13531 ThinkPad X12, #7493 Framework 12 / IdeaPad 2-in-1): every user of
either would see the flash on each turn.

Measured with the unpatched shell (90° turn and back, Hyprland socket2): two `closelayer` +
`openlayer` pairs each for `omarchy-bar` and `omarchy-background`, one per change. A second cost
is described in open PR #14997: while the bar window is unmapped its module Repeater gets an
empty model (`Bar.qml`: `values: moduleListRoot.visible && … ? listRows : []`), so every widget is
destroyed and rebuilt and open panels close.

## 2. Diagnosis

`ScreenMoveRemap.qml` connects to the screen's `onXChanged` / `onYChanged` and, 200 ms after the
last one, pulses `remapping` for 50 ms; the bar and background fold that into `visible`, so the
layer surface is unmapped and mapped again.

Quickshell's `ShellScreen` has no separate x/y signals: `x`, `y`, `width` and `height` all use
`NOTIFY geometryChanged` (quickshell 0.3.1 `src/core/qmlscreen.hpp:36-39`), forwarded straight
from `QScreen::geometryChanged` (`qmlscreen.cpp:16`). A rotation swaps width and height, so Qt
emits `geometryChanged`, and QML runs both `onXChanged` and `onYChanged` even though x and y are
still 0,0 (logged with a small Quickshell test shell: x, y, w, h handlers all fire on a turn,
origin unchanged). The handler restarts the settle timer unconditionally, so every geometry
change becomes a remap.

Details that make a value comparison safe:
- Qt emits `geometryChanged` once per `wl_output.done`, after storing the new rectangle and only
  if it differs (qtbase 6.11 `qguiapplication.cpp:3387-3409`, `qscreen.cpp:833-867`; QtWayland
  caches output events until `done`, `qwaylandscreen.cpp:279-411`). The getters read the live
  geometry (`qmlscreen.cpp:63-79`), so `screen.x` in the handler is already the new value.
- The properties are `int` (QRect), so `===` is exact; no fractional-scale issue.
- The `ShellScreen` object survives geometry, mode and transform changes. It is replaced only
  when the output itself is recreated; `window.screen` then changes, so the remembered origin
  must be re-seeded on `screenChanged` (the original code doesn't remap on a retarget either).

## 3. Why the remap exists

Single commit `2daeaa7078db0c004ab7b778e9f25d8b30615cba` (David Heinemeier Hansson, 2026-08-05,
pushed directly, no PR or issue): "Hyprland leaves an already-mapped layer surface at its old
global position when its monitor moves within the layout: undocking disables the internal panel,
the external monitor shifts to x=0, and the bar and background keep rendering at the old offset
until unmapped and remapped. Watch each screen's origin and briefly unmap the window when it
moves…". (The wording is odd for a plain undock, where the *external* monitor goes away and
the internal panel shifts to x=0 if it sat to its right; "internal panel disabled, external
shifts to x=0" matches Omarchy's clamshell mode, lid closed while docked,
`omarchy-hyprland-monitor-clamshell`. Inference; either way the surviving monitor's origin
changes, so the fix still remaps.) Rotation, mode and scale changes are not mentioned. PR #14997 lists the situations it
is meant for: undocking shifts the external monitor, a scale change moves the monitor *beside*
it, a display is switched on or off. All of them change x or y of the screen being watched.

Hyprland side (0.56.2 source): layer boxes are global (`Renderer.cpp:2588, 2662-2669`).
`CMonitor::moveTo` (`Monitor.cpp:1719-1738`), used by the layout pass for monitors that only
shift, moves floating windows but not layer surfaces, and nothing listening to the layout change
calls `arrangeLayersForMonitor`. A transform, mode or scale change instead goes through the
monitor-rule path, which re-arranges that monitor's layers itself (`MonitorRuleManager.cpp:
157-201`) and sends a configure when the size changes. So the remap is a workaround for the
*move* case only (from the source; our headless reshuffle in §5 did NOT confirm it: the
unguarded layer was re-placed correctly there), and the extra remaps on same-origin changes were never needed. No Hyprland issue
for the move case was found; a natural Hyprland fix would be `arrangeLayersForMonitor` in
`moveTo` or the arrange pass (worth reporting there separately).

## 4. The change

Remember the last origin seen; in the x/y handlers, return when `screen.x`/`screen.y` equal it,
otherwise store it and restart the settle timer. Seed it on `Component.onCompleted` and on
`screenChanged`. The settle timer and pulse are unchanged, so real moves behave exactly as
before. The upstream patch (`0001-*.patch`, + `test/shell.d/screen-move-remap-test.sh`, which
fails on the original file and passes on the patched one; `bar-test.sh`, `bar-notch-test.sh` and
qmllint clean) is the same logic as our installed `omarchy-shell-remap.patch` in a tidier form
(`int` properties, `syncOrigin()`/`originMoved()`); all measurements below used the installed
one. This is what the file's own comment already says it does ("Watch the screen's origin and
pulse `remapping` when it moves"); the code just didn't, because of the shared signal.

## 5. Regression analysis

Both users (`plugins/bar/Bar.qml`, `plugins/background/Background.qml`) create one window + guard
per screen through `Variants { model: Quickshell.screens }`; a new screen gets a new delegate
(seeded by `onCompleted`), a removed one loses its delegate.

| Scenario | Before | After | Regression? |
|---|---|---|---|
| Rotation, origin kept | remap | none (measured) | no: the fix; Hyprland re-arranges layers itself |
| Mode change, origin kept | remap | none (measured, 1536x1000 ↔ 1536x2048) | no |
| Scale change, origin kept | remap | none (measured, 1.33 → 2 → 1.33; Hyprland resized bar 1536→1024 wide and back, at 0,0) | no |
| Undock: other monitor removed, this one shifts to x=0 | remap | remap (measured, see below) | no |
| Monitor added on the left, this one shifts right | remap | remap (measured) | no |
| Monitor added on the right, this origin unchanged | none / remap if a signal fires | none | no |
| Scale/mode change of A moves auto-placed B | A and B remap | only B remaps | no: A didn't move |
| Only y changes | remap | remap | no |
| x moves and returns within 200 ms | one remap | one remap | no |
| Window's screen null at creation, then set | no remap | no remap (seeded) | no |
| Output recreated (new screen object) | no remap | no remap (re-seeded) | no |
| Both x and y change in one signal | one remap | one remap (second handler returns early, timer already restarted) | no |

Only theoretical risk: a Hyprland path that misplaces a layer surface after a change that keeps
the origin, which the old code hid by accident. Not seen for transform, mode or scale (above);
the 0.56.2 source re-arranges layers on all three.

### Test evidence (this machine, 2026-10-14 and 2026-10-16)
- Rotation, unpatched shell: 2 remaps of bar + background per turn-and-back. Patched: 0.
  Verified by eye by the user (flash gone) and a fullscreen-mpv check (no bar over fullscreen
  after a turn and a mode switch).
- Side-by-side test shell (`qs3/shell.qml`): three 1-px layer surfaces per screen, with no
  guard, the original guard and the fixed guard (both byte-identical copies of the shipped and
  patched files), run next to the real (patched) Omarchy shell.
  - Turn 90° and back: original 2 remaps, fixed 0.
  - Undock-style reshuffle: `hyprctl output create headless LKFTEST`, pinned at `0x0`, pushes the
    auto-placed DSI-1 from 0 to 1280; `hyprctl output remove LKFTEST` lets the layout pass move
    it back to 0 (the `moveTo` path, no rule change for DSI-1). Each move: original guard 1
    remap, fixed guard 1 remap, Omarchy's patched bar + background 1 remap each; all ended at the
    right origin.
  - Scale 1.33 → 2 → 1.33 with the patched shell: no layer events, layers correctly sized.
- Caveat: in that headless reshuffle the **unguarded** layer was also reported at the right
  position (`hyprctl layers`), so this path did not reproduce the stale-layer bug itself. The
  original report came from real hardware undocking (internal panel disabled), which we can't
  reproduce on a single-display machine; the fix keeps the remap for that case anyway, since the
  origin changes there too.

## 6. Expected pushback

- Closed issue #11306 (duplicate of #10030) proposed the *opposite*: also remap on width, height,
  scale and transform changes, believing the bar's input region goes stale after a geometry
  change. Unproven; #10030 points at duplicate `IpcHandler` registrations. Answer with the scale
  and rotation measurements (layer geometry correct, no remap needed) and the Hyprland rule path.
- #14997 (open) touches neighbouring code in `Bar.qml` (keep widgets alive during a remap). The two
  changes are complementary: theirs makes a needed remap cheaper, ours removes unneeded ones.
- AGENTS.md: atomic commit, succinct message, shell tests in `test/shell.d/*-test.sh`, visual
  changes verified in the running UI. No CONTRIBUTING file; outside PRs are merged (e.g. #8827),
  usually with a "## Testing" section. Issues are for verified bugs (bug template); a PR alone is
  fine.

## 7. Draft PR

Title: `Only remap bar and background when the screen origin moves`

> Quickshell's `ShellScreen` signals `x`/`y`/`width`/`height` through one `geometryChanged`, so
> `ScreenMoveRemap`'s `onXChanged`/`onYChanged` fire on every geometry change. A rotation, mode
> change or scale change of a monitor that stays at the same position therefore unmaps and remaps
> the bar and background: they flash ~250 ms after the change, and the bar rebuilds its widgets.
> With the auto-rotation PRs (#13531, #7493) that happens on every turn.
>
> The remap is only needed when the monitor moves in the layout (2daeaa7: Hyprland's layout
> pass moves the monitor without re-placing its layer surfaces). Transform, mode and scale
> changes go through Hyprland's monitor-rule path, which re-arranges the layers itself. So the
> guard now remembers the origin and only remaps when it actually changes, as its comment already
> describes.
>
> ## Testing
> - Hyprland 0.56.2, Quickshell 0.3.1, ThinkPad X1 Fold (single display, auto-rotation).
> - Socket2 `closelayer`/`openlayer` count for `omarchy-bar`/`omarchy-background`:
>   rotation 90° and back: before 2 remaps each, after 0; scale 1.33 → 2 → 1.33: after 0, layers
>   resized correctly; mode change: after 0.
> - Monitor moves still remap once: a headless output pinned at `0x0` pushed the auto-placed panel
>   to x=1280 and, when removed, back to 0; one remap per move with both the old and the new guard,
>   bar and background at the new origin.
> - Verified in the running UI: no flash on rotation; bar not drawn over a fullscreen window after
>   a rotation.
> - `test/shell.d/screen-move-remap-test.sh` (new), `bar-test.sh`: pass.
>
> Repro on any Hyprland machine (watch the bar):
> `hyprctl eval 'hl.monitor({output="eDP-1", mode="preferred", position="auto", scale=1, transform=1})'`
> and back with `transform=0`; count events with
> `socat -U - UNIX-CONNECT:$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket2.sock | grep -E 'layer>>omarchy-(bar|background)'`.

## 8. Before posting

1. Review `0001-*.patch` (and its test); rebase onto current `quattro` if it moved.
2. Optional, makes the PR stronger: run the repro on a second, non-Fold Hyprland machine; and if a
   dock + external monitor is at hand, a real undock with the patched shell (bar lands at x=0).
3. Fork, push the branch, open the PR against `quattro`. Separately, consider a Hyprland issue
   for `moveTo` not re-arranging layer surfaces (then the guard could go entirely).
4. Once merged and released, drop `fold-lkf/omarchy-shell-remap.patch`, the helper and the
   `92-lkf-omarchy-shell.hook`.

Local test material (not in git): job tmp of 2026-10-16 (`qs3/`, `reshuffle2.sh`, `scaletest.sh`,
`evlog.py`) and of 2026-10-14 (`flashtest.sh`, `qsw/`, `qsfix/`, `fstest.sh`).
