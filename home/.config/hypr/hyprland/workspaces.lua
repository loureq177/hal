-- Unified monitor-topology and workspace-row engine:
-- - Places monitors from local.lua + displays.lua and parks/unparks the laptop panel on lid close/open.
-- - Orders visible workspaces into one row across active monitors (laptop first, then left-to-right),
--   compacting ids, spreading spares onto newly attached screens, and keeping a free id for left-swipe.
-- - Handles directional focus/throw/step, edge-drag carry, and floating window clamping.

local util = require("hyprland.util")

local PARKED = "-20000x-20000"
local PARKED_WS = 999
local GAP = 1500
local nowhere = { x = math.huge, y = math.huge }
local entry_side = { left = "right", right = "left", up = "bottom", down = "top" }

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
	if lid_path == nil then
		return false
	end
	local f = io.open(lid_path, "r")
	if f == nil then
		return false
	end
	local out = f:read("*a") or ""
	f:close()
	return out:find("closed", 1, true) ~= nil
end

local M = {}

-- Builds an isolated workspace-row + monitor-parking controller against an injected adapter:
--   env = { hl = <compositor>, machine = <machine>, lid_closed = fn, load_displays = fn }
function M.create(env)
	local api = env.hl
	local machine = env.machine or { monitors = {} }
	local laptop = machine.laptop
	local lid_closed = env.lid_closed or function()
		return false
	end
	local load_displays = env.load_displays or function()
		return {}
	end

	local applied = nil
	local applied_layout = nil
	local parked = nil
	local swipes_by_id = false
	local syncing = false

	local S = { PARKED_WS = PARKED_WS }

	function S.is_parked()
		return parked
	end

	local function is_live_monitor(m, include_parked)
		return m.name ~= "FALLBACK" and m.enabled ~= false and (include_parked or m.name ~= parked)
	end

	local function monitor_output(m)
		if m.description ~= nil and m.description ~= "" then
			return "desc:" .. m.description
		end
		return m.name
	end

	local function active_outputs_of(monitors, include_parked)
		local out = {}
		for _, m in ipairs(monitors) do
			if is_live_monitor(m, include_parked) then
				table.insert(out, monitor_output(m))
			end
		end
		return out
	end

	local function layout_key(outputs)
		local copy = {}
		for i, o in ipairs(outputs) do
			copy[i] = o
		end
		table.sort(copy)
		return "layout:" .. table.concat(copy, "|")
	end

	local function parse_pos(pos)
		if type(pos) ~= "string" then
			return nil, nil
		end
		local x, y = pos:match("^%s*(-?%d+)x(-?%d+)%s*$")
		if x == nil then
			return nil, nil
		end
		return tonumber(x), tonumber(y)
	end

	local function rects_overlap(a, b)
		return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
	end

	local function rects_touch(a, b)
		return ((a.x + a.w == b.x or b.x + b.w == a.x) and a.y < b.y + b.h and b.y < a.y + a.h)
			or ((a.y + a.h == b.y or b.y + b.h == a.y) and a.x < b.x + b.w and b.x < a.x + a.w)
	end

	-- A layout is valid iff no two monitors overlap and every monitor is reachable from every
	-- other via positive-length shared edges (zero gaps, zero disconnected islands).
	local function rects_valid(rects)
		local n = #rects
		if n < 2 then
			return true
		end
		for i = 1, n - 1 do
			for j = i + 1, n do
				if rects_overlap(rects[i], rects[j]) then
					return false
				end
			end
		end
		local seen, queue, count, head = { [1] = true }, { 1 }, 1, 1
		while head <= #queue do
			local cur = rects[queue[head]]
			head = head + 1
			for j = 1, n do
				if not seen[j] and rects_touch(cur, rects[j]) then
					seen[j] = true
					count = count + 1
					table.insert(queue, j)
				end
			end
		end
		return count == n
	end

	-- Returns saved positions for the exact set of active outputs (`layout:<sorted>`),
	-- falling back to legacy flat `position` entries only when EVERY active output has one.
	local function saved_positions_for(saved, active_outputs)
		if #active_outputs < 2 then
			return {}
		end
		local keyed = saved[layout_key(active_outputs)]
		if type(keyed) == "table" then
			return keyed
		end
		local legacy = {}
		for _, o in ipairs(active_outputs) do
			local entry = saved[o]
			if type(entry) ~= "table" or type(entry.position) ~= "string" then
				return {}
			end
			legacy[o] = entry.position
		end
		return legacy
	end

	local function machine_spec(output)
		if laptop ~= nil and output == laptop.output then
			return laptop
		end
		for _, m in ipairs(machine.monitors or {}) do
			if m.output == output then
				return m
			end
		end
		return { output = output }
	end

	local function rule(m, position, saved, layout_pos, force_enable)
		local all = saved or load_displays()
		local chosen = all[m.output] or {}
		if chosen.disabled == true and not force_enable then
			return api.monitor({ output = m.output, disabled = true })
		end
		local pos = position
		if pos ~= PARKED and layout_pos ~= nil then
			pos = layout_pos
		end
		api.monitor({
			output = m.output,
			mode = chosen.mode or m.mode or "preferred",
			-- Parked stays parked: the arrangement is for a panel in use.
			position = pos,
			scale = chosen.scale or m.scale or 1,
			transform = chosen.transform or m.transform,
			vrr = chosen.vrr or m.vrr,
			disabled = false,
		})
	end

	local function planned_size(m, saved)
		local out = monitor_output(m)
		local spec = machine_spec(out)
		local chosen = saved and saved[out] or {}
		local mode = chosen.mode or spec.mode
		local mw, mh = m.width, m.height
		if type(mode) == "string" then
			local pw, ph = mode:match("^(%d+)x(%d+)")
			if pw ~= nil and ph ~= nil then
				mw, mh = tonumber(pw), tonumber(ph)
			end
		end
		return util.logical_size({
			width = mw,
			height = mh,
			scale = chosen.scale or spec.scale or 1,
			transform = chosen.transform or spec.transform or 0,
		})
	end

	local function with_syncing(fn)
		local prev = syncing
		syncing = true
		local result = fn()
		syncing = prev
		return result
	end

	-- Validates that `monitors` form a gap-free, overlap-free layout under `planned`
	-- positions (falling back to live x/y unless `opts.planned_only`).
	local function validate_layout_rects(monitors, planned, saved, opts)
		opts = opts or {}
		if opts.strict and (planned == nil or next(planned) == nil) then
			return false
		end
		local rects, matched = {}, 0
		for _, m in ipairs(monitors) do
			if is_live_monitor(m, true) then
				local px, py = parse_pos(planned and planned[monitor_output(m)])
				if px ~= nil and py ~= nil then
					matched = matched + 1
				end
				local mx = px ~= nil and px or (not opts.planned_only and m.x or nil)
				local my = py ~= nil and py or (not opts.planned_only and m.y or nil)
				if mx ~= nil and my ~= nil and mx > -10000 then
					local mw, mh = planned_size(m, saved)
					table.insert(rects, { x = mx, y = my, w = mw, h = mh })
				elseif opts.strict then
					return false
				end
			end
		end
		if opts.strict then
			return matched > 0 and #rects >= 2 and rects_valid(rects)
		end
		if opts.planned_only and #rects ~= #monitors then
			return true
		end
		return rects_valid(rects)
	end

	function S.init_rules()
		local saved_at_start = load_displays()
		local active_monitors, active_outputs = {}, {}
		for _, m in ipairs(api.get_monitors()) do
			local out = monitor_output(m)
			local disabled = saved_at_start[out] and saved_at_start[out].disabled == true
			if is_live_monitor(m, true) and not disabled and (m.x == nil or m.x > -10000) then
				table.insert(active_monitors, m)
				table.insert(active_outputs, out)
			end
		end
		local layout = saved_positions_for(saved_at_start, active_outputs)
		if next(layout) ~= nil and not validate_layout_rects(active_monitors, layout, saved_at_start, { planned_only = true }) then
			layout = {}
		end
		local listed = {}
		if laptop then
			listed[laptop.output] = true
		end
		for _, m in ipairs(machine.monitors or {}) do
			listed[m.output] = true
			rule(m, m.position or "auto", saved_at_start, layout[m.output])
		end
		for output in pairs(saved_at_start) do
			if not listed[output] and not output:match("^layout:") then
				listed[output] = true
				rule({ output = output }, "auto", saved_at_start, layout[output])
			end
		end
		for output, pos in pairs(layout) do
			if not listed[output] then
				listed[output] = true
				rule({ output = output }, "auto", saved_at_start, pos)
			end
		end
		api.monitor({ output = "", mode = "preferred", position = "auto", scale = 1 })
	end

	local function built_in()
		if laptop ~= nil then
			return laptop
		end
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

	local function panel_name()
		local p = panel()
		return p and p.name or nil
	end

	-- FALLBACK is Hyprland's stand-in while no real output is left.
	local function externals()
		local p, out = panel(), {}
		for _, m in ipairs(api.get_monitors()) do
			if is_live_monitor(m, true) and (p == nil or m.name ~= p.name) then
				table.insert(out, m)
			end
		end
		return out
	end

	local function panel_position()
		for _, m in ipairs(machine.monitors or {}) do
			if m.laptop and api.get_monitor(m.output) ~= nil then
				return m.laptop
			end
		end
		return "auto"
	end

	local function dpms(action, name)
		api.dispatch(api.dsp.dpms({ action = action, monitor = name }))
	end

	local function row()
		local out = {}
		for _, ws in ipairs(api.get_workspaces()) do
			-- Not the closed panel's: focus would go where nothing can be seen.
			if not ws.special and ws.id ~= nil and (ws.monitor == nil or ws.monitor.name ~= parked) then
				table.insert(out, ws)
			end
		end
		local pname = panel_name()
		table.sort(out, function(a, b)
			local ma, mb = a.monitor or nowhere, b.monitor or nowhere
			-- The laptop's own come first, wherever the panel stands.
			if (ma.name == pname) ~= (mb.name == pname) then
				return ma.name == pname
			end
			if ma.x ~= mb.x then
				return ma.x < mb.x
			end
			if ma.y ~= mb.y then
				return ma.y < mb.y
			end
			return (a.id or 0) < (b.id or 0)
		end)
		return out
	end

	-- The row, and the place in it of the focused workspace; on a special workspace,
	-- of the one under it: leaving it goes on from there, as SUPER + 1..9 do.
	local function here()
		local win = api.get_active_window()
		local current = win and win.workspace
		if current == nil or current.special then
			current = api.get_active_workspace()
		end
		local workspaces = row()
		for i, ws in ipairs(workspaces) do
			if current ~= nil and ws.id == current.id then
				return workspaces, i
			end
		end
		return workspaces, nil
	end

	local function taken_ids()
		local used = {}
		for _, ws in ipairs(api.get_workspaces()) do
			if not ws.special and ws.id ~= nil then
				used[ws.id] = true
			end
		end
		return used
	end

	local function max_id(workspaces)
		local top = 0
		for _, ws in ipairs(workspaces) do
			if ws.id ~= nil and ws.id < PARKED_WS then
				top = math.max(top, ws.id)
			end
		end
		return top
	end

	local function next_free_id(workspaces)
		local used = taken_ids()
		local id = max_id(workspaces) + 1
		while used[id] do
			id = id + 1
		end
		return id
	end

	-- The id of a new workspace past the end of the row. Hyprland makes it on the focused
	-- monitor: the row's last one, or it would land in the middle of the row.
	local function new_last(workspaces)
		local last = workspaces[#workspaces]
		if last ~= nil and last.monitor ~= nil then
			api.dispatch(api.dsp.focus({ monitor = last.monitor.name }))
		end
		return next_free_id(workspaces)
	end

	-- Workspaces belonging to monitor `name`, in row order, and the index of `ws_id` among them.
	local function own_workspaces(workspaces, name, ws_id)
		local own, idx = {}, nil
		for _, ws in ipairs(workspaces) do
			if ws.monitor ~= nil and ws.monitor.name == name then
				table.insert(own, ws)
				if ws_id ~= nil and ws.id == ws_id then
					idx = #own
				end
			end
		end
		return own, idx
	end

	-- Nearest active monitor in 2D direction `dir` from `from`, matching the display arrangement.
	-- `rx, ry` (window center or cursor) picks between side-by-side monitors above/below.
	local function neighbor_monitor(from, dir, rx, ry)
		if from == nil or entry_side[dir] == nil then
			return nil
		end
		local fw, fh = util.logical_size(from)
		local horiz = dir == "left" or dir == "right"
		local neg = dir == "left" or dir == "up"
		local fp, fs = horiz and from.x or from.y, horiz and fw or fh
		local fo, fos = horiz and from.y or from.x, horiz and fh or fw
		local co = horiz and (ry or (from.y + fh / 2)) or (rx or (from.x + fw / 2))
		local best, best_gap, best_dist, best_center
		for _, m in ipairs(api.get_monitors()) do
			if m.name ~= from.name and is_live_monitor(m) then
				local mw, mh = util.logical_size(m)
				local mp, ms = horiz and m.x or m.y, horiz and mw or mh
				local mo, mos = horiz and m.y or m.x, horiz and mh or mw
				local sep = neg and (fp - (mp + ms)) or (mp - (fp + fs))
				local overlap = math.min(mo + mos, fo + fos) - math.max(mo, fo)
				if sep >= -4 and overlap > 0 then
					local gap = math.max(0, sep)
					local dist = co < mo and (mo - co) or co > mo + mos and (co - (mo + mos)) or 0
					local cdist = math.abs((mo + mos / 2) - co)
					local better = best == nil
						or gap < best_gap
						or (gap == best_gap and dist < best_dist)
						or (gap == best_gap and dist == best_dist and cdist < best_center)
					if better then
						best, best_gap, best_dist, best_center = m, gap, dist, cdist
					end
				end
			end
		end
		return best
	end

	local function visible_workspace_of(mon, workspaces)
		if mon == nil then
			return nil
		end
		local active = mon.active_workspace
		if active ~= nil and not active.special then
			local live_ws = api.get_workspace(active.id)
			if live_ws ~= nil and live_ws.monitor ~= nil and live_ws.monitor.name == mon.name then
				return live_ws
			end
			if live_ws == nil and active.monitor ~= nil and active.monitor.name == mon.name then
				return active
			end
		end
		for _, ws in ipairs(workspaces) do
			if ws.monitor ~= nil and ws.monitor.name == mon.name then
				return ws
			end
		end
		return nil
	end

	-- A new id before the row's start, or before id `from`: the workspaces from there
	-- move one id up, highest first, as an id in use cannot be taken.
	local function new_first(workspaces, from)
		local free = from or (workspaces[1] and workspaces[1].id)
		if free == nil then
			return 1
		end
		local ids = {}
		for _, ws in ipairs(api.get_workspaces()) do
			if not ws.special and ws.id >= free and ws.id < PARKED_WS then
				table.insert(ids, ws.id)
			end
		end
		table.sort(ids, function(a, b)
			return a > b
		end)
		for _, id in ipairs(ids) do
			api.dispatch(api.dsp.workspace.change_id({ workspace = id, id = id + 1 }))
		end
		return free
	end

	-- Allocates a new workspace id before `own[1]` (left) or past `max_id` (right) on monitor `mon`.
	local function new_on_monitor(workspaces, own, mon, dir)
		if mon ~= nil then
			api.dispatch(api.dsp.focus({ monitor = mon.name }))
		end
		if dir == "left" and own[1] ~= nil then
			return new_first(workspaces, own[1].id)
		end
		return next_free_id(workspaces)
	end

	-- A swipe makes a new workspace only past the last; by id (use_r), also before the first: that
	-- from a first with windows, as with the keys, a free id before it, none before the next.
	function S.sync_swipe(depth)
		if syncing then
			return
		end
		depth = type(depth) == "number" and depth or 0
		syncing = true
		local current = api.get_active_workspace()
		local workspaces, taken = row(), taken_ids()
		local own = (current ~= nil and current.monitor ~= nil) and own_workspaces(workspaces, current.monitor.name) or {}
		local first, second = own[1], own[2]
		local by_id = current ~= nil and first ~= nil and first.id == current.id and (first.windows or 0) > 0
		if by_id then
			local room = false
			for id = 1, first.id - 1 do
				room = room or not taken[id]
			end
			if not room and depth < 4 then
				new_first(workspaces, first.id)
				syncing = false
				return S.sync_swipe(depth + 1)
			end
			for id = first.id + 1, (second and second.id or 1) - 1 do
				if not taken[id] then
					api.dispatch(api.dsp.workspace.change_id({ workspace = second.id, id = id }))
					break
				end
			end
		end
		if by_id ~= swipes_by_id then
			swipes_by_id = by_id
			api.config({ gestures = { workspace_swipe_use_r = by_id } })
		end
		syncing = false
	end

	-- Compacts visible workspaces to start from 1 in row order, keeping one free id before the
	-- focused monitor's first workspace when it has windows so left-swipe still creates a new one.
	function S.compact()
		if syncing then
			return
		end
		local workspaces = row()
		if workspaces[1] == nil then
			return
		end
		syncing = true
		local current = api.get_active_workspace()
		local own_first = (current ~= nil and current.monitor ~= nil)
				and own_workspaces(workspaces, current.monitor.name)[1]
			or nil
		local reserve_before = current ~= nil
			and own_first ~= nil
			and own_first.id == current.id
			and (own_first.windows or 0) > 0
			and own_first
			or nil
		local next_id, moves, used = 1, {}, taken_ids()
		for _, ws in ipairs(workspaces) do
			if ws == reserve_before then
				next_id = next_id + 1
			end
			if ws.id ~= next_id then
				table.insert(moves, { from = ws.id, want = next_id })
			end
			next_id = next_id + 1
		end
		local function move_id(from, to)
			used[from], used[to] = nil, true
			api.dispatch(api.dsp.workspace.change_id({ workspace = from, id = to }))
		end
		-- Direct moves first when the target is free (no temp ids in normal downward compaction).
		local remaining = {}
		for _, m in ipairs(moves) do
			if not used[m.want] then
				move_id(m.from, m.want)
			else
				table.insert(remaining, m)
			end
		end
		if remaining[1] ~= nil then
			local needed = {}
			for _, m in ipairs(remaining) do
				needed[m.want] = true
			end
			local tmp = 500
			for _, m in ipairs(remaining) do
				if needed[m.from] then
					while used[tmp] do
						tmp = tmp + 1
					end
					move_id(m.from, tmp)
					m.from = tmp
				end
			end
			for _, m in ipairs(remaining) do
				if not used[m.want] then
					move_id(m.from, m.want)
				end
			end
		end
		syncing = false
		S.sync_swipe()
	end

	-- Live non-parked monitors indexed by name, plus the best target to adopt orphaned workspaces.
	local function live_monitors()
		local by_name, target = {}, nil
		for _, m in ipairs(api.get_monitors()) do
			if is_live_monitor(m) then
				by_name[m.name] = m
				if target == nil or m.focused then
					target = m
				end
			end
		end
		return by_name, target
	end

	-- Collects matching non-special workspaces before dispatching: moving onto `target_name`
	-- destroys its previous empty workspace synchronously, expiring its userdata mid-iteration.
	local function move_workspaces(pred, target_name)
		local list = {}
		for _, ws in ipairs(api.get_workspaces()) do
			if ws.id ~= nil and not ws.special and pred(ws) then
				table.insert(list, ws)
			end
		end
		if list[1] == nil then
			return false
		end
		return with_syncing(function()
			local moved = false
			for _, ws in ipairs(list) do
				local id = ws.id
				if id ~= nil then
					api.dispatch(api.dsp.workspace.move({ workspace = id, monitor = target_name }))
					moved = true
				end
			end
			return moved
		end)
	end

	-- Moves any non-special workspace orphaned by an unplugged monitor (ws.monitor == nil
	-- or pointing at a vanished output) onto an active monitor so SUPER+1..9 can focus it.
	function S.adopt_orphans()
		local by_name, target = live_monitors()
		if target == nil then
			return false
		end
		return move_workspaces(function(ws)
			return ws.id ~= PARKED_WS and (ws.monitor == nil or by_name[ws.monitor.name] == nil)
		end, target.name)
	end

	local lid_watch
	if api.timer ~= nil then
		-- Fallback for virtual keyboards (e.g. kanata) that libinput pairs with Lid Switch:
		-- typing while closed flips libinput's internal lid state to open so it drops the next
		-- SW_LID=0 event. Polling ACPI state (zero-fork io.open) only while parked catches it.
		lid_watch = api.timer(function()
			if parked ~= nil and not lid_closed() then
				S.wake(false, false)
			end
		end, { timeout = 250, type = "repeat" })
		lid_watch:set_enabled(false)
	end

	-- Packs live monitors into explicit gap-free, overlap-free coordinates when saved/default
	-- positions are stale or currently overlap, preserving horizontal order or 2-screen stacking.
	local function pack_layout(monitors, saved, hint)
		local items = {}
		for _, m in ipairs(monitors) do
			if is_live_monitor(m, true) then
				local out = monitor_output(m)
				local w, h = planned_size(m, saved)
				local hx, hy = parse_pos(hint and hint[out])
				if hx == nil and m.x ~= nil and m.x > -10000 then
					hx, hy = m.x, m.y or 0
				end
				table.insert(items, { out = out, w = w, h = h, hx = hx or 0, hy = hy or 0 })
			end
		end
		if #items < 2 then
			return {}
		end
		if #items == 2 and math.abs(items[1].hy - items[2].hy) > math.abs(items[1].hx - items[2].hx) then
			table.sort(items, function(a, b)
				if a.hy ~= b.hy then
					return a.hy < b.hy
				end
				return a.out < b.out
			end)
			return { [items[1].out] = "0x0", [items[2].out] = math.floor((items[1].w - items[2].w) / 2) .. "x" .. items[1].h }
		end
		table.sort(items, function(a, b)
			if a.hx ~= b.hx then
				return a.hx < b.hx
			end
			if a.hy ~= b.hy then
				return a.hy < b.hy
			end
			return a.out < b.out
		end)
		local min_hy, max_h = items[1].hy, 0
		for _, it in ipairs(items) do
			min_hy, max_h = math.min(min_hy, it.hy), math.max(max_h, it.h)
		end
		local pos, cx, py, ph = {}, 0, 0, 0
		for i, it in ipairs(items) do
			local y = math.max(0, math.min(it.hy - min_hy, max_h - it.h))
			if i > 1 then
				y = math.max(math.max(0, py - it.h + 1), math.min(y, math.min(max_h - it.h, py + ph - 1)))
			end
			pos[it.out] = cx .. "x" .. y
			cx, py, ph = cx + it.w, y, it.h
		end
		return pos
	end

	local function apply_peers_layout(peers, layout, saved)
		local parts, drifted = {}, false
		for _, m in ipairs(peers) do
			local out = monitor_output(m)
			if layout[out] ~= nil then
				table.insert(parts, out .. "=" .. layout[out])
				local px, py = parse_pos(layout[out])
				drifted = drifted or (px ~= nil and (m.x ~= px or m.y ~= py))
			end
		end
		table.sort(parts)
		local sig = table.concat(parts, "|")
		if sig ~= applied_layout or drifted then
			for _, m in ipairs(peers) do
				local out = monitor_output(m)
				if layout[out] ~= nil then
					local spec = machine_spec(out)
					rule(spec, spec.position or "auto", saved, layout[out])
				end
			end
		end
		applied_layout = sig
	end

	-- Applies a saved multi-monitor layout over `peers` (desktops or clamshell with >=2 externals),
	-- or packs them deterministically when both saved and live positions overlap or have gaps.
	local function sync_peers_layout(peers, saved)
		local active_outputs = active_outputs_of(peers, true)
		if #active_outputs >= 2 then
			local layout = saved_positions_for(saved, active_outputs)
			if validate_layout_rects(peers, layout, saved, { strict = true }) then
				return apply_peers_layout(peers, layout, saved)
			end
			if not validate_layout_rects(peers, nil, saved) then
				return apply_peers_layout(peers, pack_layout(peers, saved, layout), saved)
			end
		end
		applied_layout = nil
	end

	-- Never strand the session with zero visible screens when the last active monitor is unplugged.
	local function ensure_visible_monitor(saved, closed)
		local b = built_in()
		local function is_panel_mon(m)
			return b ~= nil and (m.name == b.output or monitor_output(m) == b.output)
		end
		local visible = {}
		for _, m in ipairs(api.get_monitors()) do
			if is_live_monitor(m, true) and not (is_panel_mon(m) and closed) then
				table.insert(visible, m)
			end
		end
		if visible[1] ~= nil then
			if #visible == 1 and visible[1].name ~= parked and visible[1].dpms_status == false then
				dpms("on", visible[1].name)
			end
			return false
		end
		local disabled_ext, disabled_panel = {}, nil
		for _, m in ipairs(api.get_monitors({ all = true })) do
			if m.name ~= "FALLBACK" and m.enabled == false then
				if is_panel_mon(m) then
					disabled_panel = m
				else
					table.insert(disabled_ext, m)
				end
			end
		end
		local to_wake = disabled_ext
		if not (closed and disabled_ext[1] ~= nil) and disabled_panel ~= nil then
			table.insert(to_wake, disabled_panel)
		end
		if to_wake[1] == nil then
			return false
		end
		applied = nil
		applied_layout = nil
		for _, m in ipairs(to_wake) do
			local out = monitor_output(m)
			local spec = machine_spec(out)
			local is_p = is_panel_mon(m)
			rule(spec, is_p and panel_position() or (spec.position or "auto"), saved, nil, true)
			if not (is_p and closed) then
				dpms("on", m.name)
			end
		end
		return true
	end

	local function panel_fits(p, others, pos, lay, saved)
		if p == nil or parse_pos(pos) == nil then
			return true
		end
		local mons, plan = { p }, { [monitor_output(p)] = pos }
		for _, m in ipairs(others) do
			table.insert(mons, m)
		end
		for k, v in pairs(lay or {}) do
			if plan[k] == nil then
				plan[k] = v
			end
		end
		return validate_layout_rects(mons, plan, saved)
	end

	local function park_panel(p, others)
		local target = others[1]
		local target_ws = target.active_workspace
		local prev_ws = not p.focused and api.get_active_workspace() or nil
		local prev_win = not p.focused and api.get_active_window() or nil
		return with_syncing(function()
			local moved = move_workspaces(function(ws)
				return (ws.windows or 0) > 0 and ws.monitor ~= nil and ws.monitor.name == p.name
			end, target.name)
			-- Park the closed panel's leftover empty workspace out of the 1..N range.
			for _, ws in ipairs(api.get_workspaces()) do
				if
					ws.id ~= nil
					and not ws.special
					and ws.windows == 0
					and ws.monitor ~= nil
					and ws.monitor.name == p.name
					and ws.id ~= PARKED_WS
					and api.get_workspace(PARKED_WS) == nil
				then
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
	function S.place(closed_override)
		local adopted = S.adopt_orphans()
		local closed = type(closed_override) == "boolean" and closed_override or lid_closed()
		local saved = load_displays()
		local function finish(changed)
			if changed then
				S.compact()
			end
		end
		if ensure_visible_monitor(saved, closed) then
			return finish(adopted)
		end
		local b = built_in()
		if b == nil then
			sync_peers_layout(externals(), saved)
			return finish(adopted)
		end
		local p, others = panel(), externals()
		local is_parked = closed and others[1] ~= nil
		local position
		if is_parked then
			position = PARKED
			sync_peers_layout(others, saved)
		else
			local b_out = p ~= nil and monitor_output(p) or b.output
			local active_outputs = active_outputs_of(others, true)
			table.insert(active_outputs, b_out)
			local layout = saved_positions_for(saved, active_outputs)
			local saved_pos = layout[b_out] or layout[b.output]
			local default_pos = panel_position()
			local all_mons = p ~= nil and { p } or {}
			for _, m in ipairs(others) do
				table.insert(all_mons, m)
			end
			if #others == 0 then
				applied_layout = nil
				position = "auto"
			elseif saved_pos ~= nil and panel_fits(p, others, saved_pos, layout, saved) then
				position = saved_pos
				apply_peers_layout(others, layout, saved)
			elseif parse_pos(default_pos) ~= nil and panel_fits(p, others, default_pos, nil, saved) then
				applied_layout = nil
				position = default_pos
			elseif
				parse_pos(default_pos) == nil
				and p ~= nil
				and (p.x == nil or p.x > -10000)
				and validate_layout_rects(all_mons, nil, saved)
			then
				applied_layout = nil
				position = "auto"
			elseif p ~= nil then
				local hint = next(layout) ~= nil and layout or { [b_out] = default_pos }
				if hint ~= layout then
					for _, m in ipairs(others) do
						local out = monitor_output(m)
						hint[out] = machine_spec(out).position
					end
				end
				local packed = pack_layout(all_mons, saved, hint)
				position = packed[b_out] or "auto"
				apply_peers_layout(others, packed, saved)
			else
				sync_peers_layout(others, saved)
				position = "auto"
			end
		end
		local px, py = parse_pos(position)
		local drifted = p ~= nil and px ~= nil and (p.x ~= px or p.y ~= py)
		if position ~= applied or drifted then
			applied = position
			rule(b, position, saved, nil, others[1] == nil)
		end
		local was_parked = parked
		parked = is_parked and p and p.name or nil
		if lid_watch ~= nil then
			lid_watch:set_enabled(parked ~= nil)
		end
		if p == nil then
			return finish(adopted)
		end
		local moved = (is_parked and park_panel(p, others)) or adopted
		dpms(closed and "off" or "on", p.name)
		if not closed and was_parked ~= nil and api.timer ~= nil then
			api.timer(function()
				if parked == nil then
					local cur = panel()
					if cur ~= nil and cur.dpms_status == false then
						dpms("on", cur.name)
					end
				end
			end, { timeout = 250, type = "oneshot" })
		end
		finish(parked ~= was_parked or moved)
	end

	-- A dock's outputs share one link: turned on together, the second one keeps no picture while
	-- the driver says it is on. One at a time they all get one.
	local function one_by_one(names, step_fn)
		for i, name in ipairs(names) do
			api.timer(function()
				step_fn(name)
			end, { timeout = 1 + (i - 1) * GAP, type = "oneshot" })
		end
	end

	local function external_names()
		local names = {}
		for _, m in ipairs(externals()) do
			table.insert(names, m.name)
		end
		return names
	end

	-- Brings screens back (hypridle.conf), all but a panel under a closed lid.
	-- Nudges cursor focus so Hyprland re-binds keyboard focus to any active lock surface.
	local function nudge_focus()
		if api.get_cursor_pos == nil or api.dsp == nil or api.dsp.cursor == nil then
			return
		end
		local c = api.get_cursor_pos()
		if c ~= nil then
			api.dispatch(api.dsp.cursor.move({ x = c.x, y = c.y }))
		end
	end

	function S.wake(cycle, closed_override)
		S.place(closed_override)
		nudge_focus()
		one_by_one(external_names(), function(name)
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
	function S.forget(output)
		if type(output) ~= "string" or output:match("^layout:") then
			return
		end
		local saved = load_displays()
		applied = nil
		applied_layout = nil
		if laptop and output == laptop.output then
			local pos = parked ~= nil and PARKED or panel_position()
			rule(laptop, pos, saved, nil)
		else
			local spec = machine_spec(output)
			rule(spec, spec.position or "auto", saved, nil)
		end
		S.place()
	end

	-- Screens with nothing on them take workspaces from those holding several, left to right
	-- and in order, the last one all that is left; each screen keeps its first.
	function S.spread()
		local screens, held = {}, {}
		for _, m in ipairs(api.get_monitors()) do
			if is_live_monitor(m) then
				table.insert(screens, m)
				held[m.name] = {}
			end
		end
		table.sort(screens, function(a, b)
			if a.x ~= b.x then
				return a.x < b.x
			end
			return a.y < b.y
		end)
		local seen = {}
		for _, w in ipairs(api.get_windows({ mapped = true })) do
			local ws = w.workspace
			if
				ws ~= nil
				and not ws.special
				and not seen[ws.id]
				and ws.monitor ~= nil
				and held[ws.monitor.name] ~= nil
			then
				seen[ws.id] = true
				table.insert(held[ws.monitor.name], { id = ws.id, window = w })
			end
		end
		local empty, spare = {}, {}
		for _, m in ipairs(screens) do
			local items = held[m.name]
			table.sort(items, function(a, b)
				return a.id < b.id
			end)
			if items[1] == nil then
				table.insert(empty, m.name)
			end
			for i = 2, #items do
				table.insert(spare, items[i].window)
			end
		end
		if empty[1] == nil or spare[1] == nil then
			return
		end
		local active = api.get_active_window()
		with_syncing(function()
			for i, name in ipairs(empty) do
				local shown
				while spare[1] ~= nil and (shown == nil or i == #empty) do
					local w = table.remove(spare, 1)
					local ws = w.workspace
					if ws ~= nil and ws.id ~= nil then
						shown = shown or w
						api.dispatch(api.dsp.workspace.move({ workspace = ws.id, monitor = name }))
					end
				end
				local shown_ws = shown and shown.workspace or nil
				if shown_ws ~= nil and shown_ws.id ~= nil then
					api.dispatch(api.dsp.focus({ workspace = shown_ws.id }))
				end
			end
			if active ~= nil and active.address ~= nil then
				api.dispatch(api.dsp.focus({ window = active }))
			end
		end)
		S.compact()
	end

	-- Whether Hyprland's focus and swap find a window on that side: a tiled one past `win`'s
	-- edge and level with it. Not from a floating or fullscreen `win`; floating ones never count.
	local function anything_beyond(win, dir)
		if
			entry_side[dir] == nil
			or win == nil
			or win.workspace == nil
			or win.floating
			or (win.fullscreen or 0) > 0
			or type(win.at) ~= "table"
			or type(win.size) ~= "table"
		then
			return false
		end
		local horiz = dir == "left" or dir == "right"
		local p, o = horiz and "x" or "y", horiz and "y" or "x"
		local neg = dir == "left" or dir == "up"
		for _, w in ipairs(api.get_windows({ workspace = win.workspace, mapped = true, floating = false })) do
			if not w.hidden and type(w.at) == "table" and type(w.size) == "table" then
				local past = (neg and w.at[p] + w.size[p] <= win.at[p])
					or (not neg and w.at[p] >= win.at[p] + win.size[p])
				local level = math.min(w.at[o] + w.size[o], win.at[o] + win.size[o]) - math.max(w.at[o], win.at[o])
				if past and level > 1 then
					return true
				end
			end
		end
		return false
	end

	-- From a floating window Hyprland only looks among the floating ones: the nearest
	-- of any kind on that side, by its middle.
	local function nearest_from_floating(win, dir)
		if win == nil or win.workspace == nil or type(win.at) ~= "table" or type(win.size) ~= "table" then
			return nil
		end
		local horiz = dir == "left" or dir == "right"
		local middle = horiz and (win.at.x + win.size.x / 2) or (win.at.y + win.size.y / 2)
		local best, best_distance
		for _, w in ipairs(api.get_windows({ workspace = win.workspace, mapped = true })) do
			if type(w.at) == "table" and type(w.size) == "table" then
				local pos = horiz and (w.at.x + w.size.x / 2) or (w.at.y + w.size.y / 2)
				local distance = (dir == "left" or dir == "up") and (middle - pos) or (pos - middle)
				if not w.hidden and distance > 0 and (best == nil or distance < best_distance) then
					best, best_distance = w, distance
				end
			end
		end
		return best
	end

	-- The tiled window of `ws` nearest its `side` ("left", "right", "top", "bottom").
	local function window_at_side(ws, side)
		local best, best_key, best_tie
		for _, w in ipairs(api.get_windows({ workspace = ws, mapped = true, floating = false })) do
			if type(w.at) == "table" and type(w.size) == "table" then
				local key, tie
				if side == "left" then
					key, tie = w.at.x, w.at.y
				elseif side == "right" then
					key, tie = -(w.at.x + w.size.x), w.at.y
				elseif side == "top" then
					key, tie = w.at.y, w.at.x
				else
					key, tie = -(w.at.y + w.size.y), w.at.x
				end
				if not w.hidden and (best == nil or key < best_key or (key == best_key and tie < best_tie)) then
					best, best_key, best_tie = w, key, tie
				end
			end
		end
		return best
	end

	local function reference_point(win)
		if win ~= nil and type(win.at) == "table" and type(win.size) == "table" then
			return win.at.x + win.size.x / 2, win.at.y + win.size.y / 2
		end
		local c = api.get_cursor_pos and api.get_cursor_pos() or nil
		if c ~= nil then
			return c.x, c.y
		end
		return nil, nil
	end

	local function move(win, id)
		local target = api.get_workspace(id)
		local slides = target == nil or not target.visible
		if slides then
			api.dispatch(api.dsp.window.set_prop({ prop = "no_anim", value = "1", window = win }))
		end
		api.dispatch(api.dsp.window.move({ workspace = id, window = win }))
		if slides then
			api.timer(function()
				if win.address ~= nil then
					api.dispatch(api.dsp.window.set_prop({ prop = "no_anim", value = "unset", window = win }))
				end
			end, { timeout = 100, type = "oneshot" })
		end
	end

	local function focus_workspace(id)
		api.dispatch(api.dsp.focus({ workspace = id }))
	end

	-- Resolves the next workspace (or neighbor monitor when it has none) in 2D direction `dir`,
	-- plus context for allocating a new workspace on an outer horizontal edge.
	local function resolve_target(win, dir)
		local workspaces, i = here()
		if i == nil then
			return nil
		end
		local current = workspaces[i]
		local mon = current.monitor
		local horiz = dir == "left" or dir == "right"
		local own, own_i = {}, nil
		if mon ~= nil then
			own, own_i = own_workspaces(workspaces, mon.name, current.id)
		end
		local target = (horiz and own_i ~= nil) and own[own_i + (dir == "left" and -1 or 1)] or nil
		local neighbor = nil
		if target == nil then
			local rx, ry = reference_point(win)
			neighbor = neighbor_monitor(mon, dir, rx, ry)
			if neighbor ~= nil then
				target = visible_workspace_of(neighbor, workspaces)
			end
		end
		return {
			target = target,
			neighbor = neighbor,
			horiz = horiz,
			workspaces = workspaces,
			current = current,
			own = own,
			mon = mon,
		}
	end

	-- Focus in 2D: within workspace first; horizontally walks the monitor's own workspaces before
	-- crossing to the adjacent monitor in `dir`; vertically crosses directly to the monitor above/below;
	-- on an outer left/right edge creates a new workspace on the same monitor if non-empty.
	function S.focus(dir)
		local win = api.get_active_window()
		if anything_beyond(win, dir) then
			api.dispatch(api.dsp.focus({ direction = dir }))
			return
		end
		local beside = win ~= nil and win.floating and (win.fullscreen or 0) == 0 and nearest_from_floating(win, dir)
		if beside then
			api.dispatch(api.dsp.focus({ window = beside }))
			return
		end
		local r = resolve_target(win, dir)
		if r == nil then
			return
		end
		if r.target ~= nil then
			focus_workspace(r.target.id)
		elseif r.neighbor ~= nil then
			api.dispatch(api.dsp.focus({ monitor = r.neighbor.name }))
		elseif r.horiz and (r.current.windows or 0) > 0 then
			focus_workspace(new_on_monitor(r.workspaces, r.own, r.mon, dir))
		end
	end

	local function aim_cursor_at_entry(ws, dir)
		local edge = ws and window_at_side(ws, entry_side[dir])
		local m = edge and ws.monitor
		if m == nil then
			return
		end
		local mw, mh = util.logical_size(m)
		local x, y
		if dir == "left" or dir == "right" then
			local from_right = dir == "left"
			x = from_right and m.x + mw - 1 or m.x
			y = edge.at.y + edge.size.y / 2 + (from_right and 1 or -1)
		else
			local from_bottom = dir == "up"
			x = edge.at.x + edge.size.x / 2 + (from_bottom and 1 or -1)
			y = from_bottom and m.y + mh - 1 or m.y
		end
		api.dispatch(api.dsp.cursor.move({ x = x, y = y }))
	end

	-- Move window in 2D: swaps within workspace first; horizontally walks the monitor's own workspaces
	-- before crossing to an adjacent monitor; vertically throws to the monitor above/below;
	-- on an outer left/right edge creates a new workspace on the same monitor (if not alone).
	function S.throw(dir)
		local win = api.get_active_window()
		if anything_beyond(win, dir) then
			api.dispatch(api.dsp.window.swap({ direction = dir }))
			return
		end
		if win == nil then
			return
		end
		local r = resolve_target(win, dir)
		if r == nil then
			return
		end
		if r.target ~= nil then
			aim_cursor_at_entry(r.target, dir)
			move(win, r.target.id)
		elseif r.neighbor ~= nil then
			move(win, new_on_monitor(r.workspaces, {}, r.neighbor, "right"))
		elseif r.horiz and (r.current.windows or 0) > 1 then
			move(win, new_on_monitor(r.workspaces, r.own, r.mon, dir))
		end
	end

	-- Steps along a single monitor's workspaces (defaulting to the focused monitor),
	-- creating a new workspace on that same monitor at either end when non-empty.
	function S.step(dir, monitor_name)
		local workspaces = row()
		local mon, current
		if monitor_name ~= nil and monitor_name ~= "" then
			mon = api.get_monitor(monitor_name)
			if mon == nil then
				return
			end
			current = visible_workspace_of(mon, workspaces)
		else
			local _, i = here()
			current = i and workspaces[i] or nil
			mon = current and current.monitor or nil
		end
		if mon == nil or current == nil then
			return
		end
		local own, i = own_workspaces(workspaces, mon.name, current.id)
		if i == nil then
			return
		end
		local ws = own[i + (dir == "left" and -1 or 1)]
		if ws ~= nil then
			focus_workspace(ws.id)
		elseif (current.windows or 0) > 0 then
			focus_workspace(new_on_monitor(workspaces, own, mon, dir))
		end
	end

	function S.focus_nth(n)
		if S.adopt_orphans() then
			S.compact()
		end
		local workspaces = row()
		local ws = workspaces[n]
		focus_workspace(ws and ws.id or new_last(workspaces))
	end

	function S.send_nth(n)
		S.adopt_orphans()
		local win = api.get_active_window()
		if win ~= nil then
			local workspaces = row()
			local ws = workspaces[n]
			move(win, ws and ws.id or new_last(workspaces))
		end
	end

	local function usable_rect(m)
		local mw, mh = util.logical_size(m)
		local r = type(m.reserved) == "table" and m.reserved or {}
		local g = api.get_config("general.gaps_out")
		local gn = tonumber(g) or 0
		local function gap(side)
			return type(g) == "table" and (g[side] or 0) or gn
		end
		local b = tonumber(api.get_config("general.border_size")) or 0
		local gl, gt = gap("left"), gap("top")
		return math.floor(m.x + (r.left or 0) + gl + b),
			math.floor(m.y + (r.top or 0) + gt + b),
			math.max(100, math.floor(mw - (r.left or 0) - (r.right or 0) - gl - gap("right") - 2 * b)),
			math.max(100, math.floor(mh - (r.top or 0) - (r.bottom or 0) - gt - gap("bottom") - 2 * b))
	end

	-- Keeps a floating window within its monitor's usable window space (screen minus bar,
	-- outer gaps, and borders), shrinking and nudging it back in if needed.
	function S.clamp_floating(w, fallback_monitor)
		if w == nil or not w.floating or w.pinned or (w.fullscreen or 0) > 0 then
			return
		end
		local m = w.monitor or fallback_monitor
		if m == nil or type(w.size) ~= "table" or type(w.at) ~= "table" then
			return
		end
		local min_x, min_y, max_w, max_h = usable_rect(m)
		local nw = math.min(w.size.x, max_w)
		local nh = math.min(w.size.y, max_h)
		if nw < w.size.x or nh < w.size.y then
			api.dispatch(api.dsp.window.resize({ x = nw, y = nh, relative = false, window = w }))
		end
		local nx = math.max(min_x, math.min(w.at.x, min_x + max_w - nw))
		local ny = math.max(min_y, math.min(w.at.y, min_y + max_h - nh))
		if nx ~= w.at.x or ny ~= w.at.y then
			api.dispatch(api.dsp.window.move({ x = nx, y = ny, relative = false, window = w }))
		end
	end

	-- Toggles floating on the focused window only; newly floated windows resize to ~84%
	-- of the monitor's usable area and center within it (clear of the bar and outer gaps).
	function S.toggle_floating()
		local win = api.get_active_window()
		if win == nil or win.hidden or win.pinned then
			return
		end
		if win.floating then
			api.dispatch(api.dsp.window.float({ action = "disable", window = win }))
			return
		end
		api.dispatch(api.dsp.window.float({ action = "enable", window = win }))
		local m = win.monitor or (win.workspace and win.workspace.monitor)
		if m == nil then
			return
		end
		local min_x, min_y, max_w, max_h = usable_rect(m)
		local tw = math.min(max_w, math.max(640, math.floor(max_w * 0.84)))
		local th = math.min(max_h, math.max(420, math.floor(max_h * 0.84)))
		local nx = min_x + math.floor((max_w - tw) / 2)
		local ny = min_y + math.floor((max_h - th) / 2)
		api.dispatch(api.dsp.window.resize({ x = tw, y = th, relative = false, window = win }))
		api.dispatch(api.dsp.window.move({ x = nx, y = ny, relative = false, window = win }))
	end

	-- Takes `win` to the workspace beside its own on the same monitor, past the monitor's
	-- end to a new one; alone there, a new one would be the same place: it stays.
	function S.carry(win, dir)
		local current = win and win.workspace
		if current == nil or current.special or current.monitor == nil then
			return
		end
		local workspaces = row()
		local own, i = own_workspaces(workspaces, current.monitor.name, current.id)
		if i == nil then
			return
		end
		local beside = own[i + (dir == "left" and -1 or 1)]
		local id = beside and beside.id
		if id == nil and (current.windows or 0) > 1 then
			id = dir == "left" and new_first(workspaces, own[1].id) or next_free_id(workspaces)
		end
		if id ~= nil then
			api.dispatch(api.dsp.focus({ workspace = id }))
			api.dispatch(api.dsp.window.move({ workspace = id, window = win, follow = false }))
		end
	end

	return S
end

-- --- Live Hyprland wiring ----------------------------------------------------

local live = M.create({
	hl = hl,
	machine = util.machine,
	lid_closed = acpi_lid_closed,
	load_displays = function()
		return util.load_table("hypr/displays.lua")
	end,
})

live.init_rules()

local settling = 0
hl.on("monitor.added", function()
	live.place()
	settling = settling + 1
	local mine = settling
	hl.timer(function()
		if mine == settling then
			live.place()
			live.spread()
		end
	end, { timeout = 1000, type = "oneshot" })
end)

hl.on("monitor.removed", function()
	hl.timer(function()
		live.place()
		live.adopt_orphans()
		live.compact()
	end, { timeout = 100, type = "oneshot" })
	live.adopt_orphans()
	live.compact()
end)

hl.on("hyprland.start", function()
	hl.timer(function()
		live.place()
	end, { timeout = 1500, type = "oneshot" })
end)

hl.bind("switch:on:Lid Switch", function()
	live.place(true)
end, { locked = true })

hl.bind("switch:off:Lid Switch", function()
	live.wake(false, false)
end, { locked = true })

for _, event in ipairs({
	"workspace.active",
	"monitor.focused",
	"window.open",
	"window.destroy",
	"window.move_to_workspace",
}) do
	hl.on(event, function()
		live.sync_swipe()
	end)
end

for _, event in ipairs({
	"workspace.removed",
	"workspace.move_to_monitor",
}) do
	hl.on(event, function()
		live.compact()
	end)
end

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
		if x >= m.x and x < m.x + mw and y >= m.y and y < m.y + mh then
			return m
		end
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

return M
