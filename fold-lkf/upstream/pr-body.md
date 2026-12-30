Quickshell's `ShellScreen` signals `x`, `y`, `width` and `height` through one `geometryChanged`, so `ScreenMoveRemap`'s `onXChanged`/`onYChanged` fire on every geometry change. A rotation, mode change or scale change of a monitor that stays at the same layout position therefore unmaps and remaps the bar and background: they flash about 250 ms after the change, and the bar rebuilds its widgets. With the auto-rotation PRs (13531, 7493) that would happen on every turn.

The remap is only needed when the monitor moves in the layout (2daeaa7: Hyprland's layout pass moves the monitor without re-placing its layer surfaces). Transform, mode and scale changes go through Hyprland's monitor-rule path, which re-arranges that monitor's layers itself. So the guard now remembers the origin and only remaps when it actually changes, as its comment already describes. The settle timer and the pulse are unchanged.

## Testing

- Hyprland 0.56.2, Quickshell 0.3.1, ThinkPad X1 Fold Gen 1 (single display, auto-rotation).
- Socket2 `closelayer`/`openlayer` count for `omarchy-bar` and `omarchy-background`:
  - rotation 90° and back: before 2 remaps each, after 0;
  - scale 1.33 → 2 → 1.33: after 0, layers resized correctly by Hyprland (1536 → 1024 wide and back, origin 0,0);
  - mode change 1536x2048 ↔ 1536x1000: after 0.
- Monitor moves still remap once: a headless output pinned at `0x0` pushed the auto-placed panel to x=1280 and, when removed, back to 0. One remap per move with both the old and the new guard; bar and background ended at the new origin.
- Verified in the running UI: no flash on rotation; the bar is not drawn over a fullscreen window after a rotation.
- `test/shell.d/screen-move-remap-test.sh` (new; fails on the old file), `bar-test.sh`, `bar-notch-test.sh`: pass. `qmllint` clean.

Repro on any Hyprland machine (watch the bar):

```
socat -U - UNIX-CONNECT:$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket2.sock | grep -E 'layer>>omarchy-(bar|background)'
hyprctl eval 'hl.monitor({output="eDP-1", mode="preferred", position="auto", scale=1, transform=1})'
hyprctl eval 'hl.monitor({output="eDP-1", mode="preferred", position="auto", scale=1, transform=0})'
```

🤖 Generated with [Claude Code](https://claude.com/claude-code)
