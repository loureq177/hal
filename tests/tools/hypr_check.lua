#!/usr/bin/env lua
-- Executes home/.config/hypr/hyprland.lua under a mock `hl` API and checks:
--   - clean load and startup event handlers (config.reloaded, hyprland.start)
--   - no duplicate keybinds (same submap + mods + key + flags)
--   - core navigation keybinds registered (SUPER+1..9, H/J/K/L, launcher, lock, specials)
--   - no catch-all window rule shadowing an earlier specific rule
--   - workspace, special-workspace, and util behavior (default mode)
--   - config load + navigation dispatch latency budget (--bench [budget_ms])
--
-- Usage: lua tests/tools/hypr_check.lua REPO [--load-only | --dump-binds | --bench [budget_ms]]

local function die(msg)
	io.stderr:write("hypr_check: " .. msg .. "\n")
	os.exit(1)
end

local function expect(cond, msg)
	if not cond then die(msg) end
end

local function lookup_by(list, key, val)
	for _, item in ipairs(list) do
		if item[key] == val then return item end
	end
	return nil
end

local function change_id(workspaces, req)
	local ws = lookup_by(workspaces, "id", req.workspace)
	if ws then ws.id, ws.name = req.id, tostring(req.id) end
end

local function mk_mon(o)
	local m = { id = 0, name = "eDP-1", x = 0, y = 0, width = 1920, height = 1080, scale = 1, transform = 0, enabled = true }
	for k, v in pairs(o or {}) do m[k] = v end
	return m
end

local function mk_ws(id, mon, o)
	local ws = { id = id, name = tostring(id), monitor = mon, windows = 1, special = false }
	for k, v in pairs(o or {}) do ws[k] = v end
	return ws
end

local function mk_win(addr, ws, o)
	local w = { address = addr, workspace = ws, monitor = ws and ws.monitor, mapped = true, hidden = false, pinned = false, floating = false, fullscreen = 0 }
	for k, v in pairs(o or {}) do w[k] = v end
	return w
end

local repo = arg[1]
expect(repo and repo ~= "", "usage: hypr_check.lua REPO [--load-only | --dump-binds | --bench [budget_ms]]")
local mode = arg[2] or ""

local cfg_home = os.getenv("XDG_CONFIG_HOME") or ((os.getenv("HOME") or "") .. "/.config")
local hypr_dir = repo .. "/home/.config/hypr"
local ui_path = cfg_home .. "/hypr/ui.lua"
local probe = io.open(ui_path, "r")
if probe then
	probe:close()
else
	local tmp_cfg = os.tmpname()
	os.remove(tmp_cfg)
	os.execute(string.format(
		"mkdir -p %q && cp -R %q %q && XDG_CONFIG_HOME=%q python3 %q --no-reload >/dev/null",
		tmp_cfg, repo .. "/home/.config/ui", tmp_cfg .. "/ui", tmp_cfg, repo .. "/home/.local/libexec/hal/apply-ui"
	))
	cfg_home = tmp_cfg
end
package.path = cfg_home .. "/hypr/?.lua;" .. hypr_dir .. "/?.lua;" .. hypr_dir .. "/?/init.lua;" .. package.path

-- Isolate XDG_RUNTIME_DIR so invoking hypr_check.lua directly never writes
-- quickshell-lock-on-start into the live desktop session.
local orig_getenv = os.getenv
os.getenv = function(name)
	if name == "XDG_RUNTIME_DIR" then return nil end
	return orig_getenv(name)
end

local state = { binds = {}, window_rules = {}, layer_rules = {}, configs = {}, events = {}, dispatches = {}, timers = {} }

local function make_dsp_proxy(prefix)
	return setmetatable({}, {
		__index = function(_, key)
			local name = prefix and (prefix .. "." .. key) or key
			return setmetatable({ _name = name }, {
				__call = function(_, ...) return { kind = name, args = { ... } } end,
				__index = function(_, sub) return make_dsp_proxy(name)[sub] end,
			})
		end,
	})
end

local noop = function() end
local mock_monitors = {
	mk_mon({ reserved = { top = 30, right = 0, bottom = 0, left = 0 }, active_workspace = { id = 1, name = "1" }, focused = true }),
}
local mock_workspaces = {
	mk_ws(1, mock_monitors[1], { has_fullscreen = false }),
}

_G.hl = {
	dsp = make_dsp_proxy(nil),
	config = function(tbl) table.insert(state.configs, tbl) end,
	get_config = function() return false end,
	env = noop,
	exec_cmd = noop,
	bind = function(spec, action, opts)
		local entry
		if type(spec) == "string" then
			local mods = {}
			for part in spec:gmatch("[^+]+") do
				local trimmed = part:match("^%s*(.-)%s*$")
				if trimmed ~= "" then table.insert(mods, trimmed) end
			end
			local key = table.remove(mods)
			opts = type(opts) == "table" and opts or {}
			entry = {
				mods = mods,
				key = key,
				fn = type(action) == "function" and action or nil,
				enabled = true,
				desc = opts.description,
				submap = opts.submap,
				release = opts.release,
				long_press = opts.long_press,
				locked = opts.locked,
				["repeat"] = opts.repeating,
				mouse = opts.mouse,
				transparent = opts.transparent,
				non_consuming = opts.non_consuming,
				ignore_mods = opts.ignore_mods,
			}
			function entry:set_enabled(v) self.enabled = not not v end
			function entry:is_enabled() return self.enabled end
			table.insert(state.binds, entry)
		else
			entry = spec
			table.insert(state.binds, spec)
		end
		return entry
	end,
	define_submap = noop,
	window_rule = function(spec) table.insert(state.window_rules, spec) end,
	layer_rule = function(spec) table.insert(state.layer_rules, spec) end,
	workspace_rule = noop,
	animation = noop,
	curve = noop,
	gesture = noop,
	monitor = noop,
	on = function(event, fn)
		state.events[event] = state.events[event] or {}
		table.insert(state.events[event], fn)
	end,
	timer = function(fn, opts)
		local t = { fn = fn, opts = opts or {}, enabled = true }
		table.insert(state.timers, t)
		function t:enable() self.enabled = true end
		function t:disable() self.enabled = false end
		function t:set_enabled(v) self.enabled = not not v end
		function t:is_enabled() return self.enabled end
		function t:restart() self.enabled = true end
		function t:reset() self.enabled = true end
		return t
	end,
	dispatch = function(cmd)
		table.insert(state.dispatches, cmd)
		if #state.dispatches > 500 then error("dispatch loop detected (>500 dispatches during load)") end
		if type(cmd) == "table" and cmd.kind == "workspace.change_id" and type(cmd.args[1]) == "table" then
			change_id(mock_workspaces, cmd.args[1])
		end
	end,
	get_monitors = function() return mock_monitors end,
	get_monitor = function(name) return lookup_by(mock_monitors, "name", name) end,
	get_monitor_at = function() return mock_monitors[1] end,
	get_monitor_at_cursor = function() return mock_monitors[1] end,
	get_workspaces = function() return mock_workspaces end,
	get_workspace = function(id) return lookup_by(mock_workspaces, "id", id) end,
	get_active_workspace = function() return mock_workspaces[1] end,
	get_active_special_workspace = function() return nil end,
	get_windows = function() return {} end,
	get_window = function() return nil end,
	get_active_window = function() return nil end,
	get_layers = function() return {} end,
	get_cursor_pos = function() return { x = 100, y = 100 } end,
	get_current_submap = function() return "" end,
	is_key_down = function() return false end,
}

local t_load_start = os.clock()
local ok, err = pcall(dofile, hypr_dir .. "/hyprland.lua")
expect(ok, "failed to load hyprland.lua: " .. tostring(err))

for _, ev in ipairs({ "config.reloaded", "hyprland.start" }) do
	for _, fn in ipairs(state.events[ev] or {}) do
		local hok, herr = pcall(fn)
		expect(hok, ev .. " handler crashed: " .. tostring(herr))
	end
end
local load_ms = (os.clock() - t_load_start) * 1000

if mode == "--dump-binds" then
	local seen = {}
	for _, b in ipairs(state.binds) do
		if type(b) == "table" and type(b.desc) == "string" and b.desc ~= "" and not seen[b.desc] then
			seen[b.desc] = true
			print(b.desc)
		end
	end
	os.exit(0)
end

-- Invariant 1: No duplicate keybinds (same submap + mods + key + flags) and core navigation binds exist.
local findings, seen_binds = {}, {}
local function norm_mods(m)
	if type(m) == "table" then
		local copy = {}
		for _, v in ipairs(m) do table.insert(copy, tostring(v):upper()) end
		table.sort(copy)
		return table.concat(copy, "+")
	end
	return tostring(m or ""):upper()
end

for _, b in ipairs(state.binds) do
	if type(b) == "table" and b.key then
		local flags = {}
		for _, flag in ipairs({ "release", "long_press", "locked", "repeat", "mouse", "transparent", "non_consuming", "ignore_mods" }) do
			if b[flag] then table.insert(flags, flag) end
		end
		local sig = table.concat({ tostring(b.submap or ""), norm_mods(b.mods), tostring(b.key):lower(), table.concat(flags, ",") }, "|")
		if seen_binds[sig] then
			table.insert(findings, string.format("duplicate keybind (%s): '%s' shadows '%s'", sig, tostring(b.desc or b.key), tostring(seen_binds[sig])))
		else
			seen_binds[sig] = b.desc or b.key
		end
	end
end

local required_nav_sigs = {
	"|SUPER|space|", "|SUPER|escape|", "|SHIFT+SUPER|escape|", "|SUPER|grave|",
	"|SUPER|h|", "|SUPER|j|", "|SUPER|k|", "|SUPER|l|",
	"|SHIFT+SUPER|h|", "|SHIFT+SUPER|j|", "|SHIFT+SUPER|k|", "|SHIFT+SUPER|l|",
}
for i = 1, 9 do
	table.insert(required_nav_sigs, "|SUPER|" .. i .. "|")
	table.insert(required_nav_sigs, "|SHIFT+SUPER|" .. i .. "|")
end
for _, sig in ipairs(required_nav_sigs) do
	if not seen_binds[sig] then table.insert(findings, "missing promised navigation keybind: " .. sig) end
end

-- Volume, brightness, and pause keys stay active on the lock screen; playback-starting keys must not.
for _, sig in ipairs({
	"||xf86audioraisevolume|locked,repeat", "||xf86audiolowervolume|locked,repeat", "||xf86audiomute|locked",
	"||xf86monbrightnessup|locked,repeat", "||xf86monbrightnessdown|locked,repeat",
	"||xf86audiopause|locked", "||pause|locked",
}) do
	if not seen_binds[sig] then table.insert(findings, "missing locked media/control keybind: " .. sig) end
end
for _, key in ipairs({ "xf86audionext", "code:172", "code:215", "xf86audioprev" }) do
	if seen_binds["||" .. key .. "|locked"] or seen_binds["||" .. key .. "|locked,repeat"] then
		table.insert(findings, "playback-starting keybind must not be locked: " .. key)
	end
	if not seen_binds["||" .. key .. "|"] then
		table.insert(findings, "missing unlocked media keybind: " .. key)
	end
end

-- Invariant 2: A catch-all window rule must not appear AFTER a specific rule setting the same property.
local function is_catch_all(match)
	if type(match) ~= "table" then return false end
	local count = 0
	for _ in pairs(match) do count = count + 1 end
	return count == 1 and (match.class == ".*" or match.class == "^.*$")
end

local rule_props = { "idle_inhibit", "float", "pin", "no_dim", "no_initial_focus", "opacity", "suppress_event", "workspace" }
for i, later in ipairs(state.window_rules) do
	if type(later) == "table" and is_catch_all(later.match) then
		for j = 1, i - 1 do
			local earlier = state.window_rules[j]
			if type(earlier) == "table" and not is_catch_all(earlier.match) then
				for _, prop in ipairs(rule_props) do
					if later[prop] ~= nil and earlier[prop] ~= nil and later[prop] ~= earlier[prop] then
						table.insert(findings, string.format(
							"shadowed window rule: catch-all '%s' (%s=%s) overrides '%s' (%s=%s)",
							tostring(later.name or i), prop, tostring(later[prop]),
							tostring(earlier.name or j), prop, tostring(earlier[prop])
						))
					end
				end
			end
		end
	end
end

