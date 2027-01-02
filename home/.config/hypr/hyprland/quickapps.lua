-- Quick Apps (special workspaces), one app each, started when opened empty; `key` toggles it
-- with SUPER + SHIFT. Chosen with apply-apps (apps/apps.lua via hyprland/util.lua).

local util = require("hyprland.util")
local specials = util.apps.specials

-- A window opened over a special workspace goes to the one under it. Its app's own stay,
-- by its class below or alone there as it starts; so do dialogs, which float.
hl.window_rule({
	name = "new-windows-under-specials",
	match = { workspace = "s[true] w[1-9999]", float = false },
	workspace = "r+0",
	tag = "+under-special",
})

for name, app in pairs(specials) do
	local ws = "special:" .. name
	hl.workspace_rule({ workspace = ws, gaps_out = 48 })
	if app.class then
		hl.window_rule({ match = { class = app.class, title = app.title }, workspace = ws })
	end
end

-- Agent sandbox: native Wayland peek outputs live on special:sandbox; transient startup
-- output (WAYLAND-1) starts silently off-screen so headless boot never flashes.
hl.workspace_rule({ workspace = "special:sandbox", gaps_out = 48 })
hl.window_rule({
	name = "sandbox-nested-hyprland",
	match = { class = "^(aquamarine|Hyprland)$", title = "^(aquamarine - WAYLAND-.*|)$" },
	workspace = "special:sandbox-init silent",
	no_anim = true,
	no_initial_focus = true,
})
hl.window_rule({
	name = "sandbox-peek",
	match = { class = "^(aquamarine)$", title = "^(aquamarine - PEEK-.*)$" },
	workspace = "special:sandbox silent",
	no_initial_focus = true,
})

local function name_of(ws)
	if ws == nil or type(ws.name) ~= "string" then
		return ""
	end
	return (ws.name:gsub("^special:", ""))
end

