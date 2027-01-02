-- Unified monitor-topology, workspace-row, and 2D navigation facade + live Hyprland wiring.
-- Composes monitor_layout, workspace_row, monitors, and navigation behind a stable public API.

local util = require("hyprland.util")
local layout = require("hyprland.monitor_layout")
local workspace_row = require("hyprland.workspace_row")
local monitors = require("hyprland.monitors")
local navigation = require("hyprland.navigation")

local PARKED_WS = 999

-- Resolve the lid ACPI path once; subsequent reads use io.open with zero shell forks.
local lid_checked, lid_path = false, nil
local function acpi_lid_closed()
	if not lid_checked then
		lid_checked = true
		local p = io.popen("ls /proc/acpi/button/lid/*/state 2>/dev/null")
		if p ~= nil then
			lid_path = p:read("*l")
			p:close()
		end
	end
	if lid_path == nil then return false end
	local f = io.open(lid_path, "r")
	if f == nil then return false end
	local out = f:read("*a") or ""
	f:close()
	return out:find("closed", 1, true) ~= nil
end

local M = {}

-- Builds an isolated workspace-row + monitor-parking + navigation controller against an injected adapter:
--   env = { hl = <compositor>, machine = <machine>, lid_closed = fn, load_displays = fn }
function M.create(env)
	local ctx = {
		---@type HL.API
		api = env.hl,
		machine = env.machine or { monitors = {} },
		lid_closed = env.lid_closed or function() return false end,
		load_displays = env.load_displays or function() return {} end,
		PARKED_WS = PARKED_WS,
		parked = nil,
	}
	function ctx.is_live_monitor(m, include_parked)
		return layout.is_enabled_monitor(m) and (include_parked or m.name ~= ctx.parked)
	end

	local row = workspace_row.create(ctx)
	ctx.row = row
	local mon = monitors.create(ctx)
	local nav = navigation.create(ctx)

	local S = {
		PARKED_WS = PARKED_WS,
		is_parked = mon.is_parked, init_rules = mon.init_rules, disable = mon.disable,
		place = mon.place, wake = mon.wake, forget = mon.forget,
		snapshot = row.snapshot, compact = row.compact, on_workspace_move = row.on_workspace_move,
		restore_pulled = row.restore_pulled, adopt_orphans = row.adopt_orphans,
		focus = nav.focus, throw = nav.throw, step = nav.step, focus_nth = nav.focus_nth,
		send_nth = nav.send_nth, clamp_floating = nav.clamp_floating,
		toggle_floating = nav.toggle_floating, carry = nav.carry,
	}
	S.snapshot(true)
	return S
end

-- --- Live Hyprland wiring ----------------------------------------------------

local live = M.create({
	hl = hl,
	machine = util.machine,
	lid_closed = acpi_lid_closed,
	load_displays = function() return util.load_table("hypr/displays.lua") end,
})

live.init_rules()

local schedule_compact
local settling = 0
hl.on("monitor.added", function()
	live.place()
	schedule_compact()
	settling = settling + 1
	local mine = settling
	hl.timer(function() if mine == settling then live.place() end end, { timeout = 1000, type = "oneshot" })
end)

hl.on("monitor.removed", function()
	hl.timer(function() live.place(); live.adopt_orphans(); live.compact() end, { timeout = 100, type = "oneshot" })
	live.adopt_orphans()
	live.compact()
	live.snapshot(true)
end)

hl.on("hyprland.start", function() hl.timer(live.place, { timeout = 1500, type = "oneshot" }) end)
hl.bind("switch:on:Lid Switch", function() live.place(true) end, { locked = true })
hl.bind("switch:off:Lid Switch", function() live.wake(false, false) end, { locked = true })

-- Defer restore + compaction by one tick so Hyprland finishes CMonitor::onConnect first.
local compact_pending = false
schedule_compact = function()
	if compact_pending then return end
	compact_pending = true
	hl.timer(function()
		compact_pending = false
		if not live.restore_pulled() then live.compact() end
	end, { timeout = 1, type = "oneshot" })
end
hl.on("workspace.move_to_monitor", function(ws) live.on_workspace_move(ws); schedule_compact() end)
hl.on("workspace.removed", function() live.snapshot(); schedule_compact() end)
for _, ev in ipairs({ "workspace.active", "workspace.created", "workspace.special_active" }) do hl.on(ev, live.snapshot) end

hl.on("window.update_state", function(w, changes)
	if w ~= nil and changes ~= nil and changes.float and w.floating then
		live.clamp_floating(w, w.workspace and w.workspace.monitor)
	end
end)

-- While a window is dragged, the pointer resting at a monitor's left or right edge
-- (not one into another monitor) carries it along that monitor's workspaces.
local drag = { on = false, rested = 0, ticks = 0 }

local function monitor_at(x, y)
	for _, m in ipairs(hl.get_monitors()) do
		local mw, mh = util.logical_size(m)
		if x >= m.x and x < m.x + mw and y >= m.y and y < m.y + mh then return m end
	end
end

local edge_watch
edge_watch = hl.timer(function()
	drag.ticks = drag.ticks + 1
	if drag.ticks > 150 then
		drag.on = false
		edge_watch:set_enabled(false)
		return
	end
	local c, m, win = hl.get_cursor_pos(), hl.get_monitor_at_cursor(), hl.get_active_window()
	local dir
	if c and m and win then
		local mw = util.logical_size(m)
		local right = m.x + mw
		if c.x < m.x + 2 and monitor_at(m.x - 2, c.y) == nil then
			dir = "left"
		elseif c.x > right - 3 and monitor_at(right + 1, c.y) == nil then
			dir = "right"
		end
	end
	drag.rested = dir and drag.rested + 1 or 0
	if drag.rested == 4 then
		live.carry(win, dir)
		drag.rested = -6
	end
end, { timeout = 100, type = "repeat" })
edge_watch:set_enabled(false)

function M.drag_toggled()
	drag.on = not drag.on
	drag.rested, drag.ticks = 0, 0
	edge_watch:set_enabled(drag.on)
end

live.place()
live.compact()

M.focus = live.focus
M.throw = live.throw
M.step = live.step
M.focus_nth = live.focus_nth
M.send_nth = live.send_nth
M.toggle_floating = live.toggle_floating
M.wake = live.wake
M.forget = live.forget
M.disable = live.disable

return M
