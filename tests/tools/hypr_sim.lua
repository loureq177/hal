#!/usr/bin/env lua
-- 2000-step seeded deterministic state-machine simulator for hyprland/workspaces.lua + quickapps.lua.
-- Exercises spawn, close, move_monitor, fullscreen, special, drag_edge, unplug, plug, lid, stale_restore
-- and asserts compositor invariants after every step.
--
-- Usage: lua tests/tools/hypr_sim.lua REPO [--seed N] [--steps N]

local function parse_args(argv)
	local repo = argv[1]
	if not repo or repo == "" then
		io.stderr:write("usage: hypr_sim.lua REPO [--seed N] [--steps N]\n")
		os.exit(2)
	end
	local seed = tonumber(os.getenv("HAL_SIM_SEED")) or 1337
	local steps = 2000
	local i = 2
	while i <= #argv do
		if argv[i] == "--seed" and argv[i + 1] then
			seed = tonumber(argv[i + 1]) or seed
			i = i + 2
		elseif argv[i] == "--steps" and argv[i + 1] then
			steps = tonumber(argv[i + 1]) or steps
			i = i + 2
		else
			i = i + 1
		end
	end
	return repo, seed, steps
end

local repo, SEED, STEPS = parse_args(arg)

-- Portable 32-bit LCG PRNG (identical across Lua 5.1/5.3/5.4/LuaJIT).
local rng_state = SEED % 4294967296
local function rng_u32()
	rng_state = (rng_state * 1664525 + 1013904223) % 4294967296
	return rng_state
end
local function rng_int(lo, hi)
	if hi <= lo then
		return lo
	end
	return lo + (rng_u32() % (hi - lo + 1))
