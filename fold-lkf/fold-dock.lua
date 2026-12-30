-- ThinkPad X1 Fold: show the desktop on the top half of the internal panel only while the
-- keyboard lies on the lower half. Installed to /usr/local/share/lkf-fold/fold-dock.lua by
-- fold-lkf/autobuild/setup.sh.
--
-- Use from ~/.config/hypr/monitors.lua instead of calling hl.monitor() for the panel:
--   local ok, fold = pcall(dofile, "/usr/local/share/lkf-fold/fold-dock.lua")
--   if ok then fold.monitor(spec) else hl.monitor(spec) end
--
-- The dock state comes from the lkf_fold_dock kernel module (sysfs LEN009E:00/docked:
-- 1/0/-1). While docked the panel runs the 1536x1032 mode that the patched i915 offers:
-- i915 puts that picture on the visible half and leaves the covered half black, so the
-- desktop (and the cursor) simply ends at the fold.
--
-- It also turns the picture with the device: lkf-rotate (a user service listening to
-- iio-sensor-proxy) writes the accelerometer orientation to $XDG_RUNTIME_DIR/lkf-orientation
-- and calls lkf_fold.poll(). The rotation adds to the spec's transform (2: the panel is
-- mounted upside down; "normal" is the laptop pose). While docked it stays at "normal".

local M = {}

local PANEL = "DSI-1"
local DOCKED = "/sys/bus/platform/devices/LEN009E:00/docked"
local PANEL_W, PANEL_H = 1536, 2048
local HALF_H = 1032 -- the i915 patch's LKF_HALF_VDISPLAY
local POLL_MS = 1000
-- The module also reports the dock as an input switch (SW_TABLET_MODE, 1 = docked). With the
-- bindings below registered the poll is only a fallback and the orientation/initial-state check.
local SWITCH = "Lenovo X1 Fold keyboard dock"
local SLOW_POLL_MS = 5000
local ORIENTATION = (os.getenv("XDG_RUNTIME_DIR") or "/run/user/1000") .. "/lkf-orientation"
-- Quarter turns (Hyprland transform steps, counter-clockwise) per iio-sensor-proxy
-- orientation. "left-up": the device is turned clockwise, so the picture turns back.
local QUARTERS = { normal = 0, ["left-up"] = 1, ["bottom-up"] = 2, ["right-up"] = 3 }
-- Touchscreen and pen (x1fold/touch-lkf): Hyprland never applies the monitor transform to
-- input, so set the input transform for each monitor transform. The digitizer is mounted
-- the other way round than the panel (its axes are upright in the laptop pose, where the
-- monitor needs transform 2): input = monitor + 180 degrees.
local INPUT_TRANSFORM = { [0] = 2, [1] = 3, [2] = 0, [3] = 1 }
-- Pen digitizer size in mm (hyprctl devices), panel orientation (portrait).
local PEN_W, PEN_H = 202.75, 270.34

local function docked()
  local f = io.open(DOCKED)
  if not f then
    return false
  end
  local s = f:read("l")
  f:close()
  return s == "1"
end

local function rotation()
  local f = io.open(ORIENTATION)
  if not f then
    return 0
  end
  local s = f:read("l")
  f:close()
  return QUARTERS[s] or 0
end

-- The half mode (as a mode string) if this i915 offers it: exactly 1536x1032 (the i915
-- patch's LKF_HALF_VDISPLAY), else any full-width mode shorter than the panel. Without it Hyprland would make a custom mode, which a stock i915 centers.
local function half_mode()
  local mon = hl.get_monitor(PANEL)
  local half, exact = nil, nil
  for _, m in pairs(mon and mon.available_modes or {}) do
    if type(m) == "table" and m.width == PANEL_W then
      if m.height == HALF_H then
        exact = m
      elseif m.height < PANEL_H then
        half = m
      end
    end
  end
  half = exact or half
  if not half then
    return nil
  end
  return string.format("%dx%d@%.3f", half.width, half.height, half.refresh_rate)
end

-- The panel mode and transform wanted now: the half mode while docked, else the spec's own
-- mode. While Hyprland first loads its config the panel isn't registered yet (no modes), so
-- this starts as the spec's mode and turns into the half mode once the panel shows up.
-- Docked means the laptop pose, so the transform is the spec's; otherwise the device
-- rotation is added to it.
local function wanted()
  local base = M.spec.transform or 0
  if docked() then
    return half_mode() or M.spec.mode, base
  end
  return M.spec.mode, (base + rotation()) % 4
end

-- Point touch and pen at the panel the way it is shown now. Docked, the picture covers only
-- the top `rows` of the panel (laptop pose): the pen's active area is cut to that part.
-- Touch has no such option in Hyprland (only a transform), but docked the ithc driver scales
-- finger Y to the visible rows (touch-lkf, ithc.lkf_visible_rows, set by udev), so touch keeps
-- the monitor-derived transform and stays enabled.
local function set_input(transform, rows)
  local t = INPUT_TRANSFORM[transform] or transform
  -- The active area is in the frame after the transform (axes swapped for 90/270).
  local w, h = PEN_W, PEN_H
  if t % 2 == 1 then
    w, h = h, w
  end
  local area_h = rows and h * rows / PANEL_H or h
  hl.config({
    input = {
      touchdevice = { transform = t, output = PANEL, enabled = true },
      -- size 0 would keep the previous area, so undocked sets the full size
      tablet = { transform = t, output = PANEL, active_area_position = { 0, 0 }, active_area_size = { w, area_h } },
    },
  })
end

function M.apply()
  local spec = M.spec
  if not spec then
    return
  end
  local panel = {}
  for k, v in pairs(spec) do
    panel[k] = v
  end
  panel.output = PANEL
  panel.mode, panel.transform = wanted()
  M.mode, M.transform = panel.mode, panel.transform
  hl.monitor(panel)
  local rows = panel.mode and tonumber(string.match(panel.mode, "^%d+x(%d+)"))
  pcall(set_input, panel.transform, rows and rows < PANEL_H and rows or nil)
end

-- spec: the hl.monitor() spec normally used for the panel (output may be "" for all).
function M.monitor(spec)
  M.spec = spec
  hl.monitor(spec)
  M.apply()

  -- One poller per Lua state; stop one left over from an earlier load, if any.
  if lkf_fold_timer then
    lkf_fold_timer:set_enabled(false)
  end
  -- Switch events run the same logic at once (bindings are dropped on every config reload,
  -- so this registers them again). If the binding fails the poll stays at POLL_MS.
  local bound = pcall(function()
    local on_event = function()
      M.poll()
    end
    hl.bind("switch:on:" .. SWITCH, on_event, { locked = true })
    hl.bind("switch:off:" .. SWITCH, on_event, { locked = true })
  end)
  lkf_fold_timer = hl.timer(function()
    M.poll()
  end, { timeout = bound and SLOW_POLL_MS or POLL_MS, type = "repeat" })
end

-- Reapply if the dock state or the orientation changed. Runs on dock switch events and every
-- POLL_MS (SLOW_POLL_MS with the switch bound); lkf-rotate also calls it (hyprctl eval) so the picture turns without waiting for the next poll.
function M.poll()
  local mode, transform = wanted()
  if mode ~= M.mode or transform ~= M.transform then
    M.apply()
  end
end

lkf_fold = M
return M
