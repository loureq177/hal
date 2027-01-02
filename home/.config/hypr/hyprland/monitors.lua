-- Monitor topology lifecycle: rules from local.lua + displays.lua, clamshell panel
-- parking/unparking, DPMS wake sequencing, forget, and graceful monitor disable.

local util = require("hyprland.util")
local layout = require("hyprland.monitor_layout")

local PARKED = "-20000x-20000"
local GAP = 1500

local M = {}

function M.create(ctx)
	---@type HL.API
	local api = ctx.api
	local machine = ctx.machine
	local laptop = machine.laptop
	local lid_closed, load_displays = ctx.lid_closed, ctx.load_displays
	local PARKED_WS, is_live_monitor, row = ctx.PARKED_WS, ctx.is_live_monitor, ctx.row

	local applied, applied_layout = nil, nil
	local T = {}

	function T.is_parked()
		return ctx.parked
	end

	local function rule(m, position, saved, layout_pos, force_enable)
		local chosen = (saved or load_displays())[m.output] or {}
		if chosen.disabled == true and not force_enable then
			return api.monitor({ output = m.output, disabled = true })
		end
		api.monitor({
			output = m.output,
			mode = chosen.mode or m.mode or "preferred",
			-- Parked stays parked: the arrangement is for a panel in use.
			position = (position ~= PARKED and layout_pos ~= nil) and layout_pos or position,
			scale = chosen.scale or m.scale or 1,
			transform = chosen.transform or m.transform or 0,
			vrr = chosen.vrr or m.vrr,
			disabled = false,
		})
	end

	function T.init_rules()
		local saved = load_displays()
		local active_monitors, active_outputs = {}, {}
		for _, m in ipairs(api.get_monitors()) do
			local out = layout.monitor_output(m)
			local disabled = saved[out] and saved[out].disabled == true
			if layout.is_enabled_monitor(m) and not disabled and (m.x == nil or m.x > -10000) then
				table.insert(active_monitors, m)
				table.insert(active_outputs, out)
			end
		end
		local saved_layout = layout.saved_positions_for(saved, active_outputs)
		if next(saved_layout) ~= nil
			and not layout.validate_rects(active_monitors, saved_layout, machine, saved, { planned_only = true }) then
			saved_layout = {}
		end
		local listed = laptop and { [laptop.output] = true } or {}
		for _, m in ipairs(machine.monitors or {}) do
			listed[m.output] = true
			rule(m, m.position or "auto", saved, saved_layout[m.output])
		end
		local function add_unlisted(output, pos)
			if not listed[output] then
				listed[output] = true
				rule({ output = output }, "auto", saved, pos)
			end
		end
		for output in pairs(saved) do
			if not output:match("^layout:") then add_unlisted(output, saved_layout[output]) end
		end
		for output, pos in pairs(saved_layout) do add_unlisted(output, pos) end
		api.monitor({ output = "", mode = "preferred", position = "auto", scale = 1 })
	end

	local function built_in()
		if laptop ~= nil then return laptop end
		for _, m in ipairs(api.get_monitors()) do
			if m.name and (m.name:match("^eDP%-") or m.name:match("^LVDS%-") or m.name:match("^DSI%-")) then
				return { output = m.name }
			end
		end
		return nil
	end

	local function panel()
		local b = built_in()
		return b and api.get_monitor(b.output) or nil
	end

	-- FALLBACK is Hyprland's stand-in while no real output is left.
	local function externals()
		local p, out = panel(), {}
		for _, m in ipairs(api.get_monitors()) do
			if layout.is_enabled_monitor(m) and (p == nil or m.name ~= p.name) then table.insert(out, m) end
		end
		return out
	end

	local function panel_position()
		for _, m in ipairs(machine.monitors or {}) do
			if m.laptop and api.get_monitor(m.output) ~= nil then return m.laptop end
		end
		return "auto"
	end

	local function dpms(action, name)
		api.dispatch(api.dsp.dpms({ action = action, monitor = name }))
	end

	-- Moves occupied workspaces off `output` before disabling so Hyprland never tags them with `m_lastMonitor`.
	function T.disable(output)
		local m = api.get_monitor(output)
		if m ~= nil and is_live_monitor(m) then
			local _, target = row.live_monitors(m.name)
			if target == nil then return false end
			row.move_workspaces(function(ws)
				return (ws.windows or 0) > 0 and ws.monitor ~= nil and ws.monitor.name == m.name
			end, target.name, true)
		end
		api.monitor({ output = output, disabled = true })
		return true
	end

	local lid_watch
	if api.timer ~= nil then
		-- Fallback for virtual keyboards (e.g. kanata) that libinput pairs with Lid Switch:
		-- typing while closed flips libinput's internal lid state to open so it drops the next
		-- SW_LID=0 event. Polling ACPI state (zero-fork io.open) only while parked catches it.
		lid_watch = api.timer(function()
			if ctx.parked ~= nil and not lid_closed() then T.wake(false, false) end
		end, { timeout = 250, type = "repeat" })
		lid_watch:set_enabled(false)
	end

	local function apply_peers_layout(peers, peer_layout, saved)
		local parts, drifted = {}, false
		for _, m in ipairs(peers) do
			local out = layout.monitor_output(m)
			if peer_layout[out] ~= nil then
				table.insert(parts, out .. "=" .. peer_layout[out])
				local px, py = layout.parse_pos(peer_layout[out])
				local pw, ph = layout.planned_size(m, machine, saved)
				local lw, lh = util.logical_size(m)
				drifted = drifted or (px ~= nil and (m.x ~= px or m.y ~= py)) or pw ~= lw or ph ~= lh
			end
		end
		table.sort(parts)
		local sig = table.concat(parts, "|")
		if sig ~= applied_layout or drifted then
			for _, m in ipairs(peers) do
				local out = layout.monitor_output(m)
				if peer_layout[out] ~= nil then
					local spec = layout.machine_spec(machine, out)
					rule(spec, spec.position or "auto", saved, peer_layout[out])
				end
			end
		end
		applied_layout = sig
	end

	-- Applies a saved multi-monitor layout over `peers` (desktops or clamshell with >=2 externals),
	-- or packs them deterministically when both saved and live positions overlap or have gaps.
	local function sync_peers_layout(peers, saved)
		local active_outputs = layout.active_outputs(peers)
		if #active_outputs >= 2 then
			local saved_layout = layout.saved_positions_for(saved, active_outputs)
			if layout.validate_rects(peers, saved_layout, machine, saved, { strict = true }) then
				return apply_peers_layout(peers, saved_layout, saved)
			end
			if not layout.validate_rects(peers, nil, machine, saved) then
				return apply_peers_layout(peers, layout.pack(peers, machine, saved, saved_layout), saved)
			end
		end
		applied_layout = nil
	end

	-- Never strand the session with zero visible screens when the last active monitor is unplugged.
	local function ensure_visible_monitor(saved, closed)
		local b = built_in()
		local function is_panel_mon(m)
			return b ~= nil and (m.name == b.output or layout.monitor_output(m) == b.output)
		end
		local visible = {}
		for _, m in ipairs(api.get_monitors()) do
			if layout.is_enabled_monitor(m) and not (is_panel_mon(m) and closed) then table.insert(visible, m) end
		end
		if visible[1] ~= nil then
			if #visible == 1 and visible[1].name ~= ctx.parked and visible[1].dpms_status == false then
				dpms("on", visible[1].name)
			end
			return false
		end
		local to_wake, disabled_panel = {}, nil
		for _, m in ipairs(api.get_monitors({ all = true })) do
			if m.name ~= "FALLBACK" and m.enabled == false then
				if is_panel_mon(m) then disabled_panel = m else table.insert(to_wake, m) end
			end
		end
		if not (closed and to_wake[1] ~= nil) and disabled_panel ~= nil then table.insert(to_wake, disabled_panel) end
		if to_wake[1] == nil then return false end
		applied, applied_layout = nil, nil
		for _, m in ipairs(to_wake) do
			local spec = layout.machine_spec(machine, layout.monitor_output(m))
			local is_p = is_panel_mon(m)
			local pos = #to_wake == 1 and (is_p and panel_position() or (spec.position or "auto")) or "auto"
			rule(spec, pos, saved, nil, true)
			if is_p then
				ctx.parked = nil
				if lid_watch ~= nil then lid_watch:set_enabled(false) end
			end
			if not (is_p and closed) then dpms("on", m.name) end
		end
		return true
	end

	local function park_panel(p, others)
		local target = others[1]
		local target_ws = target.active_workspace
		local prev_ws = not p.focused and api.get_active_workspace() or nil
		local prev_win = not p.focused and api.get_active_window() or nil
		return row.with_syncing(function()
			local moved = row.move_workspaces(function(ws)
				return (ws.windows or 0) > 0 and ws.monitor ~= nil and ws.monitor.name == p.name
			end, target.name)
			-- Park the closed panel's leftover empty workspace out of the 1..N range.
			for _, ws in ipairs(api.get_workspaces()) do
				if ws.id ~= nil and not ws.special and ws.windows == 0 and ws.monitor ~= nil
					and ws.monitor.name == p.name and ws.id ~= PARKED_WS and api.get_workspace(PARKED_WS) == nil then
					api.dispatch(api.dsp.workspace.change_id({ workspace = ws.id, id = PARKED_WS }))
					break
				end
			end
			-- Moving workspaces onto target activates them there; restore what the user was viewing.
			if moved and target_ws ~= nil and target_ws.id ~= nil and not target_ws.special and (target_ws.windows or 0) > 0 then
				api.dispatch(api.dsp.focus({ workspace = target_ws.id }))
			end
			if prev_win ~= nil and prev_win.address ~= nil then
				api.dispatch(api.dsp.focus({ window = prev_win }))
			elseif prev_ws ~= nil and prev_ws.id ~= nil and not prev_ws.special then
				api.dispatch(api.dsp.focus({ workspace = prev_ws.id }))
			elseif p.focused then
				api.dispatch(api.dsp.focus({ monitor = target.name }))
			end
			return moved
		end)
	end

	-- Applied again only when it changes: a rule for the panel is itself a monitor change.
	function T.place(closed_override)
		local adopted = row.adopt_orphans()
		local closed = type(closed_override) == "boolean" and closed_override or lid_closed()
		local saved = load_displays()
		local function finish(changed)
			if changed then row.compact() end
			row.snapshot(true)
		end
		if ensure_visible_monitor(saved, closed) then
			row.adopt_orphans()
			return finish(true)
		end
		local b = built_in()
		if b == nil then
			sync_peers_layout(externals(), saved)
			return finish(adopted)
		end
		local p, others = panel(), externals()
		local is_parked = closed and others[1] ~= nil
		local position, peer_action, peer_layout
		if is_parked then
			position, peer_action = PARKED, "sync"
		else
			position, peer_action, peer_layout = layout.resolve_panel_layout(p, b, others, panel_position(), machine, saved)
		end
		if peer_action == "apply" and peer_layout ~= nil then
			apply_peers_layout(others, peer_layout, saved)
		elseif peer_action == "sync" then
			sync_peers_layout(others, saved)
		else
			applied_layout = nil
		end
		local px, py = layout.parse_pos(position)
		local drifted = p ~= nil
			and ((px ~= nil and (p.x ~= px or p.y ~= py)) or (position ~= PARKED and p.x ~= nil and p.x <= -10000))
		if position ~= applied or drifted then
			applied = position
			rule(b, position, saved, nil, others[1] == nil)
		end
		ensure_visible_monitor(saved, closed)
		local was_parked = ctx.parked
		ctx.parked = is_parked and p and p.name or nil
		if lid_watch ~= nil then lid_watch:set_enabled(ctx.parked ~= nil) end
		if p == nil then return finish(adopted) end
		local moved = (is_parked and park_panel(p, others)) or row.adopt_orphans() or adopted
		dpms(closed and "off" or "on", p.name)
		if not closed and was_parked ~= nil and api.timer ~= nil then
			api.timer(function()
				local cur = ctx.parked == nil and panel() or nil
				if cur ~= nil and cur.dpms_status == false then dpms("on", cur.name) end
			end, { timeout = 250, type = "oneshot" })
		end
		finish(ctx.parked ~= was_parked or moved or (ctx.parked == nil and api.get_workspace(PARKED_WS) ~= nil))
	end

	-- A dock's outputs share one link: turned on together, the second one keeps no picture while
	-- the driver says it is on. One at a time they all get one.
	local function one_by_one(mons, step_fn)
		for i, m in ipairs(mons) do
			local name = m.name
			api.timer(function() step_fn(name) end, { timeout = 1 + (i - 1) * GAP, type = "oneshot" })
		end
	end

	-- Nudges cursor focus so Hyprland re-binds keyboard focus to any active lock surface.
	local function nudge_focus()
		local c = api.get_cursor_pos and api.dsp and api.dsp.cursor and api.get_cursor_pos() or nil
		if c ~= nil then api.dispatch(api.dsp.cursor.move({ x = c.x, y = c.y })) end
	end

	-- Brings screens back (hypridle.conf), all but a panel under a closed lid.
	function T.wake(cycle, closed_override)
		T.place(closed_override)
		nudge_focus()
		one_by_one(externals(), function(name)
			local function on()
				dpms("on", name)
				nudge_focus()
			end
			if cycle then
				dpms("off", name)
				api.timer(on, { timeout = 800, type = "oneshot" })
			else
				on()
			end
		end)
	end

	-- Taken out of displays.lua: a reload leaves a screen under the catch-all rule as it was.
	function T.forget(output)
		if type(output) ~= "string" or output:match("^layout:") then return end
		local saved = load_displays()
		applied, applied_layout = nil, nil
		if laptop and output == laptop.output then
			rule(laptop, ctx.parked ~= nil and PARKED or panel_position(), saved, nil)
		else
			local spec = layout.machine_spec(machine, output)
			rule(spec, spec.position or "auto", saved, nil)
		end
		T.place()
	end

	return T
end

return M
