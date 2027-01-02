-- 2D directional focus/throw navigation, single-monitor workspace stepping,
-- nth-workspace switching, drag-edge carry, and floating window sizing/clamping.

local util = require("hyprland.util")
local layout = require("hyprland.monitor_layout")

local ENTRY_SIDE = { left = "right", right = "left", up = "bottom", down = "top" }
local PRESELECT_DIR = { left = "r", right = "l", up = "b", down = "t" }

local M = {}

function M.create(ctx)
	---@type HL.API
	local api = ctx.api
	local is_live_monitor, row = ctx.is_live_monitor, ctx.row

	local N = {}

	-- Whether Hyprland's focus and swap find a window on that side: a tiled one past `win`'s
	-- edge and level with it. Not from a floating or fullscreen `win`; floating ones never count.
	local function anything_beyond(win, dir)
		if ENTRY_SIDE[dir] == nil or win == nil or win.workspace == nil or win.floating
			or (win.fullscreen or 0) > 0 or type(win.at) ~= "table" or type(win.size) ~= "table" then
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
				if past and level > 1 then return true end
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

	local function reference_point(win)
		if win ~= nil and type(win.at) == "table" and type(win.size) == "table" then
			return win.at.x + win.size.x / 2, win.at.y + win.size.y / 2
		end
		local c = api.get_cursor_pos and api.get_cursor_pos() or nil
		if c ~= nil then return c.x, c.y end
		return nil, nil
	end

	local function move(win, id)
		local target = api.get_workspace(id)
		local src_mon = win.monitor or (win.workspace and win.workspace.monitor)
		local dst_mon = target and target.monitor
		api.dispatch(api.dsp.window.move({ workspace = id, window = win }))
		if win.floating then
			local clamp_mon = dst_mon or win.monitor or (win.workspace and win.workspace.monitor)
			if clamp_mon ~= nil and (src_mon == nil or clamp_mon.name ~= src_mon.name) then
				N.clamp_floating(win, clamp_mon)
			end
		end
	end

	local function focus_workspace(id)
		api.dispatch(api.dsp.focus({ workspace = id }))
	end

	-- Resolves the next workspace (or neighbor monitor when it has none) in 2D direction `dir`,
	-- plus context for allocating a new workspace on an outer horizontal edge.
	local function resolve_target(win, dir)
		local workspaces, i = row.here()
		if i == nil then return nil end
		local current = workspaces[i]
		local mon = current.monitor
		local horiz = dir == "left" or dir == "right"
		local own, own_i = {}, nil
		if mon ~= nil then own, own_i = row.own(workspaces, mon.name, current.id) end
		---@type HL.Workspace|nil
		local target = (horiz and own_i ~= nil) and own[own_i + (dir == "left" and -1 or 1)] or nil
		local neighbor = nil
		if target == nil then
			local rx, ry = reference_point(win)
			neighbor = layout.neighbor_monitor(api.get_monitors(), is_live_monitor, mon, dir, rx, ry)
			if neighbor ~= nil then target = row.visible_of(neighbor, workspaces) end
		end
		return { target = target, neighbor = neighbor, horiz = horiz, workspaces = workspaces, current = current, own = own, mon = mon }
	end

	-- Outermost tiled window on `ws` along `side` ("left", "right", "top", "bottom").
	local function window_at_side(ws, side)
		local best, best_key, best_tie
		for _, w in ipairs(api.get_windows({ workspace = ws, mapped = true, floating = false })) do
			local at, sz = w.at, w.size
			if not w.hidden and type(at) == "table" and type(sz) == "table" then
				local horiz = side == "left" or side == "right"
				local key = (side == "right" and -(at.x + sz.x))
					or (side == "bottom" and -(at.y + sz.y))
					or (horiz and at.x or at.y)
				local tie = horiz and at.y or at.x
				if best == nil or key < best_key or (key == best_key and tie < best_tie) then
					best, best_key, best_tie = w, key, tie
				end
			end
		end
		return best
	end

	-- Focus in 2D: within workspace first; horizontally walks the monitor's own workspaces before
	-- crossing to the adjacent monitor in `dir`; vertically crosses directly to the monitor above/below;
	-- on an outer left/right edge creates a new workspace on the same monitor if non-empty.
	function N.focus(dir)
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
		if r == nil then return end
		if r.target ~= nil then
			local entry = not r.target.has_fullscreen and window_at_side(r.target, ENTRY_SIDE[dir]) or nil
			if entry ~= nil then
				if not r.target.visible then focus_workspace(r.target.id) end
				api.dispatch(api.dsp.focus({ window = entry }))
			else
				focus_workspace(r.target.id)
			end
		elseif r.neighbor ~= nil then
			api.dispatch(api.dsp.focus({ monitor = r.neighbor.name }))
		elseif r.horiz and (r.current.windows or 0) > 0 then
			focus_workspace(row.new_on_monitor(r.workspaces, r.own, r.mon, dir))
		end
	end

	-- Move window in 2D: swaps within workspace first; horizontally walks the monitor's own workspaces
	-- before crossing to an adjacent monitor; vertically throws to the monitor above/below;
	-- on an outer left/right edge creates a new workspace on the same monitor (if not alone).
	function N.throw(dir)
		local win = api.get_active_window()
		if anything_beyond(win, dir) then
			api.dispatch(api.dsp.window.swap({ direction = dir }))
			return
		end
		if win == nil then return end
		local r = resolve_target(win, dir)
		if r == nil then return end
		if r.target ~= nil then
			if not win.floating then
				local edge = window_at_side(r.target, ENTRY_SIDE[dir])
				if edge ~= nil then
					api.dispatch(api.dsp.focus({ window = edge }))
					if api.dsp.layout ~= nil then api.dispatch(api.dsp.layout("preselect " .. PRESELECT_DIR[dir])) end
				end
			end
			move(win, r.target.id)
		elseif r.neighbor ~= nil then
			move(win, row.new_on_monitor(r.workspaces, {}, r.neighbor, "right"))
		elseif r.horiz and (r.current.windows or 0) > 1 then
			move(win, row.new_on_monitor(r.workspaces, r.own, r.mon, dir))
		end
	end

	-- Steps along a single monitor's workspaces (defaulting to the focused monitor),
	-- creating a new workspace on that same monitor at either end when non-empty.
	function N.step(dir, monitor_name)
		local workspaces = row.list()
		local mon, current
		if monitor_name ~= nil and monitor_name ~= "" then
			mon = api.get_monitor(monitor_name)
			if mon == nil then return end
			current = row.visible_of(mon, workspaces)
		else
			local _, i = row.here()
			current = i and workspaces[i] or nil
			mon = current and current.monitor or nil
		end
		if mon == nil or current == nil then return end
		local own, i = row.own(workspaces, mon.name, current.id)
		if i == nil then return end
		local ws = own[i + (dir == "left" and -1 or 1)]
		if ws ~= nil then
			focus_workspace(ws.id)
		elseif (current.windows or 0) > 0 then
			focus_workspace(row.new_on_monitor(workspaces, own, mon, dir))
		end
	end

	function N.focus_nth(n)
		if row.adopt_orphans() then row.compact() end
		local workspaces = row.list()
		local ws = workspaces[n]
		focus_workspace(ws and ws.id or row.new_last(workspaces))
	end

	function N.send_nth(n)
		row.adopt_orphans()
		local win = api.get_active_window()
		if win ~= nil then
			local workspaces = row.list()
			local ws = workspaces[n]
			move(win, ws and ws.id or row.new_last(workspaces))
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
	---@param w HL.Window|nil
	---@param target_monitor HL.Monitor|nil
	function N.clamp_floating(w, target_monitor)
		if w == nil or not w.floating or w.pinned or (w.fullscreen or 0) > 0 then return end
		local m = target_monitor or w.monitor
		if m == nil or type(w.size) ~= "table" or type(w.at) ~= "table" then return end
		local min_x, min_y, max_w, max_h = usable_rect(m)
		local nw, nh = math.min(w.size.x, max_w), math.min(w.size.y, max_h)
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
	function N.toggle_floating()
		local win = api.get_active_window()
		if win == nil or win.hidden or win.pinned then return end
		if win.floating then
			api.dispatch(api.dsp.window.float({ action = "disable", window = win }))
			return
		end
		api.dispatch(api.dsp.window.float({ action = "enable", window = win }))
		local m = win.monitor or (win.workspace and win.workspace.monitor)
		if m == nil then return end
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
	---@param win HL.Window|nil
	---@param dir string
	function N.carry(win, dir)
		local current = win and win.workspace
		if current == nil or current.special or current.monitor == nil then return end
		local workspaces = row.list()
		local own, i = row.own(workspaces, current.monitor.name, current.id)
		if i == nil then return end
		local beside = own[i + (dir == "left" and -1 or 1)]
		local id = beside and beside.id
		if id == nil and (current.windows or 0) > 1 then
			id = dir == "left" and row.new_first(workspaces, own[1].id) or row.next_free_id(workspaces)
		end
		if id ~= nil then
			api.dispatch(api.dsp.focus({ workspace = id }))
			api.dispatch(api.dsp.window.move({ workspace = id, window = win, follow = false }))
		end
	end

	return N
end

return M