expect(#state.binds >= 10, "expected >= 10 binds loaded from hyprland.lua, got " .. tostring(#state.binds))
expect(#state.window_rules >= 3, "expected >= 3 window rules loaded from hyprland.lua, got " .. tostring(#state.window_rules))
for _, msg in ipairs(findings) do die(msg) end

if mode == "--load-only" then
	print(string.format("hyprland.lua ok: %d binds, %d window rules, %d configs", #state.binds, #state.window_rules, #state.configs))
	os.exit(0)
end

-- Check hyprland.util helpers under rotated monitor and nil API returns.
local util = require("hyprland.util")
local rw, rh = util.logical_size({ width = 1920, height = 1080, scale = 1.5, transform = 1 })
expect(rw == 720 and rh == 1280, string.format("util.logical_size rotated mismatch: got %s x %s", tostring(rw), tostring(rh)))
local fw, fh = util.logical_size({ width = 2560, height = 1440, scale = 1.5, transform = 0 })
expect(fw == 1707 and fh == 960, string.format("util.logical_size fractional rounding mismatch: got %s x %s", tostring(fw), tostring(fh)))
_G.hl.get_cursor_pos = function() return nil end
util.refresh_pointer()
util.focus_dim(true)
util.focus_dim(false)

-- Reusable stateful fake compositor adapter for testing workspaces.create(env) cleanly.
local function make_fake_hl(init)
	local f = {
		monitors = init.monitors or {},
		disabled_monitors = init.disabled_monitors or {},
		workspaces = init.workspaces or {},
		windows = init.windows or {},
		active_ws = init.active_ws,
		active_win = init.active_win,
		configs = init.configs or {},
		applied_configs = {},
		monitor_rules = {},
		timers = {},
		dpms = {},
		moved_ws = {},
		changed_ids = {},
		focus_calls = {},
		floated = {},
		resized = {},
		moved_win = {},
		dispatches = {},
		on_ws_move = init.on_ws_move,
	}
	f.hl = {
		dsp = make_dsp_proxy(nil),
		monitor = function(spec) table.insert(f.monitor_rules, spec) end,
		config = function(tbl) table.insert(f.applied_configs, tbl) end,
		get_config = function(k) return f.configs[k] ~= nil and f.configs[k] or false end,
		timer = function(fn, opts)
			local t = _G.hl.timer(fn, opts)
			table.insert(f.timers, t)
			return t
		end,
		get_monitors = function(opts)
			if opts and opts.all then
				local all = {}
				for i, m in ipairs(f.monitors) do all[i] = m end
				for _, m in ipairs(f.disabled_monitors) do table.insert(all, m) end
				return all
			end
			return f.monitors
		end,
		get_monitor = function(name)
			local m = lookup_by(f.monitors, "name", name)
			if m then return m end
			for _, item in ipairs(f.monitors) do
				if item.description and "desc:" .. item.description == name then return item end
			end
			return nil
		end,
		get_workspaces = function()
			local out = {}
			for i, ws in ipairs(f.workspaces) do out[i] = ws end
			return out
		end,
		get_workspace = function(id) return lookup_by(f.workspaces, "id", id) end,
		get_active_workspace = function() return f.active_ws end,
		get_active_special_workspace = function() return nil end,
		get_active_window = function() return f.active_win end,
		get_windows = function(opts)
			if type(opts) ~= "table" then return f.windows end
			local out = {}
			for _, w in ipairs(f.windows) do
				if (opts.workspace == nil or w.workspace == opts.workspace)
					and (opts.mapped == nil or w.mapped == opts.mapped)
					and (opts.floating == nil or w.floating == opts.floating) then
					table.insert(out, w)
				end
			end
			return out
		end,
		get_window = function(sel)
			return lookup_by(f.windows, "address", type(sel) == "string" and sel:match("^address:(.+)$") or nil)
		end,
		dispatch = function(cmd)
			table.insert(f.dispatches, cmd)
			if type(cmd) ~= "table" or type(cmd.args[1]) ~= "table" then return end
			local a = cmd.args[1]
			if cmd.kind == "dpms" then
				f.dpms[a.monitor] = a.action
			elseif cmd.kind == "workspace.move" then
				f.moved_ws[a.workspace] = a.monitor
				local target_m = lookup_by(f.monitors, "name", a.monitor)
				local ws = target_m and lookup_by(f.workspaces, "id", a.workspace)
				if ws then
					ws.monitor = target_m
					target_m.active_workspace = ws
					if f.on_ws_move then f.on_ws_move(ws, target_m) end
				end
			elseif cmd.kind == "workspace.change_id" then
				f.changed_ids[a.workspace] = a.id
				change_id(f.workspaces, a)
			elseif cmd.kind == "focus" then
				if a.direction == nil and a.monitor == nil and a.workspace == nil and a.window == nil and not a.urgent_or_last and not a.last then
					error("hl.focus: unrecognized arguments (all selectors nil)")
				end
				table.insert(f.focus_calls, a)
				if a.workspace then
					local ws = lookup_by(f.workspaces, "id", a.workspace)
					if ws then
						f.active_ws = ws
						if ws.monitor then ws.monitor.active_workspace = ws end
					end
				elseif a.window then
					f.active_win = a.window
					if a.window.workspace then
						f.active_ws = a.window.workspace
						if a.window.workspace.monitor then a.window.workspace.monitor.active_workspace = a.window.workspace end
					end
				end
			elseif cmd.kind == "window.float" and a.window then
				if a.action ~= nil and a.action ~= "enable" and a.action ~= "disable" and a.action ~= "on" and a.action ~= "off" and a.action ~= "toggle" then
					error("hl.window.float: invalid toggle action '" .. tostring(a.action) .. "' (Hyprland only accepts enable/disable/on/off/toggle)")
				end
				a.window.floating = (a.action == "enable" or a.action == "on")
				f.floated[a.window.address] = a.action
			elseif cmd.kind == "window.resize" and a.window then
				a.window.size = { x = a.x, y = a.y }
				f.resized[a.window.address] = { x = a.x, y = a.y }
			elseif cmd.kind == "window.move" and a.window then
				if a.silent ~= nil then error("hl.window.move: unknown field 'silent' (Hyprland uses 'follow = false')") end
				if a.x and a.y then
					a.window.at = { x = a.x, y = a.y }
					f.moved_win[a.window.address] = { x = a.x, y = a.y }
				elseif a.workspace then
					f.moved_win[a.window.address] = { workspace = a.workspace, follow = a.follow }
				end
			end
		end,
	}
	return f
end

local ws_mod = require("hyprland.workspaces")

local function rule_pos(fake, out)
	local pos = {}
	for _, r in ipairs(fake.monitor_rules) do pos[r.output] = r.position end
	return out and pos[out] or pos
end

local function with_fields(tbl, overrides, fn)
	local saved = {}
	for k, v in pairs(overrides) do saved[k], tbl[k] = tbl[k], v end
	local ok_call, call_err = pcall(fn)
	for k in pairs(overrides) do tbl[k] = saved[k] end
	if not ok_call then error(call_err, 0) end
end

local function with_hl(overrides, fn) return with_fields(_G.hl, overrides, fn) end

local function spy_timer(get_list)
	local base = _G.hl.timer
	return function(fn, opts)
		local t = base(fn, opts)
		table.insert(get_list(), t)
		return t
	end
end

if mode == "--bench" then
	local budget_ms = tonumber(arg[3]) or 20
	local quickapps_mod = require("hyprland.quickapps")
	local res = { top = 30, right = 0, bottom = 0, left = 0 }
	local edp = mk_mon({ reserved = res, focused = true })
	local ext = mk_mon({ id = 1, name = "DP-1", x = 1920, width = 2560, height = 1440, reserved = res, focused = false })
	local ws1 = mk_ws(1, edp, { visible = true })
	local ws2 = mk_ws(2, edp, { visible = false })
	local ws3 = mk_ws(3, ext, { visible = true })
	edp.active_workspace, ext.active_workspace = ws1, ws3
	local w1 = mk_win("0x1", ws1, { at = { x = 10, y = 40 }, size = { x = 1900, y = 1030 } })
	local w3 = mk_win("0x3", ws3, { at = { x = 1930, y = 40 }, size = { x = 2540, y = 1390 } })
	local fake = make_fake_hl({ monitors = { edp, ext }, workspaces = { ws1, ws2, ws3 }, windows = { w1, w3 }, active_ws = ws1, active_win = w1 })
	local eng = ws_mod.create({ hl = fake.hl })
	local t_nav = os.clock()
	eng.focus("right")
	eng.focus("right")
	eng.focus("left")
	eng.step("right")
	eng.focus_nth(1)
	eng.send_nth(2)
	eng.throw("right")
	eng.compact()
	quickapps_mod.toggle("messages")
	local nav_ms = (os.clock() - t_nav) * 1000
	local total_ms = load_ms + nav_ms
	expect(total_ms < budget_ms, string.format("latency budget exceeded: load=%.2fms nav=%.2fms total=%.2fms >= %.2fms", load_ms, nav_ms, total_ms, budget_ms))
	print(string.format("hyprland perf ok: load=%.2fms nav=%.2fms total=%.2fms (< %.0fms)", load_ms, nav_ms, total_ms, budget_ms))
	os.exit(0)
end

-- 1. toggle_floating toggles only the focused window (~84% centered); clamp_floating bounds oversized windows.
do
	local mon = mk_mon({ reserved = { top = 30, right = 0, bottom = 0, left = 0 }, focused = true })
	local ws1 = mk_ws(1, mon, { windows = 3 })
	local w1 = mk_win("0x1", ws1, { at = { x = 0, y = 0 }, size = { x = 1920, y = 1050 } })
	local w2 = mk_win("0x2", ws1, { at = { x = 50, y = 50 }, size = { x = 800, y = 600 } })
	local w3 = mk_win("0x3", ws1, { pinned = true, floating = true, at = { x = 10, y = 10 }, size = { x = 300, y = 200 } })
	local fake = make_fake_hl({
		monitors = { mon }, workspaces = { ws1 }, active_ws = ws1, active_win = w1,
		configs = { ["general.gaps_out"] = { top = 4, right = 0, bottom = 0, left = 0 }, ["general.border_size"] = 2 },
		windows = { w1, w2, w3 },
	})
	local eng = ws_mod.create({ hl = fake.hl })
	eng.toggle_floating()
	expect(fake.floated["0x1"] == "enable" and fake.floated["0x2"] == nil and fake.floated["0x3"] == nil, "toggle_floating did not float only the focused window")
	expect(fake.resized["0x1"] and fake.resized["0x1"].x == 1609 and fake.resized["0x1"].y == 875, "toggle_floating did not resize newly floated window to ~84% of usable area")
	expect(fake.moved_win["0x1"] and fake.moved_win["0x1"].x == 155 and fake.moved_win["0x1"].y == 119, "toggle_floating did not center newly floated window in usable area")
	fake.floated = {}
	eng.toggle_floating()
	expect(fake.floated["0x1"] == "disable" and fake.floated["0x2"] == nil and fake.floated["0x3"] == nil, "second toggle_floating did not tile focused window back")
	-- Pinned focused window is untouched.
	fake.active_win, fake.floated = w3, {}
	eng.toggle_floating()
	expect(fake.floated["0x3"] == nil, "toggle_floating modified a pinned window")
	-- clamp_floating shrinks oversized floating windows below the bar.
	local big = mk_win("0x4", ws1, { floating = true, at = { x = 0, y = 0 }, size = { x = 2200, y = 1200 } })
	eng.clamp_floating(big, mon)
	expect(fake.resized["0x4"] and fake.resized["0x4"].x == 1916 and fake.resized["0x4"].y == 1042, "clamp_floating did not shrink oversized window to usable area")
	expect(fake.moved_win["0x4"] and fake.moved_win["0x4"].x == 2 and fake.moved_win["0x4"].y == 36, "clamp_floating did not keep floating window below bar")
end

-- 1b. Orphaned workspace (monitor == nil after unplug) is adopted onto a live monitor before focus_nth.
do
	local mon = mk_mon({ focused = true })
	local ws2, ws3 = mk_ws(2, mon), mk_ws(3, nil)
	local fake = make_fake_hl({ monitors = { mon }, workspaces = { ws2, ws3 }, active_ws = ws2, windows = {} })
	local eng = ws_mod.create({ hl = fake.hl })
	eng.focus_nth(2)
	expect(fake.moved_ws[3] == "eDP-1", "focus_nth did not adopt orphaned workspace 3 onto live monitor eDP-1")
	-- 1c. focus_nth allocates a new workspace past the end; send_nth moves the focused window.
	local w_focus = mk_win("0xf1", ws2)
	fake.windows, fake.active_win, fake.moved_win = { w_focus }, w_focus, {}
	eng.send_nth(1)
	expect(fake.moved_win["0xf1"] and fake.moved_win["0xf1"].workspace == ws2.id, "send_nth(1) did not move active window to first workspace")
	eng.focus_nth(9)
	local last_focus = fake.focus_calls[#fake.focus_calls]
	expect(ws2.id == 1 and ws3.id == 2 and last_focus and last_focus.workspace == 3, "focus_nth(9) past end of compacted row did not allocate next workspace id 3")
end

-- 2. workspace.active event handlers accept Hyprland event payloads without crashing.
do
	mock_workspaces[1].id, mock_workspaces[1].name, mock_workspaces[1].windows = 1, "1", 1
	for _, fn in ipairs(state.events["workspace.active"] or {}) do
		local hok, herr = pcall(fn, mock_workspaces[1])
		expect(hok, "workspace.active handler crashed with event payload: " .. tostring(herr))
	end
end

-- 3. Lid close parks eDP-1, moves workspace to DP-3, restores active workspace/window, parks ghost ws to 999,
--    compacts visible ids, and lid open unparks + turns DPMS back on.
do
	local edp = mk_mon({ focused = false })
	local ext = mk_mon({ id = 1, name = "DP-3", x = 1920, width = 2560, height = 1440, focused = true })
	local ws_edp, ws_ext, ws_edp_empty = mk_ws(1, edp), mk_ws(2, ext, { windows = 2 }), mk_ws(3, edp, { windows = 0 })
	edp.active_workspace, ext.active_workspace = ws_edp, ws_ext
	local ext_win = mk_win("0xext", ws_ext)
	local fake
	fake = make_fake_hl({
		monitors = { edp, ext }, workspaces = { ws_edp, ws_ext }, active_ws = ws_ext, active_win = ext_win,
		on_ws_move = function() table.insert(fake.workspaces, ws_edp_empty) end,
	})
	local eng = ws_mod.create({ hl = fake.hl, machine = { laptop = { output = "eDP-1" }, monitors = {} } })
	eng.wake(false, true)
	expect(eng.is_parked() == "eDP-1" and fake.dpms["eDP-1"] == "off" and fake.moved_ws[1] == "DP-3", "wake(false, true) did not park eDP-1, move workspace, and turn DPMS off")
	expect(ext.active_workspace == ws_ext, "lid close left external monitor on moved laptop workspace instead of restoring its own")
	expect(ws_edp_empty.id == eng.PARKED_WS, "lid close did not park eDP-1's empty workspace to PARKED_WS")
	expect(fake.active_win == ext_win, "lid close did not restore active window on external monitor")
	fake.dpms = {}
	eng.wake(false, false)
	expect(eng.is_parked() == nil and fake.dpms["eDP-1"] == "on", "wake(false, false) did not unpark eDP-1 and turn DPMS back on")
end

-- 3b. Lid close and orphan adoption survive Hyprland expiring empty workspaces mid-loop
--     (expired HL.Workspace userdata returns nil for every field, including special/windows/id)
--     and synchronous workspace.move_to_monitor -> compact() re-entry.
do
	local function wrap_ws(data)
		return setmetatable({ _data = data, _expired = false }, {
			__index = function(self, k) return self._expired and nil or self._data[k] end,
			__newindex = function(self, k, v)
				if k == "_expired" then rawset(self, k, v) else self._data[k] = v end
			end,
		})
	end
	local function expire_empty(fake_hl, ws)
		if ws and ws._data and ws._data.windows == 0 then
			ws._expired = true
			for i, item in ipairs(fake_hl.workspaces) do
				if item == ws then table.remove(fake_hl.workspaces, i); break end
			end
		end
	end

	-- Case A: eDP-1 has 2 occupied workspaces; DP-5 has an empty workspace that expires
	--         when the first workspace moves onto DP-5, and move_to_monitor fires compact().
	local edp = mk_mon({ focused = true })
	local dp5 = mk_mon({ id = 1, name = "DP-5", x = 1920, focused = false })
	local dp6 = mk_mon({ id = 2, name = "DP-6", focused = false })
	local ws_edp1 = wrap_ws(mk_ws(1, edp))
	local ws_dp5_empty = wrap_ws(mk_ws(2, dp5, { windows = 0 }))
	local ws_dp6 = wrap_ws(mk_ws(3, dp6))
	local ws_edp2 = wrap_ws(mk_ws(4, edp))
	local ws_edp_ghost = wrap_ws(mk_ws(5, edp, { windows = 0 }))
	edp.active_workspace, dp5.active_workspace, dp6.active_workspace = ws_edp1, ws_dp5_empty, ws_dp6
	local eng_a, fake_a, ghost_added = nil, nil, false
	fake_a = make_fake_hl({
		monitors = { edp, dp5, dp6 }, workspaces = { ws_edp1, ws_dp5_empty, ws_dp6, ws_edp2 }, active_ws = ws_edp1,
		on_ws_move = function(moved_ws, target_m)
			if target_m == dp5 and moved_ws ~= ws_dp5_empty then expire_empty(fake_a, ws_dp5_empty) end
			if not ghost_added then ghost_added = true; table.insert(fake_a.workspaces, ws_edp_ghost) end
			if eng_a then eng_a.compact() end
		end,
	})
	eng_a = ws_mod.create({ hl = fake_a.hl, machine = { laptop = { output = "eDP-1" }, monitors = {} } })
	eng_a.place(true)
	expect(ws_edp1.monitor == dp5 and ws_edp2.monitor == dp5, "place(true) did not move both occupied eDP-1 workspaces to DP-5 when DP-5's empty workspace expired")
	expect(ws_edp_ghost.id == eng_a.PARKED_WS and fake_a.dpms["eDP-1"] == "off", "place(true) did not finish parking eDP-1 ghost workspace and turning DPMS off")

	-- Case B: DP-5 was focused on an empty workspace (`prev_ws`) that expires during lid close.
	local edp_b = mk_mon({ focused = false })
	local dp5_b = mk_mon({ id = 1, name = "DP-5", x = 1920, focused = true })
	local ws_b_prev, ws_b_edp = wrap_ws(mk_ws(1, dp5_b, { windows = 0 })), wrap_ws(mk_ws(2, edp_b))
	edp_b.active_workspace, dp5_b.active_workspace = ws_b_edp, ws_b_prev
	local fake_b
	fake_b = make_fake_hl({
		monitors = { edp_b, dp5_b }, workspaces = { ws_b_prev, ws_b_edp }, active_ws = ws_b_prev,
		on_ws_move = function() expire_empty(fake_b, ws_b_prev) end,
	})
	ws_mod.create({ hl = fake_b.hl, machine = { laptop = { output = "eDP-1" }, monitors = {} } }).place(true)
	expect(ws_b_edp.monitor == dp5_b and fake_b.dpms["eDP-1"] == "off", "place(true) failed when focused external empty prev_ws expired")

	-- Case C: adopt_orphans() skips target's empty workspace if it expires mid-loop.
	local mon_c = mk_mon({ focused = true })
	local ws_c_orphan, ws_c_empty = wrap_ws(mk_ws(3, nil)), wrap_ws(mk_ws(1, mon_c, { windows = 0 }))
	mon_c.active_workspace = ws_c_empty
	local fake_c
	fake_c = make_fake_hl({
		monitors = { mon_c }, workspaces = { ws_c_orphan, ws_c_empty }, active_ws = ws_c_empty,
		on_ws_move = function() expire_empty(fake_c, ws_c_empty) end,
	})
	ws_mod.create({ hl = fake_c.hl }).adopt_orphans()
	for _, cmd in ipairs(fake_c.dispatches) do
		expect(not (cmd.kind == "workspace.move" and cmd.args[1].workspace == nil), "adopt_orphans() dispatched workspace.move with nil workspace for expired empty workspace")
	end
end

-- 3c. displays.lua positions are scoped per monitor set, overlapping positions are rejected,
--     and the parked lid_watch timer wakes eDP-1 even if libinput drops switch:off:Lid Switch.
do
	local panel, desk_a, desk_b1, desk_b2 = "desc:Panel A", "desc:Monitor A", "desc:Monitor B1", "desc:Monitor B2"
	local machine_cfg = {
		laptop = { output = panel },
		monitors = {
			{ output = desk_a, position = "0x0", laptop = "320x1440" },
			{ output = desk_b1, position = "0x0", laptop = "-1920x0" },
			{ output = desk_b2, position = "1920x0" },
		},
	}
	local function mk_eng(monitors, displays, opts)
		opts = opts or {}
		local fake = make_fake_hl({ monitors = monitors, disabled_monitors = opts.disabled, workspaces = {} })
		local eng = ws_mod.create({
			hl = fake.hl,
			machine = opts.machine or machine_cfg,
			lid_closed = opts.lid_closed,
			load_displays = displays and function() return displays end or nil,
		})
		return fake, eng
	end

	-- A: Stale legacy flat displays.lua saved on desk A must NOT override laptop position
	--    onto DP-6 (0x0) when plugged into desk B's dual monitors.
	local edp = mk_mon({ description = "Panel A", x = -20000, y = -20000, dpms_status = false })
	local dp6 = mk_mon({ id = 2, name = "DP-6", description = "Monitor B1", dpms_status = true })
	local dp5 = mk_mon({ id = 1, name = "DP-5", description = "Monitor B2", x = 1920, dpms_status = true })
	local lid_state = true
	local fake, eng = mk_eng(
		{ edp, dp5, dp6 },
		{ [panel] = { position = "0x360" }, [desk_a] = { position = "1920x0" } },
		{ lid_closed = function() return lid_state end }
	)
	eng.init_rules()
	eng.place(true)
	local lid_watch = fake.timers[1]
	expect(lid_watch and lid_watch.enabled, "lid_watch timer was not enabled while panel was parked")
	lid_state, fake.monitor_rules, fake.dpms = false, {}, {}
	lid_watch.fn()
	expect(eng.is_parked() == nil and fake.dpms["eDP-1"] == "on" and not lid_watch.enabled, "lid_watch did not wake parked panel and disarm itself when ACPI lid opened")
	local panel_pos = rule_pos(fake, panel)
	expect(panel_pos == "-1920x0", "stale displays.lua leaked across desks: expected eDP-1 at -1920x0, got " .. tostring(panel_pos))

	-- B: Keyed layout matching the connected monitor set (panel + desk_a) applies both positions cleanly.
	local edp_i = mk_mon({ description = "Panel A", x = -20000, y = -20000 })
	local mon_i = mk_mon({ id = 1, name = "DP-3", description = "Monitor A", width = 2560, height = 1440 })
	local fake_i, eng_i = mk_eng({ edp_i, mon_i }, { ["layout:" .. desk_a .. "|" .. panel] = { [panel] = "0x360", [desk_a] = "1920x0" } })
	eng_i.place(false)
	local pos_by_out = rule_pos(fake_i)
	expect(pos_by_out[panel] == "0x360" and pos_by_out[desk_a] == "1920x0", string.format("matching keyed layout not applied: panel=%s desk_a=%s", tostring(pos_by_out[panel]), tostring(pos_by_out[desk_a])))

	-- B2: Disabled monitor in displays.lua gets disabled=true rule and is excluded from layout validation.
	local fake_dis, eng_dis = mk_eng({ edp, dp6 }, { [desk_b1] = { disabled = true } })
	eng_dis.init_rules()
	local dis_rule = lookup_by(fake_dis.monitor_rules, "output", desk_b1)
	expect(dis_rule ~= nil and dis_rule.disabled == true, "init_rules did not emit disabled=true for disabled monitor in displays.lua")

	-- B3: init_rules validates saved layouts using planned (saved) scale instead of pre-rule scale=1.0.
	local ext_l, ext_r = mk_mon({ id = 1, name = "DP-8", description = "Desk L" }), mk_mon({ id = 2, name = "DP-7", description = "Desk R", x = 1920 })
	local fake_sc, eng_sc = mk_eng({ ext_l, ext_r }, {
		["desc:Desk L"] = { scale = 0.9 },
		["desc:Desk R"] = { scale = 0.9 },
		["layout:desc:Desk L|desc:Desk R"] = { ["desc:Desk L"] = "0x0", ["desc:Desk R"] = "2133x0" },
	})
	eng_sc.init_rules()
	local sc_pos = rule_pos(fake_sc)
	expect(sc_pos["desc:Desk L"] == "0x0" and sc_pos["desc:Desk R"] == "2133x0", string.format("init_rules dropped scaled layout: L=%s R=%s", tostring(sc_pos["desc:Desk L"]), tostring(sc_pos["desc:Desk R"])))

	-- B4: init_rules validates scale+transform changes and default resets (ignoring stale live scale/transform).
	local rot_l, rot_r = mk_mon({ id = 1, name = "DP-8", description = "Desk L" }), mk_mon({ id = 2, name = "DP-7", description = "Desk R", x = 1920 })
	local fake_rot, eng_rot = mk_eng({ rot_l, rot_r }, {
		["desc:Desk L"] = { scale = 1.25, transform = 1 },
		["desc:Desk R"] = { scale = 1, transform = 0 },
		["layout:desc:Desk L|desc:Desk R"] = { ["desc:Desk L"] = "0x0", ["desc:Desk R"] = "864x0" },
	})
	eng_rot.init_rules()
	local rot_pos = rule_pos(fake_rot)
	expect(rot_pos["desc:Desk L"] == "0x0" and rot_pos["desc:Desk R"] == "864x0", string.format("init_rules dropped rotated/scaled layout: L=%s R=%s", tostring(rot_pos["desc:Desk L"]), tostring(rot_pos["desc:Desk R"])))

	-- Stale live scale=1.25/transform=1 while displays.lua omits per-monitor overrides (back to default 1.0/0).
	local stale_l = mk_mon({ id = 1, name = "DP-8", description = "Desk L", scale = 1.25, transform = 1 })
	local stale_r = mk_mon({ id = 2, name = "DP-7", description = "Desk R", x = 864, scale = 1.25 })
	local fake_rst, eng_rst = mk_eng({ stale_l, stale_r }, { ["layout:desc:Desk L|desc:Desk R"] = { ["desc:Desk L"] = "0x0", ["desc:Desk R"] = "1920x0" } })
	eng_rst.init_rules()
	local rst_pos = rule_pos(fake_rst)
	expect(rst_pos["desc:Desk L"] == "0x0" and rst_pos["desc:Desk R"] == "1920x0", string.format("init_rules used stale live scale/transform on default reset: L=%s R=%s", tostring(rst_pos["desc:Desk L"]), tostring(rst_pos["desc:Desk R"])))

	-- C: Hard overlap guard rejects even a matching layout if it overlaps a peer monitor.
	local fake_ov, eng_ov = mk_eng({ edp, dp6 }, { ["layout:" .. desk_b1 .. "|" .. panel] = { [panel] = "0x360", [desk_b1] = "0x0" } })
	eng_ov.place(false)
	expect(rule_pos(fake_ov, panel) == "-1920x0", "overlap guard did not reject overlapping layout position 0x360, got " .. tostring(rule_pos(fake_ov, panel)))

	-- D: Gap guard rejects disconnected/gapped layouts (both displays.lua and local.lua fallback).
	local fake_gap, eng_gap = mk_eng({ edp, dp6 }, { ["layout:" .. desk_b1 .. "|" .. panel] = { [panel] = "-2500x0", [desk_b1] = "0x0" } })
	eng_gap.place(false)
	expect(rule_pos(fake_gap, panel) == "-1920x0", "gap guard did not reject gapped layout position -2500x0, got " .. tostring(rule_pos(fake_gap, panel)))

	local fake_bad_local, eng_bad_local = mk_eng({ edp, dp6 }, nil, {
		machine = { laptop = { output = panel }, monitors = { { output = desk_b1, position = "0x0", laptop = "-3000x0" } } },
	})
	eng_bad_local.place(false)
	local bad_pos = rule_pos(fake_bad_local)
	expect(bad_pos[panel] == "0x0" and bad_pos[desk_b1] == "1920x0",
		string.format("gap guard did not pack gapped local.lua layout cleanly: panel=%s desk_b1=%s", tostring(bad_pos[panel]), tostring(bad_pos[desk_b1])))

	-- E: Desktop (no built-in panel) applies saved displays.lua layout on S.place() and re-applies after hotplug.
	local d1 = mk_mon({ id = 1, name = "DP-1", description = "Desk Left", width = 2560, height = 1440 })
	local d2 = mk_mon({ id = 2, name = "DP-2", description = "Desk Right", x = 2560 })
	local fake_desk, eng_desk = mk_eng(
		{ d1, d2 },
		{ ["layout:desc:Desk Left|desc:Desk Right"] = { ["desc:Desk Left"] = "0x0", ["desc:Desk Right"] = "2560x360" } },
		{ machine = {} }
	)
	eng_desk.place()
	local desk_pos = rule_pos(fake_desk)
	expect(desk_pos["desc:Desk Left"] == "0x0" and desk_pos["desc:Desk Right"] == "2560x360", string.format("desktop S.place() skipped saved layout: L=%s R=%s", tostring(desk_pos["desc:Desk Left"]), tostring(desk_pos["desc:Desk Right"])))
	-- Unplug and replug DP-2 resets applied_layout and re-applies saved layout.
	fake_desk.monitors, fake_desk.monitor_rules = { d1 }, {}
	eng_desk.place()
	fake_desk.monitors = { d1, d2 }
	eng_desk.place()
	expect(rule_pos(fake_desk, "desc:Desk Right") == "2560x360", "desktop hotplug did not restore saved layout position 2560x360, got " .. tostring(rule_pos(fake_desk, "desc:Desk Right")))

	-- F: Clamshell mode (lid closed with 2+ externals) applies saved external-only displays.lua layout.
	local edp_c = mk_mon({ description = "Panel A" })
	local ext_c1 = mk_mon({ id = 1, name = "DP-6", description = "Monitor B1" })
	local ext_c2 = mk_mon({ id = 2, name = "DP-5", description = "Monitor B2", x = 1920 })
	local fake_clam, eng_clam = mk_eng(
		{ edp_c, ext_c1, ext_c2 },
		{ ["layout:" .. desk_b1 .. "|" .. desk_b2] = { [desk_b1] = "0x180", [desk_b2] = "1920x0" } },
		{ lid_closed = function() return true end }
	)
	eng_clam.place(true)
	local clam_pos = rule_pos(fake_clam)
	expect(clam_pos[desk_b1] == "0x180" and clam_pos[desk_b2] == "1920x0", string.format("clamshell S.place(true) skipped external layout: B1=%s B2=%s", tostring(clam_pos[desk_b1]), tostring(clam_pos[desk_b2])))

	-- G: Disabling one monitor and unplugging the other automatically re-enables and wakes the disabled monitor.
	local fallback_mon = mk_mon({ id = 99, name = "FALLBACK", description = "" })
	local off_panel = mk_mon({ description = "Panel A", enabled = false })
	local fake_wake, eng_wake = mk_eng({ fallback_mon }, { ["desc:Panel A"] = { disabled = true, scale = 1.1 } }, { disabled = { off_panel } })
	eng_wake.place()
	local woke_rule = fake_wake.monitor_rules[#fake_wake.monitor_rules]
	expect(woke_rule ~= nil and woke_rule.output == "desc:Panel A" and woke_rule.disabled == false, "S.place() did not re-enable disabled panel when all other monitors were unplugged")
	expect(fake_wake.dpms["eDP-1"] == "on", "S.place() did not send dpms on when waking disabled panel, got " .. tostring(fake_wake.dpms["eDP-1"]))

	-- G2: Clamshell (lid closed) with one disabled external and the other unplugged wakes the disabled external.
	local parked_panel = mk_mon({ description = "Panel A", x = -20000, y = -20000 })
	local off_ext = mk_mon({ id = 1, name = "DP-6", description = "Monitor B1", enabled = false })
	local fake_clam_wake, eng_clam_wake = mk_eng({ parked_panel }, { [desk_b1] = { disabled = true } }, { disabled = { off_ext }, lid_closed = function() return true end })
	eng_clam_wake.place(true)
	local woke_ext = fake_clam_wake.monitor_rules[#fake_clam_wake.monitor_rules]
	expect(woke_ext ~= nil and woke_ext.output == desk_b1 and woke_ext.disabled == false, "S.place(true) did not wake disabled external when last active external was unplugged in clamshell")
	expect(fake_clam_wake.dpms["DP-6"] == "on", "S.place(true) did not send dpms on to woken external DP-6")

	-- G3: Sole remaining monitor with dpms_status == false wakes when the other monitor is unplugged.
	local dark_ext = mk_mon({ id = 1, name = "DP-6", description = "Monitor B1", dpms_status = false })
	local fake_dpms, eng_dpms = mk_eng({ dark_ext }, nil, { machine = {} })
	eng_dpms.place()
	expect(fake_dpms.dpms["DP-6"] == "on", "S.place() did not wake sole remaining DPMS-off monitor")

	-- H (HAL-305): Stateful Hyprland simulator proving zero-overlap, zero-gap invariant across
	--    offline scale/rotation changes, stale layouts, hotplug/unplug, forget, and clamshell/3-screen
	--    transitions (modeling Hyprland's duplicate-"auto" no-op and 0x0 spawn on hotplug).
	local function assert_valid_geom(mons, label)
		local r = {}
		for _, m in ipairs(mons) do
			if m.name ~= "FALLBACK" and m.enabled ~= false and m.x > -10000 then
				local w, h = util.logical_size(m)
				table.insert(r, { n = m.name, x = m.x, y = m.y, w = w, h = h })
			end
		end
		if #r < 2 then return end
		for i = 1, #r - 1 do
			for j = i + 1, #r do
				local a, b = r[i], r[j]
				expect(not (a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h), "HAL-305 (" .. label .. "): overlap")
			end
		end
		local seen, q, cnt, hd = { [1] = true }, { 1 }, 1, 1
		while hd <= #q do
			local a = r[q[hd]]; hd = hd + 1
			for j = 1, #r do
				local b = r[j]
				if not seen[j] and (((a.x + a.w == b.x or b.x + b.w == a.x) and a.y < b.y + b.h and b.y < a.y + a.h)
					or ((a.y + a.h == b.y or b.y + b.h == a.y) and a.x < b.x + b.w and b.x < a.x + a.w)) then
					seen[j], cnt = true, cnt + 1; table.insert(q, j)
				end
			end
		end
		expect(cnt == #r, string.format("HAL-305 (%s): gap (%d/%d connected)", label, cnt, #r))
	end

	local sim_displays, sim_rules, sim_lid = {}, {}, false
	local sim_fake = make_fake_hl({ monitors = {}, workspaces = {} })
	local function apply_sim_rule(m, r)
		m.enabled = not r.disabled
		if r.disabled then return end
		if type(r.scale) == "number" then m.scale = r.scale end
		if type(r.transform) == "number" then m.transform = r.transform end
		local px, py = tostring(r.position or ""):match("^(-?%d+)x(-?%d+)$")
		if px then m.x, m.y = tonumber(px), tonumber(py) end -- duplicate "auto" is intentionally a no-op
	end
	sim_fake.hl.monitor = function(r)
		table.insert(sim_fake.monitor_rules, r)
		if r.output ~= "" then sim_rules[r.output] = r end
		for _, m in ipairs(sim_fake.monitors) do
			if m.name == r.output or (m.description and "desc:" .. m.description == r.output) then apply_sim_rule(m, r) end
		end
	end
	local sim_eng = ws_mod.create({ hl = sim_fake.hl, machine = machine_cfg, lid_closed = function() return sim_lid end, load_displays = function() return sim_displays end })
	local function sim_plug(m)
		table.insert(sim_fake.monitors, m)
		local r = sim_rules["desc:" .. m.description] or sim_rules[m.name]
		if r then apply_sim_rule(m, r) else m.x, m.y = 0, 0 end
	end

	for idx, sc in ipairs({ 0.8, 1.0, 1.1, 1.2, 1.25, 1.5 }) do
		local rot = (idx % 2 == 0) and 1 or 0
		sim_displays = { [panel] = { scale = sc }, [desk_a] = { scale = 1.1, transform = rot }, ["layout:" .. desk_a .. "|" .. panel] = { [panel] = "0x160", [desk_a] = "1745x0" } }
		local m_edp = mk_mon({ description = "Panel A", scale = sc })
		local m_ext = mk_mon({ id = 1, name = "DP-4", description = "Monitor A", width = 2560, height = 1440, scale = 1.1, transform = rot })
		sim_fake.monitors, sim_rules, sim_lid = { m_edp }, {}, false
		sim_eng.init_rules(); sim_eng.place(false)
		sim_plug(m_ext); sim_eng.place(false); assert_valid_geom(sim_fake.monitors, "hotplug sc=" .. sc)
		if sc == 1.2 and rot == 0 then expect(m_edp.x == 0 and m_edp.y == 160 and m_ext.x == 1600 and m_ext.y == 0, "HAL-305: expected 0x160 + 1600x0") end
		sim_eng.forget(panel); assert_valid_geom(sim_fake.monitors, "forget sc=" .. sc)
		sim_lid = true; sim_eng.place(true); assert_valid_geom(sim_fake.monitors, "clamshell sc=" .. sc)
		sim_lid = false; sim_eng.place(false); assert_valid_geom(sim_fake.monitors, "lid-open sc=" .. sc)
		sim_displays[desk_b1], sim_displays[desk_b2] = { scale = 0.9 }, { scale = 0.9 }
		sim_fake.monitors = { m_edp }; sim_eng.place(false)
		sim_plug(mk_mon({ id = 2, name = "DP-5", description = "Monitor B1", scale = 0.9 })); sim_eng.place(false); assert_valid_geom(sim_fake.monitors, "2-mon sc=" .. sc)
		sim_plug(mk_mon({ id = 3, name = "DP-6", description = "Monitor B2", x = 1920, scale = 0.9 })); sim_eng.place(false); assert_valid_geom(sim_fake.monitors, "3-mon sc=" .. sc)
		sim_lid = true; sim_eng.place(true); assert_valid_geom(sim_fake.monitors, "clamshell-2ext sc=" .. sc)
		sim_lid = false; sim_eng.place(false); assert_valid_geom(sim_fake.monitors, "lid-open-3mon sc=" .. sc)
	end

	-- Stale vertical local.lua (`320x1440` under 1.1-scaled 1309px ext) packs vertically; overlapping desktop peers pack flush.
	local m_v_edp, m_v_ext = mk_mon({ description = "Panel A", scale = 1.2 }), mk_mon({ id = 1, name = "DP-4", description = "Monitor A", width = 2560, height = 1440, scale = 1.1 })
	local fake_vert, eng_vert = mk_eng({ m_v_edp }, { [panel] = { scale = 1.2 }, [desk_a] = { scale = 1.1 } })
	eng_vert.place(false); fake_vert.monitors, fake_vert.monitor_rules = { m_v_edp, m_v_ext }, {}; eng_vert.place(false)
	local vp = rule_pos(fake_vert)
	expect(vp[desk_a] == "0x0" and vp[panel] == "363x1309", "HAL-305: vertical pack failed")

	local fake_peers, eng_peers = mk_eng(
		{ mk_mon({ id = 1, name = "DP-1", description = "Desk Left", scale = 0.9 }), mk_mon({ id = 2, name = "DP-2", description = "Desk Right", x = 1920, scale = 0.9 }) },
		{ ["desc:Desk Left"] = { scale = 0.9 }, ["desc:Desk Right"] = { scale = 0.9 }, ["layout:desc:Desk Left|desc:Desk Right"] = { ["desc:Desk Left"] = "0x0", ["desc:Desk Right"] = "1920x0" } },
		{ machine = {} }
	)
	eng_peers.place()
	local pp = rule_pos(fake_peers)
	expect(pp["desc:Desk Left"] == "0x0" and pp["desc:Desk Right"] == "2133x0", "HAL-305: peer pack failed")
end

-- 4. compact() breaks renumbering cycles, never leaves WS 1 empty, and orders by physical monitor position.
do
	local left = mk_mon({ id = 1, name = "DP-1", x = 0, width = 2560, height = 1440 })
	local right = mk_mon({ id = 0, name = "eDP-1", x = 2560, width = 1920, height = 1080 })
	local a, b, c = mk_ws(5, left), mk_ws(2, left), mk_ws(3, right)
	local fake = make_fake_hl({ monitors = { right, left }, workspaces = { c, a, b }, active_ws = b })
	ws_mod.create({ hl = fake.hl, machine = { laptop = { output = "eDP-1" }, monitors = {} } }).compact()
	-- Physical left-to-right order (DP-1 at x=0 before laptop eDP-1 at x=2560) compacted to 1..3.
	expect(b.id == 1 and a.id == 2 and c.id == 3, string.format("compact() produced unexpected ids: b=%d a=%d c=%d (expected 1,2,3)", b.id, a.id, c.id))
	expect(#fake.applied_configs == 0, "compact() unexpectedly mutated Hyprland gesture config")
end

-- 5. look.apply_ui() updates look/spacing live without clobbering Focus Mode's dim_inactive/dim_strength.
do
	local look_mod = require("hyprland.look")
	local before = #state.configs
	util.focus_dim(true)
	local after_focus = #state.configs
	look_mod.apply_ui()
	for i = after_focus + 1, #state.configs do
		local dec = state.configs[i].decoration
		expect(dec == nil or (dec.dim_inactive == nil and dec.dim_strength == nil), "look.apply_ui() clobbered Focus Mode dim settings")
	end
	expect(#state.configs > before, "look.apply_ui() did not apply config")
	util.focus_dim(false)
end

-- 6. step() stays on the requested monitor and allocates a new workspace on it (never jumps monitors).
do
	local m1 = mk_mon({ x = 910, y = 1080 })
	local m2 = mk_mon({ id = 1, name = "DP-6" })
	local ws1, ws2, ws3 = mk_ws(1, m1), mk_ws(2, m1), mk_ws(3, m2)
	m1.active_workspace, m2.active_workspace = ws1, ws3
	local fake = make_fake_hl({ monitors = { m1, m2 }, workspaces = { ws1, ws2, ws3 }, active_ws = ws1 })
	local eng = ws_mod.create({ hl = fake.hl })
	eng.step("right")
	expect(fake.active_ws == ws2, "step('right') did not focus next workspace on same monitor")
	eng.step("right")
	local last_focus = fake.focus_calls[#fake.focus_calls]
	expect(last_focus and last_focus.workspace == 4, "step('right') past end of monitor's workspaces jumped monitors instead of allocating id 4")
	-- Scrolling an unfocused monitor's bar stays on that monitor and allocates a workspace on it.
	eng.step("right", "DP-6")
	local mon_focus, ws_focus = fake.focus_calls[#fake.focus_calls - 1], fake.focus_calls[#fake.focus_calls]
	expect(mon_focus and mon_focus.monitor == "DP-6" and ws_focus and ws_focus.workspace == 4, "step('right', 'DP-6') did not allocate a new workspace on DP-6")
end

-- 7. 2D arrangement-aware focus() and throw() across T-shaped 3-monitor layout:
--    DP-6 (0,0) + DP-5 (1920,0) above eDP-1 (910,1080).
do
	local edp = mk_mon({ x = 910, y = 1080 })
	local dp6 = mk_mon({ id = 2, name = "DP-6" })
	local dp5 = mk_mon({ id = 1, name = "DP-5", x = 1920 })
	local ws_edp = mk_ws(1, edp, { visible = true })
	local ws_dp6_a = mk_ws(2, dp6, { visible = true })
	local ws_dp6_b = mk_ws(3, dp6, { visible = false })
	local ws_dp5 = mk_ws(4, dp5, { visible = true })
	edp.active_workspace, dp6.active_workspace, dp5.active_workspace = ws_edp, ws_dp6_a, ws_dp5
	local w_edp_left = mk_win("0xe1", ws_edp, { at = { x = 1000, y = 1120 }, size = { x = 800, y = 900 } })
	local w_edp_right = mk_win("0xe2", ws_edp, { at = { x = 2000, y = 1120 }, size = { x = 800, y = 900 } })
	local w_dp6 = mk_win("0x61", ws_dp6_a, { at = { x = 10, y = 40 }, size = { x = 1900, y = 1030 } })
	local w_dp5 = mk_win("0x51", ws_dp5, { at = { x = 1930, y = 40 }, size = { x = 1900, y = 1030 } })
	local fake = make_fake_hl({
		monitors = { edp, dp5, dp6 }, workspaces = { ws_edp, ws_dp6_a, ws_dp6_b, ws_dp5 },
		windows = { w_edp_left, w_dp6, w_dp5 }, active_ws = ws_edp, active_win = w_edp_left,
	})
	local eng = ws_mod.create({ hl = fake.hl })
	-- Up from left half of eDP-1 goes to DP-6.
	eng.focus("up")
	expect(fake.active_ws == ws_dp6_a, "focus('up') from left half of eDP-1 did not focus DP-6")
	-- Right on DP-6 walks its own ws_dp6_b before crossing to DP-5.
	fake.active_win = w_dp6
	eng.focus("right")
	expect(fake.active_ws == ws_dp6_b, "focus('right') on DP-6 skipped its second workspace")
	-- Right from DP-6's last workspace crosses to DP-5.
	fake.active_win = nil
	eng.focus("right")
	expect(fake.active_ws == ws_dp5, "focus('right') at edge of DP-6 did not cross to DP-5")
	-- Down from DP-5 goes to eDP-1.
	fake.active_win = w_dp5
	eng.focus("down")
	expect(fake.active_ws == ws_edp, "focus('down') from DP-5 did not focus eDP-1")
	-- Up from right half of eDP-1 goes to DP-5.
	fake.windows, fake.active_win = { w_edp_right, w_dp6, w_dp5 }, w_edp_right
	eng.focus("up")
	expect(fake.active_ws == ws_dp5, "focus('up') from right half of eDP-1 did not focus DP-5")
	-- Throw up from left half of eDP-1 moves window to DP-6's active workspace (ws_dp6_b).
	fake.windows, fake.active_ws, fake.active_win = { w_edp_left, w_dp6, w_dp5 }, ws_edp, w_edp_left
	eng.throw("up")
	expect(fake.moved_win["0xe1"] and fake.moved_win["0xe1"].workspace == ws_dp6_b.id, "throw('up') from eDP-1 did not move window to DP-6's active workspace")

	-- Disabled monitor (`enabled = false`, the real HL.Monitor field) is ignored by neighbor_monitor,
	-- and carry() uses `follow = false` (not ignored `silent = true`).
	local dp_off = mk_mon({ id = 3, name = "DP-7", x = 3840, enabled = false })
	local ws_dp5_b = mk_ws(5, dp5)
	local w_dp5_b = mk_win("0x52", ws_dp5, { at = { x = 2000, y = 40 }, size = { x = 800, y = 900 } })
	local fake_off = make_fake_hl({
		monitors = { dp5, dp_off }, workspaces = { ws_dp5, ws_dp5_b },
		windows = { w_dp5, w_dp5_b }, active_ws = ws_dp5, active_win = w_dp5,
	})
	ws_dp5.windows = 2
	local eng_off = ws_mod.create({ hl = fake_off.hl })
	eng_off.focus("right")
	expect(fake_off.active_ws == ws_dp5_b, "focus('right') did not stay on DP-5's own workspaces")
	eng_off.carry(w_dp5, "right")
	expect(fake_off.moved_win["0x51"] and fake_off.moved_win["0x51"].follow == false, "carry() did not pass follow = false to hl.dsp.window.move")

	-- Cross-monitor and cross-workspace directional focus() lands on the entry-side window
	-- (matching throw() spatial order: right -> leftmost, left -> rightmost, up -> bottommost),
	-- while fullscreen targets still delegate to focus_workspace().
	local w_dp6_left = mk_win("0x6a", ws_dp6_a, { at = { x = 10, y = 40 }, size = { x = 940, y = 1030 } })
	local w_dp6_right = mk_win("0x6b", ws_dp6_a, { at = { x = 960, y = 40 }, size = { x = 940, y = 1030 } })
	dp6.active_workspace = ws_dp6_a
	dp5.active_workspace = ws_dp5
	ws_dp6_a.visible = true
	local fake_entry = make_fake_hl({
		monitors = { edp, dp6, dp5 }, workspaces = { ws_edp, ws_dp6_a, ws_dp6_b, ws_dp5 },
		windows = { w_edp_left, w_dp6_left, w_dp6_right, w_dp5 }, active_ws = ws_edp, active_win = w_edp_left,
	})
	local eng_entry = ws_mod.create({ hl = fake_entry.hl })
	-- Moving right from DP-6 onto DP-5's [left | right] focuses the leftmost window directly (HAL-426).
	local w_dp5_left = mk_win("0x5a", ws_dp5, { at = { x = 1930, y = 40 }, size = { x = 940, y = 1030 } })
	local w_dp5_right = mk_win("0x5b", ws_dp5, { at = { x = 2880, y = 40 }, size = { x = 940, y = 1030 } })
	fake_entry.windows = { w_edp_left, w_dp6_left, w_dp6_right, w_dp5_left, w_dp5_right }
	fake_entry.active_ws, fake_entry.active_win, fake_entry.focus_calls = ws_dp6_b, nil, {}
	eng_entry.focus("right")
	expect(#fake_entry.focus_calls == 1 and fake_entry.focus_calls[1].window == w_dp5_left, "HAL-426: focus('right') across monitors did not focus leftmost window on target monitor")
	-- Moving left across workspaces onto non-visible ws_dp6_a switches workspace then focuses rightmost window.
	ws_dp6_a.visible = false
	fake_entry.focus_calls, fake_entry.active_ws, fake_entry.active_win = {}, ws_dp6_b, nil
	eng_entry.focus("left")
	expect(#fake_entry.focus_calls == 2 and fake_entry.focus_calls[1].workspace == ws_dp6_a.id and fake_entry.focus_calls[2].window == w_dp6_right, "HAL-426: focus('left') across workspaces did not focus rightmost window")
	-- Fullscreen target workspace falls back to focus_workspace instead of overriding window focus.
	ws_dp5.has_fullscreen = true
	fake_entry.focus_calls, fake_entry.active_ws, fake_entry.active_win = {}, ws_dp6_b, nil
	eng_entry.focus("right")
	expect(#fake_entry.focus_calls == 1 and fake_entry.focus_calls[1].workspace == ws_dp5.id, "HAL-426: fullscreen target should focus workspace directly")
	ws_dp5.has_fullscreen = false

	-- Regression (HAL-306): if Hyprland leaves a neighbor monitor's `active_workspace` pointing at
	-- a foreign workspace owned by the current monitor, focus(), throw(), and step() must ignore
	-- the stale foreign reference and target the neighbor's own workspace (or allocate one).
	local m_left = mk_mon({ id = 0, name = "eDP-1", x = 0, y = 160, scale = 1.2 })
	local m_right = mk_mon({ id = 1, name = "DP-4", x = 1600, y = 0, width = 2560, height = 1440, scale = 1.1 })
	local ws_l = mk_ws(3, m_left, { visible = true })
	local ws_r = mk_ws(4, m_right, { visible = true })
	m_left.active_workspace = ws_l
	m_right.active_workspace = ws_l -- stale foreign active_workspace pointing at eDP-1's ws 3
	local w_l = mk_win("0x306a", ws_l, { at = { x = 10, y = 200 }, size = { x = 1580, y = 860 } })
	local fake_foreign = make_fake_hl({
		monitors = { m_left, m_right }, workspaces = { ws_l, ws_r },
		windows = { w_l }, active_ws = ws_l, active_win = w_l,
	})
	local eng_foreign = ws_mod.create({ hl = fake_foreign.hl })
	eng_foreign.focus("right")
	expect(fake_foreign.active_ws == ws_r, "HAL-306: focus('right') deadlocked on foreign active_workspace instead of focusing DP-4's ws 4")
	fake_foreign.active_ws, fake_foreign.active_win, fake_foreign.moved_win = ws_l, w_l, {}
	eng_foreign.throw("right")
	expect(fake_foreign.moved_win["0x306a"] and fake_foreign.moved_win["0x306a"].workspace == ws_r.id, "HAL-306: throw('right') did not move window to DP-4's ws 4")
	-- Also when the neighbor monitor has zero workspaces listed, throw('right') allocates one on it.
	fake_foreign.workspaces, fake_foreign.active_ws, fake_foreign.active_win, fake_foreign.moved_win = { ws_l }, ws_l, w_l, {}
	eng_foreign.throw("right")
	expect(fake_foreign.moved_win["0x306a"] and fake_foreign.moved_win["0x306a"].workspace == 4, "HAL-306: throw('right') to empty neighbor did not allocate new workspace on DP-4")

	-- Regression (HAL-344): compact() skips parked-locked ids, new_first() shifts only the contiguous run
	-- (surviving expired refs), throw() dispatches cleanly without cursor/no_anim hacks and clamps floats,
	-- place(false) unparks stranded panels, and workspace.removed defers compaction.
	local pk_edp = mk_mon({ id = 0, name = "eDP-1", x = -20000, y = -20000 })
	local pk_ext = mk_mon({ id = 1, name = "DP-4", x = 0, width = 2560, height = 1440, focused = true })
	local ws_pk = mk_ws(1, pk_edp, { windows = 0 })
	local ws_e1, ws_e2 = mk_ws(2, pk_ext, { windows = 1 }), mk_ws(3, pk_ext, { windows = 1 })
	pk_edp.active_workspace, pk_ext.active_workspace = ws_pk, ws_e2
	local fake_pk = make_fake_hl({ monitors = { pk_edp, pk_ext }, workspaces = { ws_pk, ws_e1, ws_e2 }, active_ws = ws_e2 })
	local eng_pk = ws_mod.create({ hl = fake_pk.hl, machine = { laptop = { output = "eDP-1" }, monitors = {} } })
	table.insert(fake_pk.workspaces, mk_ws(eng_pk.PARKED_WS, nil, { windows = 0 }))
	eng_pk.place(true)
	eng_pk.compact()
	expect(ws_e1.id < 500 and ws_e2.id < 500, string.format("HAL-344: compact() stranded workspace at temp id: e1=%d e2=%d", ws_e1.id, ws_e2.id))

	-- new_first() via left overshoot shifts only contiguous occupied ids (reusing gaps) and survives id == nil.
	local nf_l = mk_mon({ id = 0, name = "eDP-1", x = 0, y = 160 })
	local nf_r = mk_mon({ id = 1, name = "DP-4", x = 1920, y = 0, width = 2560, height = 1440 })
	local nf_ws1, nf_ws3, nf_expired = mk_ws(1, nf_l, { windows = 2 }), mk_ws(3, nf_r, { windows = 1 }), mk_ws(nil, nil, { windows = 0 })
	local nf_win = mk_win("0x344a", nf_ws1, { at = { x = 2, y = 166 }, size = { x = 1916, y = 1072 } })
	local fake_nf = make_fake_hl({ monitors = { nf_l, nf_r }, workspaces = { nf_ws1, nf_ws3, nf_expired }, windows = { nf_win }, active_ws = nf_ws1, active_win = nf_win })
	ws_mod.create({ hl = fake_nf.hl }).throw("left")
	expect(nf_ws1.id == 2 and nf_ws3.id == 3, string.format("HAL-344: new_first() shifted past existing gap: ws1=%d ws3=%d (expected 2,3)", nf_ws1.id, nf_ws3.id))

	-- Cross-monitor throw('left') never warps cursor or toggles no_anim, and clamps oversized floating windows.
	local th_l = mk_mon({ id = 0, name = "eDP-1", x = 0, y = 160, reserved = { top = 30, right = 0, bottom = 0, left = 0 } })
	local th_r = mk_mon({ id = 1, name = "DP-4", x = 1920, y = 0, width = 2560, height = 1440, scale = 1.1 })
	local th_ws_l = mk_ws(1, th_l, { visible = true, windows = 1 })
	local th_ws_r = mk_ws(2, th_r, { visible = true, windows = 1 })
	th_l.active_workspace, th_r.active_workspace = th_ws_l, th_ws_r
	local th_win = mk_win("0x344w", th_ws_r, { floating = true, at = { x = 2000, y = 50 }, size = { x = 2100, y = 1200 } })
	local fake_th = make_fake_hl({
		monitors = { th_l, th_r }, workspaces = { th_ws_l, th_ws_r }, windows = { th_win },
		active_ws = th_ws_r, active_win = th_win,
		configs = { ["general.gaps_out"] = 0, ["general.border_size"] = 2 },
	})
	ws_mod.create({ hl = fake_th.hl }).throw("left")
	for _, cmd in ipairs(fake_th.dispatches) do
		expect(cmd.kind ~= "cursor.move" and cmd.kind ~= "window.set_prop" and cmd.kind ~= "workspace.change_id",
			"HAL-344: cross-monitor throw dispatched fragile side effect: " .. tostring(cmd.kind))
	end
	expect(fake_th.resized["0x344w"] and fake_th.resized["0x344w"].x == 1916 and fake_th.resized["0x344w"].y == 1046,
		"HAL-344: cross-monitor throw did not clamp oversized floating window to destination monitor")

	-- place(false) with position='auto' still unparks a panel stranded at x <= -10000 even if applied == 'auto'.
	local st_edp = mk_mon({ id = 0, name = "eDP-1", description = "Panel A", x = 0, y = 0 })
	local fake_st = make_fake_hl({ monitors = { st_edp }, workspaces = {} })
	local eng_st = ws_mod.create({ hl = fake_st.hl, machine = { laptop = { output = "desc:Panel A" }, monitors = {} } })
	eng_st.place(false)
	st_edp.x, st_edp.y, fake_st.monitor_rules = -20000, -20000, {}
	eng_st.place(false)
	expect(#fake_st.monitor_rules == 1 and fake_st.monitor_rules[1].position == "auto",
		"HAL-344: place(false) left panel stranded at -20000x-20000 when position == applied == 'auto'")

	-- Live event wiring has no window.move_to_workspace mutation hook and defers workspace.removed compaction.
	expect(state.events["window.move_to_workspace"] == nil, "HAL-344: window.move_to_workspace must not hook synchronous workspace mutations")
	local disp_n = #state.dispatches
	for _, fn in ipairs(state.events["workspace.removed"] or {}) do fn() end
	expect(#state.dispatches == disp_n, "HAL-344: workspace.removed dispatched synchronously instead of deferring")

	-- Regression (HAL-388): throwing a tiled window into an occupied neighbor workspace focuses the
	-- entry-side window and preselects the entry edge without cursor warping (left -> right edge, right -> left edge).
	local e_mon = mk_mon({ id = 0, name = "DP-2", x = 0, y = 0, width = 2560, height = 1440, focused = true })
	local e_ws1 = mk_ws(1, e_mon, { windows = 2 })
	local e_ws2 = mk_ws(2, e_mon, { visible = true, windows = 1 })
	e_mon.active_workspace = e_ws2
	local e_left = mk_win("0x388a", e_ws1, { at = { x = 10, y = 40 }, size = { x = 1260, y = 1390 } })
	local e_right = mk_win("0x388b", e_ws1, { at = { x = 1290, y = 40 }, size = { x = 1260, y = 1390 } })
	local e_moving = mk_win("0x388m", e_ws2, { at = { x = 10, y = 40 }, size = { x = 2540, y = 1390 } })
	local fake_e = make_fake_hl({
		monitors = { e_mon }, workspaces = { e_ws1, e_ws2 }, windows = { e_left, e_right, e_moving },
		active_ws = e_ws2, active_win = e_moving,
	})
	ws_mod.create({ hl = fake_e.hl }).throw("left")
	expect(#fake_e.dispatches == 3, "HAL-388: expected focus + preselect + move, got " .. tostring(#fake_e.dispatches))
	expect(fake_e.dispatches[1].kind == "focus" and fake_e.dispatches[1].args[1].window == e_right,
		"HAL-388: throw('left') must focus rightmost window on left workspace")
	expect(fake_e.dispatches[2].kind == "layout" and fake_e.dispatches[2].args[1] == "preselect r",
		"HAL-388: throw('left') must preselect right edge before moving")
	expect(fake_e.dispatches[3].kind == "window.move" and fake_e.dispatches[3].args[1].workspace == 1,
		"HAL-388: throw('left') must move active window to workspace 1")
	for _, cmd in ipairs(fake_e.dispatches) do
		expect(cmd.kind ~= "cursor.move" and cmd.kind ~= "window.set_prop",
			"HAL-388: throw('left') must not use cursor warp or no_anim: " .. tostring(cmd.kind))
	end

	-- Mirror check: throwing right focuses the leftmost window on the right workspace and preselects left.
	local fake_er = make_fake_hl({
		monitors = { e_mon }, workspaces = { e_ws1, e_ws2 }, windows = { e_left, e_right, e_moving },
		active_ws = e_ws1, active_win = e_right,
	})
	e_mon.active_workspace = e_ws1
	e_moving.workspace = e_ws2
	ws_mod.create({ hl = fake_er.hl }).throw("right")
	expect(fake_er.dispatches[1].kind == "focus" and fake_er.dispatches[1].args[1].window == e_moving,
		"HAL-388: throw('right') must focus leftmost window on right workspace")
	expect(fake_er.dispatches[2].kind == "layout" and fake_er.dispatches[2].args[1] == "preselect l",
		"HAL-388: throw('right') must preselect left edge before moving")
	-- Regression (HAL-417): disabling a monitor moves occupied workspaces off it silently before
	-- disabling (avoiding m_lastMonitor tagging), and workspaces Hyprland pulls onto a re-enabled or
	-- replugged monitor are returned to their prior active monitor without stealing focus/specials.
	local m_off = mk_mon({ id = 0, name = "DP-1", description = "Left", x = 0, y = 0, focused = false })
	local m_use = mk_mon({ id = 1, name = "DP-2", description = "Right", x = 1920, y = 0, focused = true })
	local w_off = mk_ws(1, m_off, { windows = 2 })
	local w_off_empty = mk_ws(2, m_off, { windows = 0 })
	local w_use = mk_ws(3, m_use, { windows = 1 })
	m_off.active_workspace, m_use.active_workspace = w_off, w_use
	local fake_dis = make_fake_hl({ monitors = { m_off, m_use }, workspaces = { w_off, w_off_empty, w_use }, active_ws = w_use })
	local eng_dis = ws_mod.create({ hl = fake_dis.hl })
	expect(eng_dis.disable("desc:Left") == true, "HAL-417: disable() returned false with peer monitor active")
	expect(w_off.monitor == m_use and w_off_empty.monitor == m_off, "HAL-417: disable() must move only occupied workspaces off disabled monitor")
	local mv_cmd = lookup_by(fake_dis.dispatches, "kind", "workspace.move")
	expect(mv_cmd ~= nil and mv_cmd.args[1].silent == true, "HAL-417: disable() must move workspaces with silent = true")
	local last_mr = fake_dis.monitor_rules[#fake_dis.monitor_rules]
	expect(last_mr ~= nil and last_mr.output == "desc:Left" and last_mr.disabled == true, "HAL-417: disable() did not apply disabled=true rule")
	-- Refuses to disable the sole remaining active monitor.
	fake_dis.monitors, fake_dis.monitor_rules = { m_use }, {}
	expect(eng_dis.disable("desc:Right") == false and #fake_dis.monitor_rules == 0, "HAL-417: disable() must refuse to disable the only active display")

	-- Layer 2: direct disable / physical replug where Hyprland pulls workspaces onto connecting monitor.
	local set_ws_called, set_sp_called = nil, nil
	local m_h2 = mk_mon({ id = 1, name = "DP-2", x = 1920, focused = true })
	function m_h2:set_workspace(ws) set_ws_called = ws; self.active_workspace = ws end
	function m_h2:set_special_workspace(sp) set_sp_called = sp; self.active_special_workspace = sp end
	local ws_a, ws_b, ws_c = mk_ws(1, m_h2, { windows = 1 }), mk_ws(2, m_h2, { windows = 1 }), mk_ws(3, m_h2, { windows = 1 })
	local sp_notes = mk_ws(nil, m_h2, { name = "special:notes", special = true, windows = 1 })
	m_h2.active_workspace, m_h2.active_special_workspace = ws_a, sp_notes
	local fake_pull = make_fake_hl({ monitors = { m_h2 }, workspaces = { ws_a, ws_b, ws_c, sp_notes }, active_ws = ws_a })
	fake_pull.hl.get_workspace = function(sel)
		if type(sel) == "string" then return lookup_by(fake_pull.workspaces, "name", sel) end
		return lookup_by(fake_pull.workspaces, "id", sel)
	end
	local eng_pull = ws_mod.create({ hl = fake_pull.hl })
	-- Simulate Hyprland CMonitor::onConnect(DP-1): DP-1 appears with active_workspace=nil,
	-- Hyprland switches DP-2 to ws_c (closing special), and pulls ws_a & ws_b onto DP-1.
	local m_h1 = mk_mon({ id = 0, name = "DP-1", x = 0, focused = false, active_workspace = nil })
	table.insert(fake_pull.monitors, m_h1)
	m_h2.active_workspace, m_h2.active_special_workspace = ws_c, nil
	eng_pull.snapshot(ws_c) -- event payload must NOT act as force=true or clobber saved state
	ws_a.monitor, ws_b.monitor = m_h1, m_h1
	eng_pull.on_workspace_move(ws_a)
	eng_pull.on_workspace_move(ws_b)
	eng_pull.compact() -- deferred while pulled workspaces are pending
	m_h1.active_workspace = ws_b
	expect(eng_pull.restore_pulled() == true, "HAL-417: restore_pulled() did not return pulled workspaces")
	expect(ws_a.monitor == m_h2 and ws_b.monitor == m_h2 and ws_c.monitor == m_h2, "HAL-417: pulled workspaces did not stay on DP-2")
	expect(set_ws_called == ws_a and m_h2.active_workspace == ws_a, "HAL-417: DP-2 did not restore its active workspace via set_workspace")
	expect(set_sp_called == sp_notes and m_h2.active_special_workspace == sp_notes, "HAL-417: DP-2 did not restore its active special workspace")
	expect(#fake_pull.focus_calls == 0, "HAL-417: restore_pulled() must not dispatch focus (would warp cursor)")

	-- When the prior monitor vanished (last active unplugged, disabled monitor woken), keep workspaces on the woken monitor.
	local m_sole = mk_mon({ id = 0, name = "DP-1", x = 0, focused = true, active_workspace = nil })
	fake_pull.monitors = { m_sole } -- DP-2 is gone
	ws_a.monitor = m_sole
	eng_pull.on_workspace_move(ws_a)
	m_sole.active_workspace = ws_a
	expect(eng_pull.restore_pulled() == false and ws_a.monitor == m_sole, "HAL-417: workspaces must stay on woken monitor when prior monitor is gone")
	expect(type(ws_mod.disable) == "function", "HAL-417: workspaces.disable must be exported")
end

-- 8. util.focus_app prefers non-special window whose title matches the hint.
do
	local focused = nil
	local ws_norm = mk_ws(4, nil)
	local ws_spec = mk_ws(-99, nil, { name = "special:calendar", special = true })
	local w_other = mk_win("0x1", ws_norm, { class = "browser", title = "Docs - Browser", focus_history_id = 0 })
	local w_target = mk_win("0x2", ws_norm, { class = "browser", title = "Chat - Browser", focus_history_id = 2 })
	local w_spec = mk_win("0x3", ws_spec, { class = "browser", title = "Chat Special", focus_history_id = 1 })
	with_hl({
		get_windows = function() return { w_other, w_target, w_spec } end,
		dispatch = function(cmd)
			if type(cmd) == "table" and cmd.kind == "focus" and type(cmd.args[1]) == "table" then focused = cmd.args[1].window end
		end,
	}, function() util.focus_app("browser", "Chat") end)
	expect(focused == w_target, "util.focus_app did not prefer non-special window matching title hint")
end

-- 8c. util.focus_app falls back to reverse-DNS class tail (e.g. firefox -> org.mozilla.firefox).
do
	local focused = nil
	local ws_norm = mk_ws(4, nil)
	local w_ff = mk_win("0x5", ws_norm, { class = "org.mozilla.firefox", title = "Docs - Firefox", focus_history_id = 1 })
	with_hl({
		get_windows = function() return { w_ff } end,
		dispatch = function(cmd)
			if type(cmd) == "table" and cmd.kind == "focus" and type(cmd.args[1]) == "table" then focused = cmd.args[1].window end
		end,
	}, function() util.focus_app("firefox", "Docs") end)
	expect(focused == w_ff, "util.focus_app did not match reverse-DNS browser class tail")
end

-- 8b. util.focus_pid picks the non-special window matching PID and title hint.
do
	local focused = nil
	local ws_norm = mk_ws(4, nil)
	local w_other = mk_win("0x1", ws_norm, { class = "ardia", title = "Docs", pid = 200, focus_history_id = 0 })
	local w_pwa = mk_win("0x4", ws_norm, { class = "chrome-youtube.com__-Default", title = "Track - YouTube", pid = 200, focus_history_id = 2 })
	with_hl({
		get_windows = function() return { w_other, w_pwa } end,
		get_layers = function() return {} end,
		dispatch = function(cmd)
			if type(cmd) == "table" and cmd.kind == "focus" and type(cmd.args[1]) == "table" then focused = cmd.args[1].window end
		end,
	}, function() util.focus_pid("200", "Track") end)
	expect(focused == "address:0x4", "util.focus_pid did not focus the matching PID/title window, got " .. tostring(focused))
end

-- Toggling a special workspace whose app window was moved onto a regular workspace focuses it.
do
	local quickapps_mod = require("hyprland.quickapps")
	local regular_ws = mk_ws(2, nil)
	local moved_win = mk_win("0xdead", regular_ws, { class = "com.example.AppA", title = "AppA" })
	local recorded = {}

	with_fields(quickapps_mod.list, { ai = { id = "ai", key = "A", desc = "AI", exe = "app-a", class = "com\\.example\\.AppA" } }, function()
		with_hl({
			get_windows = function(opts) return (type(opts) == "table" and opts.workspace == "special:ai") and {} or { moved_win } end,
			get_active_special_workspace = function() return { name = "special:music", special = true } end,
			get_layers = function() return {} end,
			dispatch = function(cmd) table.insert(recorded, cmd) end,
		}, function() quickapps_mod.toggle("ai") end)
	end)

	expect(#recorded == 2 and recorded[1].kind == "workspace.toggle_special" and recorded[1].args[1] == "music"
		and recorded[2].kind == "focus" and recorded[2].args[1].window == moved_win,
		"quickapps.toggle did not hide open special and focus moved regular window")
end

-- Regression tests (HAL-173, HAL-212): cross-monitor quick-app animation behavior.
-- Hidden special opening on another monitor suppresses per-window swoop (`no_anim = 1` -> unset);
-- already-visible special moving to another monitor keeps `windowsMove` animated; rapid toggles
-- across monitors never leave `no_anim` stuck or prematurely unset a newer suppression.
do
	local quickapps_mod = require("hyprland.quickapps")
	local mon_a = mk_mon({ id = 0, name = "DP-4" })
	local mon_b = mk_mon({ id = 1, name = "DP-5" })
	local mon_c = mk_mon({ id = 2, name = "eDP-1" })
	local ws_b, ws_c = mk_ws(2, mon_b), mk_ws(3, mon_c)
	local cal_ws = mk_ws(-99, nil, { name = "special:calendar", special = true })
	local tasks_ws = mk_ws(-98, nil, { name = "special:tasks", special = true })
	local cal_win = mk_win("0xca1", cal_ws, { class = "calendar", monitor = mon_a })

	local active_ws, active_special = ws_b, nil
	local recorded, timers, no_anim_state = {}, {}, {}

	with_hl({
		get_monitors = function() return { mon_a, mon_b, mon_c } end,
		get_windows = function() return { cal_win } end,
		get_active_workspace = function() return active_ws end,
		get_active_special_workspace = function() return active_special end,
		get_layers = function() return {} end,
		dispatch = function(cmd)
			table.insert(recorded, cmd)
			if type(cmd) == "table" and cmd.kind == "window.set_prop" and type(cmd.args[1]) == "table" then
				local a = cmd.args[1]
				if a.prop == "no_anim" and a.window and a.window.address then no_anim_state[a.window.address] = a.value end
			end
		end,
		timer = spy_timer(function() return timers end),
	}, function()
		-- (a) HAL-173: Hidden special on DP-4 opening on DP-5 suppresses window move anim, then unsets it.
		mon_a.active_special_workspace, mon_b.active_special_workspace, mon_c.active_special_workspace = nil, nil, nil
		cal_win.monitor, active_ws, active_special, recorded, timers = mon_a, ws_b, nil, {}, {}
		quickapps_mod.toggle("calendar")
		expect(#recorded == 2 and recorded[1].kind == "window.set_prop" and recorded[1].args[1].prop == "no_anim"
			and recorded[1].args[1].value == "1" and recorded[2].kind == "workspace.toggle_special" and recorded[2].args[1] == "calendar",
			"HAL-173: hidden special cross-monitor open did not set no_anim=1 before toggle_special")
		expect(#timers == 1, "HAL-173: hidden special cross-monitor open did not schedule unset timer")
		timers[1].fn()
		expect(no_anim_state["0xca1"] == "unset", "HAL-173: unset timer did not restore no_anim=unset")

		-- (b) HAL-212: Already-visible special on DP-4 moving to DP-5 must NOT set no_anim=1.
		mon_a.active_special_workspace, mon_b.active_special_workspace = cal_ws, nil
		cal_win.monitor, active_ws, active_special, recorded, timers = mon_a, ws_b, nil, {}, {}
		quickapps_mod.toggle("calendar")
		expect(#recorded == 1 and recorded[1].kind == "workspace.toggle_special" and recorded[1].args[1] == "calendar",
			"HAL-212: already-visible special moving to another monitor unexpectedly suppressed window animation")
		expect(#timers == 0, "HAL-212: already-visible special move should not schedule no_anim timer")

		-- (b2) HAL-212: Same when another special (tasks) is currently showing on target monitor DP-5.
		mon_a.active_special_workspace, mon_b.active_special_workspace, active_special, recorded, timers = cal_ws, tasks_ws, tasks_ws, {}, {}
		quickapps_mod.toggle("calendar")
		expect(#recorded == 1 and recorded[1].kind == "workspace.toggle_special",
			"HAL-212: already-visible special replacing another special on target monitor suppressed animation")

		-- (c) Rapid toggle stress: overlapping hidden cross-monitor opens do not prematurely unset,
		--     and moving the now-visible special immediately clears any pending suppression.
		mon_a.active_special_workspace, mon_b.active_special_workspace, mon_c.active_special_workspace = nil, nil, nil
		active_special, recorded, timers, cal_win.monitor, active_ws = nil, {}, {}, mon_a, ws_b
		quickapps_mod.toggle("calendar") -- hidden A -> B (gen 1, timer 1)
		local t1 = timers[#timers]
		cal_win.monitor, active_ws = mon_b, ws_c
		quickapps_mod.toggle("calendar") -- hidden B -> C before t1 fires (gen 2, timer 2)
		local t2 = timers[#timers]
		t1.fn()
		expect(no_anim_state["0xca1"] == "1", "HAL-212: stale timer from earlier cross-monitor open prematurely cleared no_anim")
		-- Now calendar is visible on C; user moves it to B before t2 fires.
		mon_c.active_special_workspace, cal_win.monitor, active_ws, recorded = cal_ws, mon_c, ws_b, {}
		quickapps_mod.toggle("calendar")
		expect(#recorded == 2 and recorded[1].kind == "window.set_prop" and recorded[1].args[1].value == "unset"
			and recorded[2].kind == "workspace.toggle_special",
			"HAL-212: moving already-visible special while prior suppression timer pending did not clear no_anim first")
		-- Firing stale t2 afterwards is a no-op and leaves no_anim unset.
		recorded = {}
		t2.fn()
		expect(#recorded == 0 and no_anim_state["0xca1"] == "unset", "HAL-212: stale timer dispatched after suppression was already cleared")

		-- (d) MTBF stress: 20 rapid alternating hidden opens and already-visible moves across 3 monitors
		--     leave no_anim cleanly unset once timers drain.
		local mons = { mon_a, mon_b, mon_c }
		local wss = { mk_ws(1, mon_a), ws_b, ws_c }
		timers = {}
		for i = 1, 20 do
			local src = mons[((i - 1) % 3) + 1]
			mon_a.active_special_workspace, mon_b.active_special_workspace, mon_c.active_special_workspace = nil, nil, nil
			if i % 2 == 0 then src.active_special_workspace = cal_ws end
			cal_win.monitor, active_ws, active_special = src, wss[(i % 3) + 1], nil
			quickapps_mod.toggle("calendar")
		end
		for _, t in ipairs(timers) do t.fn() end
		expect(no_anim_state["0xca1"] == "unset", "HAL-212: rapid cross-monitor toggles left no_anim stuck at " .. tostring(no_anim_state["0xca1"]))
	end)
end

-- Regression test (HAL-120): cold-starting a Chromium/Ardia webapp special must keep
-- restored main browser windows off the special workspace (at w[0] and during the
-- startup race), while leaving the matching webapp window, floating dialogs, and
-- class-less terminal specials untouched.
do
	local quickapps_mod = require("hyprland.quickapps")
	local mon = mk_mon()
	local regular_ws = mk_ws(3, mon, { windows = 0 })
	local tasks_ws = mk_ws(-98, mon, { name = "special:tasks", special = true, is_empty = true })
	local activity_ws = mk_ws(-97, mon, { name = "special:activity", special = true, is_empty = true })
	mon.active_workspace, mon.active_special_workspace = regular_ws, tasks_ws

	local recorded, timers = {}, {}
	local function fire(ev, payload)
		for _, fn in ipairs(state.events[ev] or {}) do fn(payload) end
	end

	with_fields(quickapps_mod.list, {
		tasks = { id = "tasks", key = "T", desc = "Tasks", exe = "webapp chromium ardia https://tasks.example.ts.net", class = ".*-tasks\\.example\\.ts\\.net_.*" },
		activity = { id = "activity", key = "R", desc = "Activity Monitor", exe = "ghostty +new-window -e btop" },
	}, function()
		with_hl({
			dispatch = function(cmd) table.insert(recorded, cmd) end,
			exec_cmd = noop,
			get_windows = function() return {} end,
			get_active_workspace = function() return regular_ws end,
			timer = spy_timer(function() return timers end),
		}, function()
			-- (a) Restored main browser window landing on special:tasks at w[0] moves silently to workspace 3.
			local restored_browser = mk_win("0x101", tasks_ws, { class = "ardia", title = "Ardia" })
			fire("window.open", restored_browser)
			expect(#recorded == 1 and recorded[1].kind == "window.move" and recorded[1].args[1].workspace == 3
				and recorded[1].args[1].window == restored_browser and recorded[1].args[1].follow == false,
				"HAL-120: restored browser window on special:tasks was not moved silently to regular workspace 3")

			-- (b) Matching webapp window stays on special:tasks.
			recorded = {}
			fire("window.open", mk_win("0x102", tasks_ws, { class = "chrome-tasks.example.ts.net__-Default", title = "Tasks" }))
			expect(#recorded == 0, "HAL-120: matching webapp window was wrongly moved off special:tasks")

			-- (c) Floating dialog on special:tasks stays untouched.
			recorded = {}
			fire("window.open", mk_win("0x103", tasks_ws, { class = "ardia", title = "Open File", floating = true }))
			expect(#recorded == 0, "HAL-120: floating dialog on special:tasks was wrongly moved")

			-- (d) Terminal special without app.class stays on special:activity at w[0].
			recorded = {}
			fire("window.open", mk_win("0x104", activity_ws, { class = "com.mitchellh.ghostty", title = "btop" }))
			expect(#recorded == 0, "HAL-120: class-less terminal special window was wrongly moved off special:activity")

			-- (e) Startup race: during cold-start launch of special:tasks, a +under-special window
			--     must not dismiss special:tasks; once launch settles, +under-special dismisses as usual.
			recorded, timers = {}, {}
			fire("workspace.created", tasks_ws)
			local launch_timer = timers[#timers]
			local raced_browser = mk_win("0x105", regular_ws, { class = "ardia", tags = { "under-special" } })
			local timers_before = #timers
			fire("window.open_early", raced_browser)
			expect(#timers == timers_before, "HAL-120: restored browser window during cold-start launch scheduled special dismissal")
			if launch_timer then launch_timer.fn() end
			fire("window.open_early", raced_browser)
			expect(#timers == timers_before + 1, "HAL-120: post-launch +under-special window did not schedule special dismissal")

			-- (f) Nil/expired userdata and empty initial class do not crash or dispatch.
			recorded = {}
			fire("window.open", nil)
			fire("window.open", mk_win("0x106", nil, { class = "ardia" }))
			fire("window.open", mk_win("0x107", tasks_ws, { class = "" }))
			expect(#recorded == 0, "HAL-120: nil/empty-class window.open unexpectedly dispatched")
		end)
	end)
end

-- Regression test: util.set_bar_position toggles bar_bottom and flips gaps_out edge cleanly;
-- non-floating Bitwarden browser tabs must not warp the cursor.
do
	local util_mod = require("hyprland.util")
	local before = #state.configs
	util_mod.set_bar_position("bottom")
	expect(util_mod.bar_bottom(), "util.set_bar_position('bottom') did not set bar_bottom()")
	local last_cfg = state.configs[#state.configs]
	expect(#state.configs > before and type(last_cfg) == "table" and type(last_cfg.general) == "table"
		and last_cfg.general.gaps_out.bottom >= last_cfg.general.gaps_out.top,
		"util.set_bar_position('bottom') did not place bar gap on bottom edge")
	util_mod.set_bar_position("top")
	expect(not util_mod.bar_bottom(), "util.set_bar_position('top') did not clear bar_bottom()")

	local disp_before = #state.dispatches
	for _, fn in ipairs(state.events["window.open"] or {}) do
		fn({ class = "firefox", title = "Bitwarden", floating = false, at = { x = 0, y = 0 }, size = { x = 800, y = 600 } })
	end
	expect(#state.dispatches == disp_before, "non-floating Bitwarden window triggered cursor warp")

	-- Regression test (HAL-258): nested sandbox Hyprland rule matches Aquamarine's app_id
	-- and sends it silently off-screen; toggling sandbox without a marker is a clean no-op.
	local nested_rule = lookup_by(state.window_rules, "name", "sandbox-nested-hyprland")
	expect(nested_rule ~= nil and tostring(nested_rule.match and nested_rule.match.class or ""):find("aquamarine", 1, true),
		"sandbox-nested-hyprland rule must match Aquamarine's 'aquamarine' app_id")
	expect(nested_rule.workspace == "special:sandbox-init silent" and nested_rule.no_anim and nested_rule.no_initial_focus,
		"sandbox-nested-hyprland must route silently with no_anim and no_initial_focus")
	local disp_sb = #state.dispatches
	require("hyprland.quickapps").toggle("sandbox")
	expect(#state.dispatches == disp_sb, "quickapps.toggle('sandbox') unexpectedly dispatched when no sandbox marker exists")

	-- Regression test (HAL-277 / HAL-360): bar-peek timer emits exact cursor monitor over fullscreen
	-- special or regular workspaces, survives multi-monitor hover transitions, and re-arms on workspace events.
	local fs_special = { name = "special:terminal", special = true, has_fullscreen = true }
	local normal_ws = { id = 1, name = "1", special = false, has_fullscreen = false }
	local fs_ws2 = { id = 2, name = "2", special = false, has_fullscreen = true }
	local mon = { name = "DP-1", x = 0, y = 0, width = 1920, height = 1080, scale = 1, active_workspace = normal_ws, active_special_workspace = fs_special }
	local mon2 = { name = "DP-2", x = 1920, y = 0, width = 1920, height = 1080, scale = 1, active_workspace = fs_ws2 }
	local orig_cursor, orig_mon_cur, orig_workspaces =
		hl.get_cursor_pos, hl.get_monitor_at_cursor, hl.get_workspaces
	local cur_pos, cur_mon = { x = 500, y = 0 }, mon
	hl.get_cursor_pos = function() return cur_pos end
	hl.get_monitor_at_cursor = function() return cur_mon end
	hl.get_workspaces = function() return { normal_ws, fs_special, fs_ws2 } end
	local peek_before = #state.dispatches
	for _, t in ipairs(state.timers) do t.enabled = false end
	for _, fn in ipairs(state.events["window.fullscreen"] or {}) do fn() end
	local watch_timer = lookup_by(state.timers, "enabled", true)
	expect(watch_timer ~= nil, "HAL-277: window.fullscreen did not enable bar-peek timer")
	watch_timer.fn()
	watch_timer.fn()
	local last_disp = state.dispatches[#state.dispatches]
	expect(#state.dispatches == peek_before + 1 and type(last_disp) == "table" and last_disp.kind == "event" and last_disp.args[1] == "bar-peek:DP-1",
		"HAL-277: bar-peek did not emit exact monitor over a fullscreen special workspace")
	-- Sliding directly along the top edge onto a second fullscreen monitor resets dwell and peeks DP-2.
	cur_pos, cur_mon = { x = 2200, y = 0 }, mon2
	watch_timer.fn()
	expect(#state.dispatches == peek_before + 1, "HAL-360: sliding onto second monitor should dwell before peeking")
	watch_timer.fn()
	last_disp = state.dispatches[#state.dispatches]
	expect(#state.dispatches == peek_before + 2 and type(last_disp) == "table" and last_disp.kind == "event" and last_disp.args[1] == "bar-peek:DP-2",
		"HAL-360: bar-peek did not emit bar-peek:DP-2 on second fullscreen monitor")
	-- Workspace activation re-arms the watch timer when a fullscreen window already exists.
	watch_timer.enabled = false
	for _, fn in ipairs(state.events["workspace.active"] or {}) do fn(fs_ws2) end
	expect(watch_timer.enabled, "HAL-360: workspace.active did not re-enable bar-peek timer while fullscreen exists")
	hl.get_cursor_pos, hl.get_monitor_at_cursor, hl.get_workspaces = orig_cursor, orig_mon_cur, orig_workspaces

	-- Regression test (HAL-363): LMB drag from outside bar arms bar-band wheel stepping without double-stepping on Super.
	local function find_bind(key, rel)
		for _, b in ipairs(state.binds) do
			if b.key == key and b.non_consuming and b.ignore_mods and (not not b.release) == rel then return b end
		end
	end
	local lmb_down, lmb_up, drag_down = find_bind("mouse:272", false), find_bind("mouse:272", true), find_bind("mouse_down", false)
	expect(lmb_down and lmb_up and drag_down and not drag_down.enabled, "HAL-363: drag-scroll binds must start disabled")
	local ws1, ws2 = mk_ws(1, mon, { has_fullscreen = false, windows = 1 }), mk_ws(2, mon, { has_fullscreen = false, windows = 1 })
	mon.active_workspace, mon.active_special_workspace = ws1, nil
	local cur_pos = { x = 500, y = 10 }
	local orig_mons, orig_kd = hl.get_monitors, hl.is_key_down
	hl.get_cursor_pos = function() return cur_pos end
	hl.get_monitor_at_cursor = function() return mon end
	hl.get_workspaces = function() return { ws1, ws2 } end
	hl.get_monitors = function() return { mon } end
	hl.get_monitor = function(n) return n == mon.name and mon or nil end
	hl.get_workspace = function(id) return id == 1 and ws1 or id == 2 and ws2 or nil end
	lmb_down.fn()
	expect(not drag_down.enabled, "HAL-363: LMB press inside bar must not arm drag-scroll")
	cur_pos = { x = 500, y = 400 }
	lmb_down.fn()
	expect(drag_down.enabled, "HAL-363: LMB press outside bar did not arm drag-scroll")
	local before = #state.dispatches
	drag_down.fn()
	expect(#state.dispatches == before, "HAL-363: wheel outside bar band stepped unexpectedly")
	cur_pos = { x = 500, y = 12 }
	drag_down.fn()
	expect(#state.dispatches == before + 1 and state.dispatches[#state.dispatches].args[1].workspace == 2,
		"HAL-363: wheel over bar band did not step workspace right")
	hl.is_key_down = function(k) return k == "Super_L" end
	drag_down.fn()
	expect(#state.dispatches == before + 1, "HAL-363: drag-scroll double-stepped while Super held")
	lmb_up.fn()
	expect(not drag_down.enabled, "HAL-363: LMB release did not disable drag-scroll")

	-- Regression test (HAL-379): smooth dim_around scrim animates via fade (no no_anim), panels sit at order=1,
	-- and outside clicks dismiss open quickshell-panel layers without dismissing clicks inside the panel or bar.
	local scrim_rule = lookup_by(state.layer_rules, "name", "dim-shell-scrim")
	expect(scrim_rule ~= nil and scrim_rule.dim_around == true and scrim_rule.blur == false and not scrim_rule.no_anim,
		"HAL-379: dim-shell-scrim must enable dim_around, disable blur, and keep fade animation (no no_anim)")
	local panel_rule = lookup_by(state.layer_rules, "name", "blur-shell-panels")
	expect(panel_rule ~= nil and panel_rule.blur == true and panel_rule.no_anim == true and panel_rule.order == 1,
		"HAL-379: blur-shell-panels must keep blur, no_anim, and order=1 below bar")
	local orig_layers = hl.get_layers
	hl.get_layers = function()
		return { { namespace = "quickshell-panel", mapped = true, x = 1368, y = 0, w = 552, h = 1080, monitor = mon } }
	end
	local disp_before = #state.dispatches
	cur_pos = { x = 1500, y = 300 } -- inside panel
	lmb_down.fn()
	expect(#state.dispatches == disp_before, "HAL-379: click inside open panel must not dismiss it")
	cur_pos = { x = 500, y = 10 } -- inside bar band
	lmb_down.fn()
	expect(#state.dispatches == disp_before, "HAL-379: click inside bar band must not emit panel-dismiss")
	cur_pos = { x = 500, y = 400 } -- outside panel and outside bar
	lmb_down.fn()
	local d_last = state.dispatches[#state.dispatches]
	expect(#state.dispatches == disp_before + 1 and type(d_last) == "table" and d_last.kind == "event" and d_last.args[1] == "panel-dismiss",
		"HAL-379: click outside panel must dispatch event('panel-dismiss')")
	lmb_up.fn()
	hl.get_layers = orig_layers
	hl.get_cursor_pos, hl.get_monitor_at_cursor, hl.get_workspaces, hl.get_monitors, hl.is_key_down =
		orig_cursor, orig_mon_cur, orig_workspaces, orig_mons, orig_kd
	hl.get_monitor = function(n) return lookup_by(mock_monitors, "name", n) end
	hl.get_workspace = function(id) return lookup_by(mock_workspaces, "id", id) end

	-- Regression test (HAL-281): close_special('sandbox') invokes `hal sandbox stop` even when no peek window is open.
	local execs = {}
	local orig_exec = hl.exec_cmd
	hl.exec_cmd = function(cmd) table.insert(execs, cmd) end
	util_mod.close_special("sandbox")
	hl.exec_cmd = orig_exec
	expect(#execs == 1 and execs[1]:find("sandbox stop", 1, true) ~= nil,
		"HAL-281: util.close_special('sandbox') did not invoke 'hal sandbox stop'")

	-- Regression test (HAL-293): Agent sandbox is bound to SUPER + SHIFT + A and sandbox-peek starts silently.
	local sb_bind = lookup_by(state.binds, "desc", "Quick Apps: Agent sandbox")
	expect(sb_bind ~= nil and sb_bind.key == "A" and table.concat(sb_bind.mods or {}, "+") == "SUPER+SHIFT",
		"HAL-293: Agent sandbox must be bound to SUPER + SHIFT + A")
	local peek_rule = lookup_by(state.window_rules, "name", "sandbox-peek")
	expect(peek_rule ~= nil and peek_rule.workspace == "special:sandbox silent" and peek_rule.no_initial_focus,
		"HAL-293: sandbox-peek rule must open silently with no_initial_focus for pre-warming")
	expect(peek_rule.match and peek_rule.match.title == "^(aquamarine - PEEK-.*)$",
		"HAL-415: sandbox-peek title regex must full-match PEEK-<id> for Hyprland regex_match")
	local init_rule = lookup_by(state.window_rules, "name", "sandbox-nested-hyprland")
	expect(init_rule ~= nil and init_rule.match and init_rule.match.title == "^(aquamarine - WAYLAND-.*|)$",
		"HAL-415: sandbox-nested-hyprland title regex must full-match WAYLAND-<n> for Hyprland regex_match")

	-- Regression test (HAL-309): Focus hard blocker matches configured apps/specials and clears on Focus off.
	util_mod.focus_block_sync(true, "messages,steam")
	expect(util_mod.focus_block_match("messages", "", "") == "messages",
		"HAL-309: blocked special should match while Focus is active")
	expect(util_mod.focus_block_match("", "steam", "Steam") == "steam",
		"HAL-309: blocked regular app class should match while Focus is active")
	expect(util_mod.focus_block_match("files", "org.gnome.Nautilus", "Files") == nil,
		"HAL-309: unblocked app must not match")
	util_mod.focus_block_sync(false, "messages,steam")
	expect(util_mod.focus_block_match("", "steam", "") == nil,
		"HAL-309: turning Focus off must clear app blocking")
end

print(string.format("hyprland.lua ok: %d binds, %d window rules, %d configs", #state.binds, #state.window_rules, #state.configs))