end
local function rng_pick(list)
	if #list == 0 then
		return nil
	end
	return list[rng_int(1, #list)]
end

-- Isolated temp config directory for local.lua, displays.lua, and apps/apps.lua.
local tmp_cfg = os.tmpname()
os.remove(tmp_cfg)
assert(os.execute(string.format("mkdir -p %q %q", tmp_cfg .. "/hypr", tmp_cfg .. "/apps")))

local function write_file(path, text)
	local f = assert(io.open(path, "w"))
	f:write(text)
	f:close()
end

write_file(
	tmp_cfg .. "/hypr/local.lua",
	[[return {
	laptop = { output = "desc:BuiltIn-14", mode = "1920x1080@60", scale = 1.25 },
	monitors = {
		{ output = "desc:External-27", mode = "2560x1440@60", position = "0x0", scale = 1, laptop = "2560x0" },
		{ output = "desc:External-24", mode = "1920x1080@60", position = "auto", scale = 1 },
	},
}
]]
)
write_file(tmp_cfg .. "/hypr/displays.lua", "return {}\n")
write_file(
	tmp_cfg .. "/apps/apps.lua",
	[[return {
	browser = { exec = "firefox" },
	specials = {
		term = { exe = "ghostty", class = "^com\\.mitchellh\\.ghostty$" },
		chat = { exe = "discord", class = "^vesktop$" },
		notes = { exe = "obsidian", class = "^obsidian$" },
	},
}
]]
)

local hypr_dir = repo .. "/home/.config/hypr"
package.path = tmp_cfg .. "/hypr/?.lua;" .. hypr_dir .. "/?.lua;" .. hypr_dir .. "/?/init.lua;" .. package.path

local sim = {
	lid_closed = false,
	now_ms = 0,
	next_win_id = 1,
	focus_seq = 1,
	cursor = { x = 100, y = 100 },
	exclusive_layer = false,
	monitors = {},
	monitor_rules = {},
	workspaces = {},
	windows = {},
	events = {},
	binds = {},
	timers = {},
	configs = { ["general.gaps_out"] = 12, ["general.border_size"] = 2, ["input.follow_mouse"] = 1 },
	dispatch_depth = 0,
	max_dispatch_depth = 0,
	step_dispatches = 0,
	trace = {},
	current_step = 0,
	current_op = "init",
}

local function cleanup()
	os.execute(string.format("rm -rf %q", tmp_cfg))
end

local function fail(msg)
	io.stderr:write(string.format("hypr_sim FAIL (seed=%d step=%d op=%s): %s\n", SEED, sim.current_step, sim.current_op, msg))
	io.stderr:write("recent ops:\n")
	for _, line in ipairs(sim.trace) do
		io.stderr:write("  " .. line .. "\n")
	end
	cleanup()
	os.exit(1)
end

local function record_trace(line)
	table.insert(sim.trace, line)
	if #sim.trace > 12 then
		table.remove(sim.trace, 1)
	end
end

-- Intercept XDG_CONFIG_HOME / XDG_RUNTIME_DIR and ACPI lid path so workspaces.lua uses simulated state.
local orig_getenv = os.getenv
os.getenv = function(name)
	if name == "XDG_CONFIG_HOME" then
		return tmp_cfg
	end
	if name == "XDG_RUNTIME_DIR" then
		return nil
	end
	return orig_getenv(name)
end

local orig_popen, orig_open = io.popen, io.open
local SIM_LID_PATH = "/sim/acpi/lid/state"
io.popen = function(cmd, mode)
	if type(cmd) == "string" and cmd:find("/proc/acpi/button/lid", 1, true) then
		return {
			read = function()
				return SIM_LID_PATH
			end,
			close = function() end,
		}
	end
	return orig_popen(cmd, mode)
end
io.open = function(path, mode)
	if path == SIM_LID_PATH then
		return {
			read = function()
				return sim.lid_closed and "state:      closed\n" or "state:      open\n"
			end,
			close = function() end,
		}
	end
	return orig_open(path, mode)
end

local function make_dsp_proxy(prefix)
	return setmetatable({}, {
		__index = function(_, key)
			local name = prefix and (prefix .. "." .. key) or key
			return setmetatable({ _name = name }, {
				__call = function(_, ...)
					return { kind = name, args = { ... } }
				end,
				__index = function(_, sub)
					return make_dsp_proxy(name)[sub]
				end,
			})
		end,
	})
end

local function logical_size(m)
	local s = m.scale or 1
	local snapped = math.floor(s * 120 + 0.5) / 120
	if snapped > 0 and math.abs(snapped - s) < 0.005 then
		s = snapped
	end
	local w = math.floor(m.width / s + 0.5)
	local h = math.floor(m.height / s + 0.5)
	if (m.transform or 0) % 2 == 1 then
		return h, w
	end
	return w, h
end

local function expire_obj(obj)
	if type(obj) ~= "table" then
		return
	end
	for k in pairs(obj) do
		obj[k] = nil
	end
end

local function remove_from(list, item)
	for i, v in ipairs(list) do
		if v == item then
			table.remove(list, i)
			return true
		end
	end
	return false
end

local function emit(ev, ...)
	local handlers = sim.events[ev]
	if not handlers then
		return
	end
	local args = { ... }
	for _, fn in ipairs(handlers) do
		local ok, err = xpcall(function()
			fn(table.unpack(args))
		end, debug.traceback)
		if not ok then
			fail(string.format("lua error in event '%s': %s", ev, tostring(err)))
		end
	end
end

local function enabled_monitors(include_parked)
	local out = {}
	for _, m in ipairs(sim.monitors) do
		if m.enabled ~= false and (include_parked or (m.x or 0) > -10000) then
			table.insert(out, m)
		end
	end
	return out
end

local function focused_monitor()
	for _, m in ipairs(sim.monitors) do
		if m.enabled ~= false and m.focused then
			return m
		end
	end
	local live = enabled_monitors(false)
	if live[1] then
		live[1].focused = true
		return live[1]
	end
	local all = enabled_monitors(true)
	if all[1] then
		all[1].focused = true
		return all[1]
	end
	return nil
end

local function set_focused_monitor(target)
	if not target then
		return
	end
	for _, m in ipairs(sim.monitors) do
		m.focused = (m == target)
	end
end

local function find_monitor(key)
	if not key then
		return nil
	end
	for _, m in ipairs(sim.monitors) do
		if m.name == key or (m.description and ("desc:" .. m.description) == key) then
			return m
		end
	end
	return nil
end

local function find_workspace(key)
	if type(key) == "number" then
		for _, ws in ipairs(sim.workspaces) do
			if not ws.special and ws.id == key then
				return ws
			end
		end
		return nil
	end
	if type(key) == "string" then
		for _, ws in ipairs(sim.workspaces) do
			if ws.name == key then
				return ws
			end
		end
	end
	return nil
end

local function recount_workspaces()
	for _, ws in ipairs(sim.workspaces) do
		ws.windows = 0
		ws.is_empty = true
	end
	for _, w in ipairs(sim.windows) do
		if w.workspace and w.workspace.id ~= nil then
			w.workspace.windows = (w.workspace.windows or 0) + 1
			w.workspace.is_empty = false
		end
	end
end

local function next_free_ws_id()
	local used = {}
	for _, ws in ipairs(sim.workspaces) do
		if not ws.special and ws.id then
			used[ws.id] = true
		end
	end
	local id = 1
	while used[id] do
		id = id + 1
	end
	return id
end

local function create_workspace(id_or_name, mon)
	local is_special = type(id_or_name) == "string" and id_or_name:sub(1, 8) == "special:"
	local ws
	if is_special then
		local existing = find_workspace(id_or_name)
		if existing then
			return existing, false
		end
		ws = {
			id = -100 - #sim.workspaces,
			name = id_or_name,
			monitor = mon,
			windows = 0,
			special = true,
			is_empty = true,
		}
	else
		local id = tonumber(id_or_name) or next_free_ws_id()
		local existing = find_workspace(id)
		if existing then
			return existing, false
		end
		ws = {
			id = id,
			name = tostring(id),
			monitor = mon,
			windows = 0,
			special = false,
			is_empty = true,
		}
	end
	table.insert(sim.workspaces, ws)
	return ws, true
end

local function is_active_anywhere(ws)
	for _, m in ipairs(sim.monitors) do
		if m.active_workspace == ws or m.active_special_workspace == ws then
			return true
		end
	end
	return false
end

local function prune_empty_workspaces()
	recount_workspaces()
	local removed = {}
	for i = #sim.workspaces, 1, -1 do
		local ws = sim.workspaces[i]
		if ws.windows == 0 and not is_active_anywhere(ws) then
			table.remove(sim.workspaces, i)
			table.insert(removed, ws)
		end
	end
	for _, ws in ipairs(removed) do
		local was_special = ws.special
		expire_obj(ws)
		if not was_special then
			emit("workspace.removed")
		end
	end
end

local function ensure_monitor_active_workspace(m)
	if m.enabled == false then
		return
	end
	if m.active_workspace and m.active_workspace.id ~= nil and not m.active_workspace.special and m.active_workspace.monitor == m then
		return
	end
	for _, ws in ipairs(sim.workspaces) do
		if not ws.special and ws.monitor == m then
			m.active_workspace = ws
			return
		end
	end
	local ws = create_workspace(next_free_ws_id(), m)
	m.active_workspace = ws
end

local function active_window_on(ws)
	local best
	for _, w in ipairs(sim.windows) do
		if w.mapped and w.workspace == ws then
			if best == nil or (w.focus_history_id or 999999) < (best.focus_history_id or 999999) then
				best = w
			end
		end
	end
	return best
end

local function focus_window_obj(w)
	if not w or w.address == nil then
		return
	end
	sim.focus_seq = sim.focus_seq + 1
	w.focus_history_id = 0
	for _, other in ipairs(sim.windows) do
		if other ~= w then
			other.focus_history_id = (other.focus_history_id or 0) + 1
		end
	end
	sim.active_window = w
	local ws = w.workspace
	if ws and ws.monitor then
		set_focused_monitor(ws.monitor)
		if ws.special then
			ws.monitor.active_special_workspace = ws
		else
			ws.monitor.active_workspace = ws
		end
	end
end

local function resolve_window_arg(arg_win)
	if type(arg_win) == "table" then
		return arg_win.address ~= nil and arg_win or nil
	end
	if type(arg_win) == "string" then
		local addr = arg_win:gsub("^address:", "")
		for _, w in ipairs(sim.windows) do
			if w.address == addr then
				return w
			end
		end
	end
	return sim.active_window
end

local function parse_mode(mode_str, m)
	if type(mode_str) ~= "string" then
		return
	end
	local w, h = mode_str:match("^(%d+)x(%d+)")
	if w and h then
		m.width, m.height = tonumber(w), tonumber(h)
	end
end

local function auto_position_for(target)
	local right = 0
	for _, m in ipairs(sim.monitors) do
		if m ~= target and m.enabled ~= false and (m.x or 0) > -10000 then
			local mw = logical_size(m)
			right = math.max(right, (m.x or 0) + mw)
		end
	end
	return right, 0
end

local function handle_monitor_rule(spec)
	if type(spec) ~= "table" or not spec.output or spec.output == "" then
		return
	end
	sim.monitor_rules[spec.output] = spec
	local m = find_monitor(spec.output)
	if not m then
		return
	end
	if spec.disabled == true then
		m.enabled = false
		m.focused = false
		return
	end
	m.enabled = true
	if spec.scale then
		m.scale = spec.scale
	end
	if spec.transform ~= nil then
		m.transform = spec.transform
	end
	parse_mode(spec.mode, m)
	if type(spec.position) == "string" then
		local x, y = spec.position:match("^(-?%d+)x(-?%d+)$")
		if x and y then
			m.x, m.y = tonumber(x), tonumber(y)
		elseif spec.position == "auto" then
			m.x, m.y = auto_position_for(m)
		end
	end
	ensure_monitor_active_workspace(m)
end

local function handle_dispatch(cmd)
	if type(cmd) ~= "table" then
		return
	end
	sim.dispatch_depth = sim.dispatch_depth + 1
	sim.step_dispatches = sim.step_dispatches + 1
	if sim.dispatch_depth > sim.max_dispatch_depth then
		sim.max_dispatch_depth = sim.dispatch_depth
	end
	if sim.dispatch_depth > 8 then
		fail("hl.dispatch recursion depth exceeded 8 (" .. sim.dispatch_depth .. ")")
	end
	if sim.step_dispatches > 64 then
		fail("hl.dispatch storm exceeded 64 dispatches in one step (" .. cmd.kind .. ")")
	end

	local ok, err = xpcall(function()
		local kind, a = cmd.kind, cmd.args and cmd.args[1] or {}
		if kind == "focus" then
			if a.monitor then
				local m = find_monitor(a.monitor)
				if m and m.enabled ~= false then
					set_focused_monitor(m)
					if m.active_special_workspace then
						sim.active_window = active_window_on(m.active_special_workspace)
					else
						sim.active_window = active_window_on(m.active_workspace)
					end
				end
			elseif a.workspace ~= nil then
				local ws = find_workspace(a.workspace)
				local fm = focused_monitor()
				if not ws and fm then
					ws = create_workspace(a.workspace, fm)
				end
				if ws then
					local m = ws.monitor or fm
					if m and m.enabled ~= false then
						ws.monitor = m
						set_focused_monitor(m)
						m.active_workspace = ws
						sim.active_window = active_window_on(ws)
						prune_empty_workspaces()
						emit("workspace.active", ws)
					end
				end
			elseif a.window then
				local w = resolve_window_arg(a.window)
				if w then
					focus_window_obj(w)
				end
			elseif a.direction then
				local cur = sim.active_window
				if cur and cur.workspace then
					for _, w in ipairs(sim.windows) do
						if w ~= cur and w.workspace == cur.workspace and w.mapped then
							focus_window_obj(w)
							break
						end
					end
				end
			end
		elseif kind == "workspace.change_id" then
			local ws = find_workspace(a.workspace)
			if ws and not ws.special and type(a.id) == "number" then
				ws.id = a.id
				ws.name = tostring(a.id)
			end
		elseif kind == "workspace.move" then
			local ws = find_workspace(a.workspace)
			local dst = find_monitor(a.monitor)
			if ws and dst and dst.enabled ~= false then
				local src = ws.monitor
				ws.monitor = dst
				for _, w in ipairs(sim.windows) do
					if w.workspace == ws then
						w.monitor = dst
					end
				end
				local prev_dst_active = dst.active_workspace
				if not a.silent or prev_dst_active == nil or prev_dst_active.windows == 0 then
					dst.active_workspace = ws
				end
				if src and src ~= dst and src.active_workspace == ws then
					src.active_workspace = nil
					ensure_monitor_active_workspace(src)
				end
				if dst.active_workspace == ws and prev_dst_active and prev_dst_active ~= ws and prev_dst_active.windows == 0 then
					-- Hyprland destroys the previous empty workspace synchronously, expiring its userdata.
					remove_from(sim.workspaces, prev_dst_active)
					expire_obj(prev_dst_active)
				end
				prune_empty_workspaces()
				emit("workspace.move_to_monitor", ws)
			end
		elseif kind == "workspace.toggle_special" then
			local name = tostring(a or "")
			local fm = focused_monitor()
			if fm and name ~= "" then
				local full = "special:" .. name
				if fm.active_special_workspace and fm.active_special_workspace.name == full then
					fm.active_special_workspace = nil
					sim.active_window = active_window_on(fm.active_workspace)
				else
					for _, m in ipairs(sim.monitors) do
						if m.active_special_workspace and m.active_special_workspace.name == full then
							m.active_special_workspace = nil
						end
					end
					local sp, created = create_workspace(full, fm)
					sp.monitor = fm
					fm.active_special_workspace = sp
					for _, w in ipairs(sim.windows) do
						if w.workspace == sp then
							w.monitor = fm
						end
					end
					sim.active_window = active_window_on(sp) or sim.active_window
					if created then
						emit("workspace.created", sp)
					end
				end
			end
		elseif kind == "window.move" then
			local w = resolve_window_arg(a.window)
			if not w then
				return
			end
			if a.x ~= nil and a.y ~= nil then
				w.at = { x = a.x, y = a.y }
			elseif a.workspace ~= nil then
				local fm = focused_monitor()
				local dst = find_workspace(a.workspace)
				if not dst and fm then
					dst = create_workspace(a.workspace, fm)
				end
				if dst then
					w.workspace = dst
					w.monitor = dst.monitor or fm
					if dst.monitor and not dst.special then
						w.at = { x = dst.monitor.x + 20, y = dst.monitor.y + 40 }
					end
					recount_workspaces()
					if a.follow ~= false and not dst.special and dst.monitor then
						set_focused_monitor(dst.monitor)
						dst.monitor.active_workspace = dst
						focus_window_obj(w)
					end
					prune_empty_workspaces()
				end
			end
		elseif kind == "window.resize" then
			local w = resolve_window_arg(a.window)
			if w and a.x and a.y then
				w.size = { x = a.x, y = a.y }
			end
		elseif kind == "window.float" then
			local w = resolve_window_arg(a.window)
			if w then
				if a.action == "enable" then
					w.floating = true
				elseif a.action == "disable" then
					w.floating = false
				else
					w.floating = not w.floating
				end
				emit("window.update_state", w, { float = true })
			end
		elseif kind == "window.close" then
			local w = resolve_window_arg(a.window)
			if w then
				remove_from(sim.windows, w)
				if sim.active_window == w then
					sim.active_window = nil
				end
				expire_obj(w)
				prune_empty_workspaces()
			end
		elseif kind == "window.set_prop" then
			local w = resolve_window_arg(a.window)
			if w and a.prop == "no_anim" then
				w.no_anim = (a.value == "1")
			end
		elseif kind == "dpms" then
			for _, m in ipairs(sim.monitors) do
				if not a.monitor or m.name == a.monitor then
					m.dpms_status = (a.action == "on")
				end
			end
		elseif kind == "cursor.move" then
			if a.x and a.y then
				sim.cursor = { x = a.x, y = a.y }
			end
		end
	end, debug.traceback)

	sim.dispatch_depth = sim.dispatch_depth - 1
	if not ok then
		fail("lua error in hl.dispatch: " .. tostring(err))
	end
end

_G.hl = {
	dsp = make_dsp_proxy(nil),
	config = function(tbl)
		if type(tbl) == "table" and type(tbl.input) == "table" and tbl.input.follow_mouse ~= nil then
			sim.configs["input.follow_mouse"] = tbl.input.follow_mouse
		end
	end,
	get_config = function(key)
		return sim.configs[key]
	end,
	env = function() end,
	exec_cmd = function() end,
	bind = function(spec, fn)
		sim.binds[spec] = fn
		return { set_enabled = function() end, is_enabled = function() return true end }
	end,
	define_submap = function() end,
	window_rule = function() end,
	layer_rule = function() end,
	workspace_rule = function() end,
	animation = function() end,
	curve = function() end,
	gesture = function() end,
	monitor = handle_monitor_rule,
	on = function(ev, fn)
		sim.events[ev] = sim.events[ev] or {}
		table.insert(sim.events[ev], fn)
	end,
	timer = function(fn, opts)
		opts = opts or {}
		local timeout = tonumber(opts.timeout) or 1
		local t = {
			fn = fn,
			timeout = timeout,
			repeat_mode = opts.type == "repeat",
			enabled = true,
			next_at = sim.now_ms + timeout,
		}
		function t:set_enabled(v)
			self.enabled = not not v
			if self.enabled then
				self.next_at = sim.now_ms + self.timeout
			end
		end
		function t:is_enabled()
			return self.enabled
		end
		table.insert(sim.timers, t)
		return t
	end,
	dispatch = handle_dispatch,
	get_monitors = function(opts)
		if type(opts) == "table" and opts.all then
			local out = {}
			for i, m in ipairs(sim.monitors) do
				out[i] = m
			end
			return out
		end
		return enabled_monitors(true)
	end,
	get_monitor = find_monitor,
	get_monitor_at_cursor = function()
		for _, m in ipairs(enabled_monitors(false)) do
			local mw, mh = logical_size(m)
			if sim.cursor.x >= m.x and sim.cursor.x < m.x + mw and sim.cursor.y >= m.y and sim.cursor.y < m.y + mh then
				return m
			end
		end
		return focused_monitor()
	end,
	get_workspaces = function()
		local out = {}
		for i, ws in ipairs(sim.workspaces) do
			out[i] = ws
		end
		return out
	end,
	get_workspace = find_workspace,
	get_active_workspace = function()
		local fm = focused_monitor()
		return fm and fm.active_workspace or nil
	end,
	get_active_special_workspace = function()
		local fm = focused_monitor()
		return fm and fm.active_special_workspace or nil
	end,
	get_windows = function(filter)
		local out = {}
		for _, w in ipairs(sim.windows) do
			local keep = true
			if type(filter) == "table" then
				if filter.mapped ~= nil and w.mapped ~= filter.mapped then
					keep = false
				end
				if filter.floating ~= nil and w.floating ~= filter.floating then
					keep = false
				end
				if filter.workspace ~= nil then
					if type(filter.workspace) == "string" then
						keep = keep and w.workspace ~= nil and w.workspace.name == filter.workspace
					elseif type(filter.workspace) == "table" then
						keep = keep and w.workspace == filter.workspace
					end
				end
			end
			if keep then
				table.insert(out, w)
			end
		end
		return out
	end,
	get_active_window = function()
		return sim.active_window
	end,
	get_layers = function()
		if sim.exclusive_layer then
			return { { namespace = "quickshell", keyboard_interactivity = 1 } }
		end
		return {}
	end,
	get_cursor_pos = function()
		return { x = sim.cursor.x, y = sim.cursor.y }
	end,
}

-- Seed initial 2-monitor desktop (DP-1 @ 1.0 + eDP-1 @ 1.25).
local function mk_monitor(name, desc, x, y, w, h, scale, focused)
	local m = {
		name = name,
		description = desc,
		x = x,
		y = y,
		width = w,
		height = h,
		scale = scale,
		transform = 0,
		enabled = true,
		dpms_status = true,
		focused = focused or false,
		reserved = { top = 34, right = 0, bottom = 0, left = 0 },
	}
	function m:set_workspace(ws)
		if type(ws) == "table" and ws.id ~= nil and not ws.special then
			self.active_workspace = ws
			prune_empty_workspaces()
		end
	end
	function m:set_special_workspace(sp)
		self.active_special_workspace = sp
	end
	table.insert(sim.monitors, m)
	ensure_monitor_active_workspace(m)
	return m
end

mk_monitor("DP-1", "External-27", 0, 0, 2560, 1440, 1.0, true)
mk_monitor("eDP-1", "BuiltIn-14", 2560, 0, 1920, 1080, 1.25, false)

local workspaces = require("hyprland.workspaces")
local quickapps = require("hyprland.quickapps")

local function advance_timers(delta_ms)
	local target = sim.now_ms + delta_ms
	local safety = 0
	while true do
		safety = safety + 1
		if safety > 200 then
			fail("timer storm (>200 timer fires in single advance)")
		end
		local earliest, idx
		for i, t in ipairs(sim.timers) do
			if t.enabled and t.next_at <= target then
				if earliest == nil or t.next_at < earliest.next_at then
					earliest, idx = t, i
				end
			end
		end
		if not earliest then
			break
		end
		sim.now_ms = earliest.next_at
		if earliest.repeat_mode then
			earliest.next_at = sim.now_ms + earliest.timeout
		else
			earliest.enabled = false
			table.remove(sim.timers, idx)
		end
		local ok, err = xpcall(earliest.fn, debug.traceback)
		if not ok then
			fail("lua error in timer callback: " .. tostring(err))
		end
	end
	sim.now_ms = target
end

local function rects_overlap(a, b)
	return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
end

local function rects_touch(a, b)
	return ((a.x + a.w == b.x or b.x + b.w == a.x) and a.y < b.y + b.h and b.y < a.y + a.h)
		or ((a.y + a.h == b.y or b.y + b.h == a.y) and a.x < b.x + b.w and b.x < a.x + a.w)
end

local function check_invariants()
	-- 1. Live non-parked monitors: at least 1 visible if any exist, zero overlap, connected layout.
	local live_mons = enabled_monitors(false)
	local live_by_name = {}
	local rects = {}
	for _, m in ipairs(live_mons) do
		live_by_name[m.name] = m
		local mw, mh = logical_size(m)
		table.insert(rects, { name = m.name, x = m.x, y = m.y, w = mw, h = mh })
	end
	if #sim.monitors > 0 and #live_mons == 0 then
		fail("all monitors invisible/disabled/parked")
	end
	for i = 1, #rects - 1 do
		for j = i + 1, #rects do
			if rects_overlap(rects[i], rects[j]) then
				fail(string.format("overlapping monitors: %s(%d,%d %dx%d) and %s(%d,%d %dx%d)",
					rects[i].name, rects[i].x, rects[i].y, rects[i].w, rects[i].h,
					rects[j].name, rects[j].x, rects[j].y, rects[j].w, rects[j].h))
			end
		end
	end
	if #rects >= 2 then
		local seen, queue, count, head = { [1] = true }, { 1 }, 1, 1
		while head <= #queue do
			local cur = rects[queue[head]]
			head = head + 1
			for j = 1, #rects do
				if not seen[j] and rects_touch(cur, rects[j]) then
					seen[j] = true
					count = count + 1
					table.insert(queue, j)
				end
			end
		end
		if count ~= #rects then
			local parts = {}
			for _, r in ipairs(rects) do
				table.insert(parts, string.format("%s(%d,%d %dx%d)", r.name, r.x, r.y, r.w, r.h))
			end
			fail("monitor layout has disconnected gap/island: " .. table.concat(parts, ", "))
		end
	end

	-- 2. Foreign active workspace check: every live monitor's active_workspace belongs to it.
	local ws_set = {}
	for _, ws in ipairs(sim.workspaces) do
		ws_set[ws] = true
	end
	for _, m in ipairs(live_mons) do
		local aw = m.active_workspace
		if aw == nil or not ws_set[aw] or aw.id == nil or aw.special then
			fail("monitor " .. m.name .. " has nil/expired/special active_workspace")
		end
		if aw.monitor == nil or aw.monitor.name ~= m.name then
			fail(string.format("foreign active_workspace on %s: ws %s belongs to %s",
				m.name, tostring(aw.id), tostring(aw.monitor and aw.monitor.name)))
		end
	end

	-- 3. Zero disappearing / orphaned windows: every tracked window sits on an existing workspace on a live monitor.
	for _, w in ipairs(sim.windows) do
		if w.address == nil then
			fail("expired window left in sim.windows")
		end
		if w.workspace == nil or not ws_set[w.workspace] or w.workspace.id == nil then
			fail("orphaned window " .. tostring(w.address) .. " on missing/expired workspace")
		end
		if not w.workspace.special then
			if w.workspace.monitor == nil or live_by_name[w.workspace.monitor.name] == nil then
				fail(string.format("window %s stranded on dead/parked monitor %s (ws=%s)",
					tostring(w.address), tostring(w.workspace.monitor and w.workspace.monitor.name), tostring(w.workspace.id)))
			end
		end
	end

	-- 4. No gaps after compaction: visible non-special workspaces on live monitors form contiguous 1..N.
	local visible_ids = {}
	for _, ws in ipairs(sim.workspaces) do
		if not ws.special and ws.monitor and live_by_name[ws.monitor.name] then
			if ws.id == 999 then
				fail("PARKED_WS (999) leaked onto live monitor " .. ws.monitor.name)
			end
			table.insert(visible_ids, ws.id)
		end
	end
	table.sort(visible_ids)
	for i, id in ipairs(visible_ids) do
		if id ~= i then
			fail(string.format("workspace compaction gap/dup: expected %d got %d (ids=%s)",
				i, id, table.concat(visible_ids, ",")))
		end
	end

	-- 5. No window permanently stuck with no_anim=true after timers drain (HAL-173/HAL-212).
	for _, w in ipairs(sim.windows) do
		if w.no_anim then
			fail("window " .. tostring(w.address) .. " stuck with no_anim=true after handoff timer drained")
		end
	end
end

-- Event generators matching the 10 required classes.
local SPECIAL_NAMES = { "term", "chat", "notes" }
local APP_CLASSES = { "firefox", "com.mitchellh.ghostty", "vesktop", "obsidian", "code", "chromium" }
local DIRS = { "left", "right", "up", "down" }

local function op_spawn()
	if #sim.windows >= 14 then
		return
	end
	local fm = focused_monitor()
	if not fm then
		return
	end
	local cls = rng_pick(APP_CLASSES)
	local on_special = fm.active_special_workspace ~= nil and rng_int(1, 3) == 1
	local ws = on_special and fm.active_special_workspace or fm.active_workspace
	local mw, mh = logical_size(fm)
	local floating = rng_int(1, 4) == 1
	local w = {
		address = string.format("0x%x", 0x1000 + sim.next_win_id),
		class = cls,
		title = cls .. "-" .. sim.next_win_id,
		workspace = ws,
		monitor = fm,
		mapped = true,
		hidden = false,
		pinned = false,
		floating = floating,
		fullscreen = 0,
		at = { x = fm.x + rng_int(10, math.max(10, mw - 200)), y = fm.y + rng_int(40, math.max(40, mh - 200)) },
		size = { x = rng_int(300, 900), y = rng_int(250, 700) },
		tags = (not on_special and fm.active_special_workspace ~= nil and rng_int(1, 2) == 1) and { "under-special" } or {},
	}
	sim.next_win_id = sim.next_win_id + 1
	table.insert(sim.windows, w)
	recount_workspaces()
	focus_window_obj(w)
	emit("window.open_early", w)
	emit("window.open", w)
	if w.floating then
		emit("window.update_state", w, { float = true })
	end
end

local function op_close()
	local w = rng_pick(sim.windows)
	if not w then
		return
	end
	handle_dispatch(hl.dsp.window.close({ window = w }))
	if sim.active_window == nil then
		local fm = focused_monitor()
		if fm then
			sim.active_window = active_window_on(fm.active_workspace)
		end
	end
end

local function op_move_monitor()
	local kind = rng_int(1, 7)
	local dir = rng_pick(DIRS)
	if kind == 1 then
		workspaces.focus(dir)
	elseif kind == 2 then
		workspaces.throw(dir)
	elseif kind == 3 then
		workspaces.step(rng_pick({ "left", "right" }))
	elseif kind == 4 then
		workspaces.focus_nth(rng_int(1, 5))
	elseif kind == 5 then
		workspaces.send_nth(rng_int(1, 5))
	elseif kind == 6 then
		workspaces.toggle_floating()
	else
		local live = enabled_monitors(false)
		if #live >= 2 then
			local target = rng_pick(live)
			local live_ws = {}
			for _, ws in ipairs(sim.workspaces) do
				if not ws.special and ws.monitor and (ws.monitor.x or 0) > -10000 and ws.monitor.enabled ~= false and ws.monitor ~= target then
					table.insert(live_ws, ws)
				end
			end
			local ws = rng_pick(live_ws)
			if ws then
				handle_dispatch(hl.dsp.workspace.move({ workspace = ws.id, monitor = target.name }))
			end
		end
	end
end

local function op_fullscreen()
	local w = sim.active_window or rng_pick(sim.windows)
	if not w then
		return
	end
	w.fullscreen = (w.fullscreen == 0) and rng_pick({ 1, 2 }) or 0
	workspaces.focus(rng_pick(DIRS))
end

local function op_special()
	local name = rng_pick(SPECIAL_NAMES)
	local act = rng_int(1, 4)
	sim.exclusive_layer = (rng_int(1, 5) == 1)
	if act == 1 then
		local live = enabled_monitors(false)
		local mon = rng_int(1, 2) == 1 and rng_pick(live) or nil
		quickapps.toggle(name, mon and mon.name or nil)
	elseif act == 2 then
		quickapps.show(name)
	elseif act == 3 then
		quickapps.toggle_last()
	else
		-- Direct swipe away from active special via workspace.active event.
		local fm = focused_monitor()
		if fm and fm.active_workspace then
			emit("workspace.active", fm.active_workspace)
		end
	end
	sim.exclusive_layer = false
end

local function op_drag_edge()
	local fm = focused_monitor()
	if not fm or not sim.active_window then
		return
	end
	local mw = logical_size(fm)
	local side = rng_pick({ "left", "right" })
	sim.cursor = { x = side == "left" and fm.x or (fm.x + mw - 1), y = fm.y + 200 }
	workspaces.drag_toggled()
	advance_timers(450)
	workspaces.drag_toggled()
end

local function op_unplug()
	local externals = {}
	for _, m in ipairs(sim.monitors) do
		if m.name ~= "eDP-1" then
			table.insert(externals, m)
		end
	end
	if #externals == 0 then
		return
	end
	local gone = rng_pick(externals)
	remove_from(sim.monitors, gone)
	-- Orphan any workspaces that belonged to the unplugged monitor.
	for _, ws in ipairs(sim.workspaces) do
		if ws.monitor == gone then
			ws.monitor = nil
		end
	end
	for _, w in ipairs(sim.windows) do
		if w.monitor == gone then
			w.monitor = nil
		end
	end
	if gone.focused then
		local rem = enabled_monitors(false)
		if rem[1] then
			set_focused_monitor(rem[1])
		end
	end
	emit("monitor.removed")
end

local EXTERNAL_SPECS = {
	{ name = "DP-1", desc = "External-27", w = 2560, h = 1440, scale = 1.0 },
	{ name = "HDMI-A-1", desc = "External-24", w = 1920, h = 1080, scale = 1.0 },
}

local function op_plug()
	local missing = {}
	for _, spec in ipairs(EXTERNAL_SPECS) do
		if not find_monitor(spec.name) then
			table.insert(missing, spec)
		end
	end
	if #missing == 0 then
		return
	end
	local spec = rng_pick(missing)
	-- Apply any registered monitor rule's scale/transform (as Hyprland does on plug),
	-- while deliberately injecting overlapping (0,0) or gapped (9000,0) coordinates to stress pack_layout.
	local rule_spec = sim.monitor_rules["desc:" .. spec.desc] or sim.monitor_rules[spec.name]
	local bad_x = rng_pick({ 0, 0, 9000, 2560 })
	local m = mk_monitor(spec.name, spec.desc, bad_x, 0, spec.w, spec.h, (rule_spec and rule_spec.scale) or spec.scale, false)
	if rule_spec and rule_spec.transform ~= nil then
		m.transform = rule_spec.transform
	end
	emit("monitor.added")
end

local function op_lid()
	sim.lid_closed = not sim.lid_closed
	if sim.lid_closed then
		if sim.binds["switch:on:Lid Switch"] then
			sim.binds["switch:on:Lid Switch"]()
		end
	else
		if sim.binds["switch:off:Lid Switch"] then
			sim.binds["switch:off:Lid Switch"]()
		end
	end
end

local function op_stale_restore()
	-- Write stale/overlapping, rotated, or all-disabled displays.lua, then trigger forget/place.
	local mode = rng_int(1, 5)
	if mode == 1 then
		write_file(
			tmp_cfg .. "/hypr/displays.lua",
			'return { ["desc:External-27"] = { position = "0x0", scale = 1 }, ["desc:BuiltIn-14"] = { position = "100x0", scale = 1.25 } }\n'
		)
	elseif mode == 2 then
		write_file(
			tmp_cfg .. "/hypr/displays.lua",
			'return { ["layout:desc:BuiltIn-14|desc:External-27"] = { ["desc:External-27"] = "0x0", ["desc:BuiltIn-14"] = "2560x0" } }\n'
		)
	elseif mode == 3 then
		write_file(
			tmp_cfg .. "/hypr/displays.lua",
			'return { ["desc:External-27"] = { mode = "2560x1440@60", scale = 1.5, transform = 1 }, ["desc:BuiltIn-14"] = { scale = 1.25 } }\n'
		)
	elseif mode == 4 then
		write_file(
			tmp_cfg .. "/hypr/displays.lua",
			'return { ["desc:External-27"] = { disabled = true }, ["desc:External-24"] = { disabled = true }, ["desc:BuiltIn-14"] = { disabled = true } }\n'
		)
	else
		write_file(tmp_cfg .. "/hypr/displays.lua", "return {}\n")
	end
	-- Apply the updated displays.lua across monitors (simulating Settings save / hyprctl reload).
	for _, out in ipairs({ "desc:External-27", "desc:BuiltIn-14", "desc:External-24" }) do
		workspaces.forget(out)
	end
end

local function op_disable_enable()
	local live = enabled_monitors(false)
	if #live < 2 then
		return
	end
	local victim = rng_pick(live)
	local keeper = nil
	for _, m in ipairs(live) do
		if m ~= victim then
			keeper = m
			break
		end
	end
	if not keeper then
		return
	end
	local out = victim.description and ("desc:" .. victim.description) or victim.name
	local raw_mode = rng_int(1, 2) == 1
	local tagged = {}
	if raw_mode then
		-- Model raw disable (e.g. hyprctl/unplug): Hyprland moves victim's workspaces to keeper and tags m_lastMonitor.
		victim.enabled, victim.focused = false, false
		for _, ws in ipairs(sim.workspaces) do
			if not ws.special and ws.monitor == victim and ws.windows > 0 then
				ws.monitor = keeper
				for _, w in ipairs(sim.windows) do
					if w.workspace == ws then w.monitor = keeper end
				end
				tagged[ws] = true
				emit("workspace.move_to_monitor", ws)
			end
		end
		victim.active_workspace = nil
		set_focused_monitor(keeper)
		prune_empty_workspaces()
		emit("monitor.removed")
	else
		-- Settings / hal monitor disable path: workspaces.disable moves workspaces silently before disabling.
		workspaces.disable(out)
		victim.active_workspace = nil
		set_focused_monitor(keeper)
		prune_empty_workspaces()
		emit("monitor.removed")
	end
	advance_timers(200)
	-- Snapshot keeper's occupied workspaces before re-enabling victim.
	local keeper_before = {}
	for _, ws in ipairs(sim.workspaces) do
		if not ws.special and ws.monitor == keeper and ws.windows > 0 then
			keeper_before[ws] = true
		end
	end
	-- Re-enable victim, modeling Hyprland's onConnect m_lastMonitor pull when raw_mode tagged workspaces.
	victim.enabled = true
	victim.active_workspace = nil
	for ws in pairs(tagged) do
		if ws.id ~= nil and ws.monitor == keeper then
			if keeper.active_workspace == ws then
				keeper.active_workspace = nil
				ensure_monitor_active_workspace(keeper)
				emit("workspace.active", keeper.active_workspace)
			end
			ws.monitor = victim
			for _, w in ipairs(sim.windows) do
				if w.workspace == ws then w.monitor = victim end
			end
			emit("workspace.move_to_monitor", ws)
		end
	end
	ensure_monitor_active_workspace(victim)
	emit("monitor.added")
	advance_timers(1100)
	-- HAL-417 invariant: re-enabling a monitor must not steal occupied workspaces from the active monitor.
	for ws in pairs(keeper_before) do
		if ws.id ~= nil and ws.windows > 0 and ws.monitor == victim then
			fail(string.format("HAL-417: re-enabling %s stole occupied workspace %d from %s (raw=%s)",
				victim.name, ws.id, keeper.name, tostring(raw_mode)))
		end
	end
end

local OPS = {
	{ name = "spawn", fn = op_spawn },
	{ name = "spawn", fn = op_spawn },
	{ name = "close", fn = op_close },
	{ name = "move_monitor", fn = op_move_monitor },
	{ name = "move_monitor", fn = op_move_monitor },
	{ name = "fullscreen", fn = op_fullscreen },
	{ name = "special", fn = op_special },
	{ name = "special", fn = op_special },
	{ name = "drag_edge", fn = op_drag_edge },
	{ name = "unplug", fn = op_unplug },
	{ name = "plug", fn = op_plug },
	{ name = "disable_enable", fn = op_disable_enable },
	{ name = "lid", fn = op_lid },
	{ name = "stale_restore", fn = op_stale_restore },
}

-- Initial settle + invariant check.
advance_timers(1600)
check_invariants()

local op_counts = {}
for step = 1, STEPS do
	local entry = rng_pick(OPS)
	sim.current_step = step
	sim.current_op = entry.name
	sim.step_dispatches = 0
	op_counts[entry.name] = (op_counts[entry.name] or 0) + 1
	record_trace(string.format("step=%d op=%s mons=%d wins=%d lid=%s",
		step, entry.name, #sim.monitors, #sim.windows, tostring(sim.lid_closed)))
	local ok, err = xpcall(entry.fn, debug.traceback)
	if not ok then
		fail("lua error in op: " .. tostring(err))
	end
	-- Drain deferred timers (compaction 1ms, unplug adopt 100ms, settle 1000ms).
	advance_timers(1100)
	check_invariants()
end

for _, name in ipairs({ "spawn", "close", "move_monitor", "fullscreen", "special", "drag_edge", "unplug", "plug", "disable_enable", "lid", "stale_restore" }) do
	if (op_counts[name] or 0) == 0 then
		fail("simulator never exercised op: " .. name)
	end
end

cleanup()
print(string.format("hypr_sim OK: %d steps (seed=%d, max_dispatch_depth=%d, final_mons=%d, final_wins=%d)",
	STEPS, SEED, sim.max_dispatch_depth, #sim.monitors, #sim.windows))