local function lua_escape(ch)
	return (ch:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1"))
end

-- Convert common Hyprland regexes from apps.lua (`com\.t3tools\.T3Code`, `.*-foo\.bar_.*`)
-- into a Lua pattern so we can recognize an app window moved onto a regular workspace.
local function pcre_to_lua(pat)
	local out, i, n = {}, 1, #pat
	while i <= n do
		local c, nxt = pat:sub(i, i), pat:sub(i + 1, i + 1)
		if c == "\\" and i < n then
			table.insert(out, lua_escape(nxt))
			i = i + 2
		elseif c == "." and (nxt == "*" or nxt == "+" or nxt == "?") then
			table.insert(out, "." .. nxt)
			i = i + 2
		elseif c == "." or c == "^" or c == "$" then
			table.insert(out, c)
			i = i + 1
		else
			table.insert(out, lua_escape(c))
			i = i + 1
		end
	end
	return table.concat(out)
end

local function class_matches(w, app)
	if w == nil or app == nil or type(app.class) ~= "string" or app.class == "" then
		return false
	end
	local wclass = type(w.class) == "string" and w.class or ""
	return wclass ~= "" and wclass:find(pcre_to_lua(app.class)) ~= nil
end

local function matches_app(w, app)
	if w == nil or not w.mapped or not class_matches(w, app) then
		return false
	end
	if type(app.title) == "string" and app.title ~= "" then
		local wtitle = type(w.title) == "string" and w.title or ""
		if wtitle:find(pcre_to_lua(app.title)) == nil then
			return false
		end
	end
	return true
end

local function regular_workspace_id(ws, w)
	local m = (ws ~= nil and ws.monitor) or (w ~= nil and w.monitor) or nil
	local target = (m ~= nil and m.active_workspace) or hl.get_active_workspace()
	if target ~= nil and not target.special and target.id ~= nil then
		return target.id
	end
	return nil
end

local function has_special_window(name)
	for _, w in ipairs(hl.get_windows({ workspace = "special:" .. name }) or {}) do
		if w.mapped then
			return true
		end
	end
	return false
end

local function find_regular_window(name)
	local app = specials[name]
	if app == nil or type(app.class) ~= "string" or app.class == "" then
		return nil
	end
	for _, w in ipairs(hl.get_windows() or {}) do
		if w.workspace ~= nil and not w.workspace.special and matches_app(w, app) then
			return w
		end
	end
	return nil
end

-- Opening a special while an exclusive Quickshell panel is up lets the panel close via
-- `activespecial`, but Hyprland's refocusLastWindow can immediately pull focus back to the
-- underlying workspace window and bounce the special shut (e.g. cursor over the bar).
-- Once no exclusive layer holds the keyboard, ensure `name` stays open and focused.
local function settle_open(name)
	util.when_keyboard_free(function()
		local showing = hl.get_active_special_workspace()
		if showing == nil or name_of(showing) ~= name then
			hl.dispatch(hl.dsp.workspace.toggle_special(name))
			return
		end
		local active = hl.get_active_window()
		if active == nil or active.workspace == nil or not active.workspace.special or name_of(active.workspace) ~= name then
			for _, w in ipairs(hl.get_windows({ workspace = "special:" .. name }) or {}) do
				if w.mapped then
					hl.dispatch(hl.dsp.focus({ window = w }))
					return
				end
			end
		end
	end)
end

local CROSS_MONITOR_ANIM_SUPPRESS_MS = 100
local no_anim_generations = {}

local function is_special_visible(name)
	for _, m in ipairs(hl.get_monitors() or {}) do
		if m.enabled ~= false then
			local sp = m.active_special_workspace
			if sp ~= nil and name_of(sp) == name then
				return true
			end
		end
	end
	return false
end

local function clear_window_anim_suppression(windows)
	for _, w in ipairs(windows) do
		local addr = w.address
		if addr ~= nil and no_anim_generations[addr] ~= nil then
			no_anim_generations[addr] = nil
			hl.dispatch(hl.dsp.window.set_prop({ prop = "no_anim", value = "unset", window = w }))
		end
	end
end

-- Moving a hidden special workspace onto a different monitor animates its windows
-- diagonally from the old monitor while specialWorkspaceIn slides vertically.
-- Suppress per-window animation across that handoff so only the slide runs; when
-- the special is already visible on another monitor, Hyprland skips specialWorkspaceIn
-- and relies on windowsMove for the cross-monitor transition, so leave it animated.
local function suppress_cross_monitor_window_anim(name, target_mon)
	if target_mon == nil then
		return
	end
	local windows = hl.get_windows({ workspace = "special:" .. name }) or {}
	if is_special_visible(name) then
		clear_window_anim_suppression(windows)
		return
	end
	local moved = {}
	for _, w in ipairs(windows) do
		if w.mapped and w.address ~= nil and (w.monitor == nil or w.monitor.name ~= target_mon.name) then
			local gen = (no_anim_generations[w.address] or 0) + 1
			no_anim_generations[w.address] = gen
			hl.dispatch(hl.dsp.window.set_prop({ prop = "no_anim", value = "1", window = w }))
			table.insert(moved, { window = w, address = w.address, gen = gen })
		end
	end
	if moved[1] ~= nil then
		hl.timer(function()
			for _, entry in ipairs(moved) do
				if no_anim_generations[entry.address] == entry.gen then
					no_anim_generations[entry.address] = nil
					if entry.window.address ~= nil then
						hl.dispatch(hl.dsp.window.set_prop({ prop = "no_anim", value = "unset", window = entry.window }))
					end
				end
			end
		end, { timeout = CROSS_MONITOR_ANIM_SUPPRESS_MS, type = "oneshot" })
	end
end

local LAUNCH_GRACE_MS = 3000
local launching = {}

local function mark_launching(name)
	local token = (launching[name] or 0) + 1
	launching[name] = token
	hl.timer(function()
		if launching[name] == token then
			launching[name] = nil
		end
	end, { timeout = LAUNCH_GRACE_MS, type = "oneshot" })
end

local function sandbox_marker_path()
	local rt = os.getenv("XDG_RUNTIME_DIR")
	local path = rt and rt ~= "" and (rt .. "/hal_sandbox") or nil
	return path and util.file_exists(path) and path or nil
end

-- Hiding one over an empty workspace leaves the keyboard on its window, and the next
-- panel to close brings it back, unless the cursor is over no surface: for that moment, it is.
-- If `monitor_name` currently shows `name`, focus it first so toggle_special hides it there
-- instead of pulling the special onto another focused monitor.
local function toggle(name, monitor_name)
	if monitor_name ~= nil and monitor_name ~= "" then
		local target = hl.get_monitor(monitor_name)
		local on_target = target ~= nil and target.active_special_workspace or nil
		if target ~= nil and on_target ~= nil and name_of(on_target) == name and not target.focused then
			hl.dispatch(hl.dsp.focus({ monitor = target.name }))
		end
	end
	local showing = hl.get_active_special_workspace()
	local ws = hl.get_active_workspace()
	local opening = showing == nil or name_of(showing) ~= name
	if opening and name ~= "sandbox" and name ~= "focus-held" then
		local sp_app = specials[name]
		local blocked = util.focus_block_match(name, sp_app and sp_app.class or "", sp_app and sp_app.title or "")
		if blocked ~= nil then
			util.focus_block_notify(blocked)
			return
		end
	end
	if name == "sandbox" and opening and not has_special_window(name) then
		if sandbox_marker_path() == nil then
			return
		end
		if launching[name] == nil then
			mark_launching(name)
			local home = os.getenv("HOME") or ""
			hl.exec_cmd(string.format("%q sandbox peek", home .. "/.local/bin/hal"))
		end
		return
	end
	if opening and not has_special_window(name) then
		local existing = find_regular_window(name)
		if existing ~= nil then
			if showing ~= nil then
				hl.dispatch(hl.dsp.workspace.toggle_special(name_of(showing)))
			end
			hl.dispatch(hl.dsp.focus({ window = existing }))
			return
		end
	end
	local exclusive = opening and util.has_exclusive_layer()
	if opening or ws == nil or ws.windows > 0 then
		if opening then
			suppress_cross_monitor_window_anim(name, ws and ws.monitor or nil)
		end
		hl.dispatch(hl.dsp.workspace.toggle_special(name))
		if exclusive then
			settle_open(name)
		end
		return
	end
	local at, m = hl.get_cursor_pos(), ws.monitor
	if at == nil or m == nil then
		hl.dispatch(hl.dsp.workspace.toggle_special(name))
		return
	end
	local mw, mh = util.logical_size(m)
	hl.dispatch(hl.dsp.cursor.move({ x = m.x + mw / 2, y = m.y + mh / 2 }))
	hl.dispatch(hl.dsp.workspace.toggle_special(name))
	hl.dispatch(hl.dsp.cursor.move({ x = at.x, y = at.y }))
end

-- Shown, and left so if it already is.
local function show(name)
	local showing = hl.get_active_special_workspace()
	if showing == nil or name_of(showing) ~= name then
		toggle(name)
	end
end

-- A swipe skips hide_special_on_workspace_change (hyprland.lua): the special goes as with the keys.
hl.on("workspace.active", function(ws)
	if ws == nil or ws.id == nil then
		return
	end
	local showing, current = hl.get_active_special_workspace(), hl.get_active_workspace()
	if showing ~= nil and current ~= nil and current.id ~= nil and current.id == ws.id then
		toggle(name_of(showing))
	end
end)

-- Hyprland opens it there in the background: the special goes and the window takes the
-- focus, once the opening is done (that hands the focus back first). The rule's tag is
-- only there this early.
hl.on("window.open_early", function(w)
	if w == nil then
		return
	end
	local m = w.monitor
	local showing = m and m.active_special_workspace
	if w.workspace == nil or w.workspace.special or showing == nil then
		return
	end
	local moved = false
	for _, tag in ipairs(w.tags or {}) do
		moved = moved or tag:find("^under%-special") ~= nil
	end
	if not moved then
		return
	end
	local showing_name = name_of(showing)
	if showing_name == "" or launching[showing_name] ~= nil then
		return
	end
	hl.timer(function()
		if w.mapped and w.address ~= nil then
			toggle(showing_name)
			hl.dispatch(hl.dsp.focus({ window = w }))
		end
	end, { timeout = 1, type = "oneshot" })
end)

-- Cold-starting a Chromium/Ardia webapp on an empty special workspace (w[0]) can
-- restore main browser windows before new-windows-under-specials (w[1-9999]) applies.
-- Route any non-matching tiled window silently to the regular workspace underneath;
-- match class only (not title) so Firefox webapps stay while their page title loads,
-- and leave empty initial classes and floating dialogs alone.
local evicting = false
hl.on("window.open", function(w)
	if evicting or w == nil or w.floating or w.address == nil then
		return
	end
	local ws = w.workspace
	if ws ~= nil and not ws.special then
		local blocked = util.focus_block_match("", w.class, w.title)
		if blocked ~= nil then
			evicting = true
			hl.dispatch(hl.dsp.window.move({ workspace = "special:focus-held", window = w, follow = false }))
			evicting = false
			util.focus_block_notify(blocked)
			return
		end
	end
	if ws == nil or not ws.special then
		return
	end
	local app = specials[name_of(ws)]
	if app == nil or type(app.class) ~= "string" or app.class == "" then
		return
	end
	local wclass = type(w.class) == "string" and w.class or ""
	if wclass == "" or class_matches(w, app) then
		return
	end
	local target_id = regular_workspace_id(ws, w)
	if target_id == nil then
		return
	end
	evicting = true
	hl.dispatch(hl.dsp.window.move({ workspace = target_id, window = w, follow = false }))
	evicting = false
end)

-- A special workspace opened empty starts its app. The event comes once the
-- workspace is set up, so one that a window was sent to is not empty.
hl.on("workspace.created", function(ws)
	if ws == nil or not ws.special or not ws.is_empty then
		return
	end
	local name = name_of(ws)
	local app = name ~= "" and specials[name] or nil
	if app == nil or find_regular_window(name) ~= nil then
		return
	end
	if type(app.class) == "string" and app.class ~= "" then
		mark_launching(name)
	end
	hl.exec_cmd(app.exe)
end)

local function last_special()
	local last
	for _, w in ipairs(hl.get_windows()) do
		local age = w.focus_history_id
		if w.workspace ~= nil and w.workspace.special and age ~= nil and age >= 0 then
			if last == nil or age < last.focus_history_id then
				last = w
			end
		end
	end
	return last and name_of(last.workspace) or nil
end

local function open_last()
	local name = last_special()
	if name ~= nil then
		toggle(name)
	end
end

local function hide_showing()
	local showing = hl.get_active_special_workspace()
	if showing ~= nil then
		toggle(name_of(showing))
		return true
	end
	return false
end

-- Hides the showing special workspace, or brings back the most recently focused one.
local function toggle_last()
	if not hide_showing() then
		open_last()
	end
end

-- Three fingers up bring back the special workspace used last, down put away the showing one.
hl.gesture({
	fingers = 3,
	direction = "up",
	action = function()
		if hl.get_active_special_workspace() == nil then
			open_last()
		end
	end,
})
hl.gesture({ fingers = 3, direction = "down", action = hide_showing })

return { list = specials, toggle = toggle, show = show, toggle_last = toggle_last }
