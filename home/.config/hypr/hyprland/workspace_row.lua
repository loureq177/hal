-- Dynamic physical-order workspace row engine:
-- - Orders visible workspaces across active monitors by physical position and compacts IDs to 1..N.
-- - Allocates new workspace IDs at monitor/row edges without disrupting existing gaps.
-- - Snapshots workspace ownership to restore workspaces pulled onto reconnecting monitors and adopts orphans.

local NOWHERE = { x = math.huge, y = math.huge }

local M = {}

function M.create(ctx)
	---@type HL.API
	local api = ctx.api
	local PARKED_WS = ctx.PARKED_WS
	local is_live_monitor = ctx.is_live_monitor

	local syncing = false
	local ws_home, mon_state, known_monitors, pulled = {}, {}, {}, {}

	local R = {}

	function R.with_syncing(fn)
		local prev = syncing
		syncing = true
		local result = fn()
		syncing = prev
		return result
	end

	---@return HL.Workspace[]
	function R.list()
		local out = {}
		for _, ws in ipairs(api.get_workspaces()) do
			-- Not the closed panel's or a disabled monitor's: focus would go where nothing can be seen.
			if not ws.special and ws.id ~= nil and (ws.monitor == nil or is_live_monitor(ws.monitor)) then
				table.insert(out, ws)
			end
		end
		table.sort(out, function(a, b)
			local ma, mb = a.monitor or NOWHERE, b.monitor or NOWHERE
			if ma.x ~= mb.x then return ma.x < mb.x end
			if ma.y ~= mb.y then return ma.y < mb.y end
			return (a.id or 0) < (b.id or 0)
		end)
		return out
	end

	-- The row, and the place in it of the focused workspace; on a special workspace,
	-- of the one under it: leaving it goes on from there, as SUPER + 1..9 do.
	---@return HL.Workspace[], integer|nil
	function R.here()
		local win = api.get_active_window()
		local current = win and win.workspace
		if current == nil or current.special then current = api.get_active_workspace() end
		local workspaces = R.list()
		for i, ws in ipairs(workspaces) do
			if current ~= nil and ws.id == current.id then return workspaces, i end
		end
		return workspaces, nil
	end

	local function taken_ids()
		local used = {}
		for _, ws in ipairs(api.get_workspaces()) do
			if not ws.special and ws.id ~= nil then used[ws.id] = true end
		end
		return used
	end

	function R.next_free_id(workspaces)
		local used, id = taken_ids(), 1
		for _, ws in ipairs(workspaces) do
			if ws.id ~= nil and ws.id < PARKED_WS and ws.id >= id then id = ws.id + 1 end
		end
		while used[id] do id = id + 1 end
		return id
	end

	-- The id of a new workspace past the end of the row. Hyprland makes it on the focused
	-- monitor: the row's last one, or it would land in the middle of the row.
	function R.new_last(workspaces)
		local last = workspaces[#workspaces]
		if last ~= nil and last.monitor ~= nil then
			api.dispatch(api.dsp.focus({ monitor = last.monitor.name }))
		end
		return R.next_free_id(workspaces)
	end

	-- Workspaces belonging to monitor `name`, in row order, and the index of `ws_id` among them.
	---@param workspaces HL.Workspace[]
	---@param name string
	---@param ws_id integer|nil
	---@return HL.Workspace[], integer|nil
	function R.own(workspaces, name, ws_id)
		local own, idx = {}, nil
		for _, ws in ipairs(workspaces) do
			if ws.monitor ~= nil and ws.monitor.name == name then
				table.insert(own, ws)
				if ws_id ~= nil and ws.id == ws_id then idx = #own end
			end
		end
		return own, idx
	end

	---@param mon HL.Monitor|nil
	---@param workspaces HL.Workspace[]
	---@return HL.Workspace|nil
	function R.visible_of(mon, workspaces)
		if mon == nil then return nil end
		local active = mon.active_workspace
		if active ~= nil and not active.special then
			local live_ws = api.get_workspace(active.id)
			if live_ws ~= nil and live_ws.monitor ~= nil and live_ws.monitor.name == mon.name then return live_ws end
			if live_ws == nil and active.monitor ~= nil and active.monitor.name == mon.name then return active end
		end
		for _, ws in ipairs(workspaces) do
			if ws.monitor ~= nil and ws.monitor.name == mon.name then return ws end
		end
		return nil
	end

	-- A new id before the row's start, or before id `from`: shifts only the contiguous
	-- occupied run starting at `free` one id up (highest first) so existing gaps are reused.
	function R.new_first(workspaces, from)
		local free = from or (workspaces[1] and workspaces[1].id)
		if free == nil then return 1 end
		local used, top = taken_ids(), free
		while used[top] and top < PARKED_WS do top = top + 1 end
		if top >= PARKED_WS then return free end
		for id = top - 1, free, -1 do
			api.dispatch(api.dsp.workspace.change_id({ workspace = id, id = id + 1 }))
		end
		return free
	end

	-- Allocates a new workspace id before `own[1]` (left) or past `max_id` (right) on monitor `mon`.
	function R.new_on_monitor(workspaces, own, mon, dir)
		if mon ~= nil then api.dispatch(api.dsp.focus({ monitor = mon.name })) end
		if dir == "left" and own[1] ~= nil then return R.new_first(workspaces, own[1].id) end
		return R.next_free_id(workspaces)
	end

	-- Captures steady-state workspace ownership and active views for reconnect snapback.
	function R.snapshot(force)
		if syncing or pulled[1] ~= nil then return end
		local homes, states, known = {}, {}, {}
		for _, m in ipairs(api.get_monitors()) do
			if is_live_monitor(m, true) then
				if force ~= true and (m.active_workspace == nil or not known_monitors[m.name]) then return end
				known[m.name] = true
				if is_live_monitor(m) then states[m.name] = { ws = m.active_workspace, special = m.active_special_workspace } end
			end
		end
		for _, ws in ipairs(api.get_workspaces()) do
			if not ws.special and ws.id ~= nil and ws.monitor ~= nil and is_live_monitor(ws.monitor) then
				homes[ws.id] = ws.monitor.name
			end
		end
		ws_home, mon_state, known_monitors = homes, states, known
	end

	-- Compacts visible workspaces to 1..N in physical monitor row order, skipping ids locked by excluded monitors.
	function R.compact()
		if syncing or pulled[1] ~= nil then return end
		local workspaces = R.list()
		if workspaces[1] == nil then return end
		syncing = true
		local next_id, moves, used, in_row = 1, {}, taken_ids(), {}
		for _, ws in ipairs(workspaces) do in_row[ws.id] = true end
		for _, ws in ipairs(workspaces) do
			while used[next_id] and not in_row[next_id] do next_id = next_id + 1 end
			if ws.id ~= next_id then table.insert(moves, { from = ws.id, want = next_id }) end
			next_id = next_id + 1
		end
		local function move_id(from, to)
			used[from], used[to] = nil, true
			api.dispatch(api.dsp.workspace.change_id({ workspace = from, id = to }))
		end
		-- Direct moves first when the target is free (no temp ids in normal downward compaction).
		local remaining = {}
		for _, m in ipairs(moves) do
			if not used[m.want] then move_id(m.from, m.want) else table.insert(remaining, m) end
		end
		if remaining[1] ~= nil then
			local needed = {}
			for _, m in ipairs(remaining) do needed[m.want] = true end
			local tmp = 500
			for _, m in ipairs(remaining) do
				if needed[m.from] then
					while used[tmp] do tmp = tmp + 1 end
					move_id(m.from, tmp)
					m.from = tmp
				end
			end
			for _, m in ipairs(remaining) do
				if not used[m.want] then move_id(m.from, m.want) end
			end
		end
		syncing = false
		R.snapshot()
	end

	-- Live non-parked monitors indexed by name, plus the best target to adopt orphaned workspaces.
	function R.live_monitors(exclude_name)
		local by_name, target = {}, nil
		for _, m in ipairs(api.get_monitors()) do
			if is_live_monitor(m) and m.name ~= exclude_name then
				by_name[m.name] = m
				if target == nil or m.focused then target = m end
			end
		end
		return by_name, target
	end

	-- Collects matching non-special workspaces before dispatching: moving onto `target_name`
	-- destroys its previous empty workspace synchronously, expiring its userdata mid-iteration.
	function R.move_workspaces(pred, target_name, silent)
		local list = {}
		for _, ws in ipairs(api.get_workspaces()) do
			if ws.id ~= nil and not ws.special and pred(ws) then table.insert(list, ws) end
		end
		if list[1] == nil then return false end
		return R.with_syncing(function()
			local moved = false
			for _, ws in ipairs(list) do
				local id = ws.id
				if id ~= nil then
					api.dispatch(api.dsp.workspace.move({ workspace = id, monitor = target_name, silent = silent }))
					moved = true
				end
			end
			return moved
		end)
	end

	-- Records workspaces Hyprland pulls onto a connecting monitor (`m_lastMonitor` recovery).
	---@param ws HL.Workspace|nil
	function R.on_workspace_move(ws)
		local dst = ws ~= nil and ws.monitor or nil
		if ws ~= nil and ws.id ~= nil and not ws.special and dst ~= nil and is_live_monitor(dst)
			and (dst.active_workspace == nil or not known_monitors[dst.name]) then
			local src = ws_home[ws.id]
			if src ~= nil and src ~= dst.name then table.insert(pulled, { ws = ws, from = src, to = dst.name }) end
			return
		end
		R.snapshot()
	end

	-- Returns workspaces pulled onto a newly enabled/plugged monitor to their active monitors.
	function R.restore_pulled()
		if pulled[1] == nil then
			R.snapshot(true)
			return false
		end
		local batch, by_name, touched = pulled, R.live_monitors(), {}
		pulled = {}
		R.with_syncing(function()
			for _, p in ipairs(batch) do
				local ws, src_mon = p.ws, by_name[p.from]
				if src_mon ~= nil and ws.id ~= nil and ws.monitor ~= nil and ws.monitor.name == p.to then
					api.dispatch(api.dsp.workspace.move({ workspace = ws.id, monitor = p.from, silent = true }))
					touched[p.from] = src_mon
				end
			end
			for name, mon in pairs(touched) do
				local prev = mon_state[name]
				local pws, psp = prev and prev.ws, prev and prev.special
				if pws ~= nil and pws.id ~= nil and not pws.special and pws.monitor ~= nil and pws.monitor.name == name
					and (mon.active_workspace == nil or mon.active_workspace.id ~= pws.id) then
					if mon.set_workspace ~= nil then mon:set_workspace(pws) else api.dispatch(api.dsp.focus({ workspace = pws.id })) end
				end
				if psp ~= nil and psp.name ~= nil and mon.active_special_workspace == nil
					and mon.set_special_workspace ~= nil and api.get_workspace(psp.name) ~= nil then
					mon:set_special_workspace(psp)
				end
			end
		end)
		if next(touched) ~= nil then R.compact() end
		R.snapshot(true)
		return next(touched) ~= nil
	end

	-- Moves any non-special workspace orphaned by an unplugged monitor (ws.monitor == nil
	-- or pointing at a vanished output) onto an active monitor so SUPER+1..9 can focus it.
	function R.adopt_orphans()
		local by_name, target = R.live_monitors()
		if target == nil then return false end
		return R.move_workspaces(function(ws)
			return ws.id ~= PARKED_WS and (ws.monitor == nil or by_name[ws.monitor.name] == nil)
		end, target.name)
	end

	return R
end

return M
