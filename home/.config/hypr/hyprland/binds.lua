local util = require("hyprland.util")
local apps = util.apps
local quickapps = require("hyprland.quickapps")
local workspaces = require("hyprland.workspaces")

local M = {}

-- The keys list shows the binds in this order, as "Section: what it does";
-- same description and modifiers share one line.
local function section(name)
	return function(keys, desc, action, opts)
		opts = opts or {}
		opts.description = name .. ": " .. desc
		if opts.repeating == nil then
			opts.repeating = false
		end
		return hl.bind(keys, action, opts)
	end
end

local exec = hl.dsp.exec_cmd

-- A panel of the shell or another of its shortcuts, straight to it: no process per press.
local function panel(name)
	return hl.dsp.global("shell:" .. name)
end

-- A bind action that calls fn(arg).
local function calls(fn, arg)
	return function()
		fn(arg)
	end
end

do
	local bind = section("Apps & Launcher")
	-- SHIFT, as the specials: B is reserved for it in catalog.toml.
	bind("SUPER + SHIFT + B", "Browser", exec("~/.local/libexec/hal/default-apps launch browser " .. string.format("%q", apps.browser.exec)))
	bind("SUPER + RETURN", "Terminal", exec("gapplication action com.mitchellh.ghostty new-window || ghostty"))
	bind("SUPER + space", "Launcher", panel("launcher-apps"))
	bind("SUPER + E", "Emoji", panel("launcher-emoji"))
	bind("SUPER + V", "Clipboard", panel("launcher-clipboard"))
	bind("SUPER + slash", "Shortcuts", panel("launcher-keys"))
	-- Hold Super without another key: peeks live panel shortcuts or top-level Super chords.
	-- Non-consuming modifier binds switch the live WhichKey card to Super+Shift / Ctrl / Alt.
	for _, key in ipairs({ "Super_L", "Super_R" }) do
		hl.bind(key, panel("whichkey-hold"), { long_press = true, non_consuming = true })
	end
	for _, m in ipairs({
		{ mod = "SHIFT", keys = { "Shift_L", "Shift_R" }, mod_act = panel("whichkey-shift"), hold_act = panel("whichkey-hold-shift") },
		{ mod = "CTRL", keys = { "Control_L", "Control_R" }, mod_act = panel("whichkey-ctrl"), hold_act = panel("whichkey-hold-ctrl") },
		{ mod = "ALT", keys = { "Alt_L", "Alt_R" }, mod_act = panel("whichkey-alt"), hold_act = panel("whichkey-hold-alt") },
	}) do
		for _, key in ipairs(m.keys) do
			hl.bind("SUPER + " .. key, m.mod_act, { non_consuming = true })
		end
		for _, key in ipairs({ "Super_L", "Super_R" }) do
			hl.bind(m.mod .. " + " .. key, m.hold_act, { long_press = true, non_consuming = true })
		end
	end
end

do
	local bind = section("Windows")
	-- H J K L, or the arrows: the direction and a step that way. Left and
	-- right go on along the row of workspaces (workspaces.lua).
	local directions = {
		{ keys = { "H", "left" }, dir = "left", x = -1, y = 0 },
		{ keys = { "J", "down" }, dir = "down", x = 0, y = 1 },
		{ keys = { "K", "up" }, dir = "up", x = 0, y = -1 },
		{ keys = { "L", "right" }, dir = "right", x = 1, y = 0 },
	}
	-- Each direction's bind, on both of its keys.
	local function each(mods, desc, action_of, opts)
		for _, d in ipairs(directions) do
			for _, key in ipairs(d.keys) do
				bind(mods .. key, desc, action_of(d), opts and { repeating = opts.repeating })
			end
		end
	end
	each("SUPER + ", "Focus window", function(d)
		return calls(workspaces.focus, d.dir)
	end)
	each("SUPER + SHIFT + ", "Move window", function(d)
		return calls(workspaces.throw, d.dir)
	end)
	each("SUPER + CTRL + ", "Resize window", function(d)
		return hl.dsp.window.resize({ x = d.x * 25, y = d.y * 25, relative = true })
	end, { repeating = true })
	bind("SUPER + grave", "Focus previous window", hl.dsp.focus({ last = true }))
	for i = 1, 9 do
		bind("SUPER + " .. i, "Switch to workspace", calls(workspaces.focus_nth, i))
	end
	for i = 1, 9 do
		bind("SUPER + SHIFT + " .. i, "Move window to workspace", calls(workspaces.send_nth, i))
	end
	bind("SUPER + Q", "Close window", hl.dsp.window.close())
	-- SIGKILL to its process: every window of it goes (all of Ghostty, a browser's web apps).
	-- The shell asks for a second press (Osd.qml): Q sits beside W, Messages.
	bind("SUPER + SHIFT + Q", "Kill window", panel("kill-window"))
	bind("SUPER + F", "Toggle fullscreen", hl.dsp.window.fullscreen())
	bind("SUPER + O", "Toggle window split", hl.dsp.layout("togglesplit"))
	bind("SUPER + M", "Toggle floating", workspaces.toggle_floating)
	-- Called on press and release; resting at a monitor's outer side edge carries the
	-- window to the workspace beside on that monitor (workspaces.lua).
	bind("SUPER + mouse:272", "Move window", function()
		hl.dispatch(hl.dsp.window.drag())
		workspaces.drag_toggled()
	end, { mouse = true })
	-- The wheel steps along the row, on any mouse; a touchpad has its swipe.
	bind("SUPER + mouse_up", "Previous workspace", calls(workspaces.step, "left"))
	bind("SUPER + mouse_down", "Next workspace", calls(workspaces.step, "right"))
end

do
	-- In the order of their keys.
	local bind = section("Quick Apps")
	bind("SUPER + TAB", "Toggle quick app", quickapps.toggle_last)
	bind("SUPER + SHIFT + A", "Agent sandbox", calls(quickapps.toggle, "sandbox"))
	local keyed = {}
	for name, app in pairs(quickapps.list) do
		if app.key then
			table.insert(keyed, { name = name, app = app })
		end
	end
	table.sort(keyed, function(x, y)
		return x.app.key < y.app.key
	end)
	for _, sp in ipairs(keyed) do
		bind("SUPER + SHIFT + " .. sp.app.key, sp.app.desc, calls(quickapps.toggle, sp.name))
	end
end

do
	local bind = section("System")
	bind("SUPER + A", "Actions", panel("actions"))
	bind("SUPER + S", "Sound", panel("actions-sound"))
	bind("SUPER + B", "Bluetooth", panel("actions-bluetooth"))
	bind("SUPER + I", "Network", panel("actions-network"))
	bind("SUPER + Z", "Focus", panel("actions-focus"))
	bind("SUPER + T", "Theme & wallpaper", panel("look-theme"))
	bind("SUPER + W", "Weather", panel("weather"))
	bind("SUPER + comma", "Settings", panel("launcher-settings"))
	bind("SUPER + N", "Toggle notification center", panel("notifications"))
	bind("SUPER + period", "Open latest notification", panel("notification-open"))
	bind("SUPER + X", "Close latest notification", panel("notification-close"))
	-- Left-hand lock chord; Power menu takes Shift so destructive actions stay guarded.
	bind("SUPER + escape", "Lock screen", panel("lock"))
	bind("SUPER + SHIFT + escape", "Power menu", panel("power"))
end

do
	local bind = section("Capture")
	bind("print", "Screenshot", exec("~/.local/libexec/hal/screenshot region"))
	bind("SHIFT + print", "Screenshot of the screen", exec("~/.local/libexec/hal/screenshot fullscreen"))
	util.machine.binds(bind, exec)
	bind("SUPER + D", "Dictation", exec("~/.local/libexec/hal/dictation"))
	-- Only while dictation runs: the script turns it on and off (M.dictation_cancel).
	local cancel = bind("escape", "Cancel dictation", exec("~/.local/libexec/hal/dictation cancel"))
	if cancel then
		cancel:set_enabled(false)
	end
	function M.dictation_cancel(on)
		if cancel then
			cancel:set_enabled(on)
		end
	end
end

do
	-- Locked: volume, brightness, and pause still work on the lock screen; play/toggle/next/prev
	-- stay disabled while locked so nothing can start playback. All go straight to Quickshell
	-- via GlobalShortcut (Audio.qml, Brightness.qml): zero forks per press.
	local bind = section("Media")
	-- keys, description, shell shortcut, repeats while held, works while locked
	for _, m in ipairs({
		{ "XF86AudioRaiseVolume", "Volume up", panel("volume-up"), true, true },
		{ "XF86AudioLowerVolume", "Volume down", panel("volume-down"), true, true },
		-- SHIFT: half the step, for fine control.
		{ "SHIFT + XF86AudioRaiseVolume", "Volume up, fine", panel("volume-up-fine"), true, true },
		{ "SHIFT + XF86AudioLowerVolume", "Volume down, fine", panel("volume-down-fine"), true, true },
		{ "XF86AudioMute", "Volume mute", panel("volume-mute"), false, true },
		{ "XF86AudioMicMute", "Microphone mute", panel("mic-mute"), false, true },
		{ "XF86MonBrightnessUp", "Brightness up", panel("brightness-up"), true, true },
		{ "XF86MonBrightnessDown", "Brightness down", panel("brightness-down"), true, true },
		{ "SHIFT + XF86MonBrightnessUp", "Brightness up, fine", panel("brightness-up-fine"), true, true },
		{ "SHIFT + XF86MonBrightnessDown", "Brightness down, fine", panel("brightness-down-fine"), true, true },
		{ "XF86AudioNext", "Next track", panel("media-next"), false, false },
		-- Keyboards' play/pause key (KEY_PLAYPAUSE); Play and Pause as such come from headphones
		-- put on and taken off (KEY_PLAY, KEY_PAUSE), and must not toggle.
		{ "code:172", "Play or pause", panel("media-play-pause"), false, false },
		{ "code:215", "Play track", panel("media-play"), false, false },
		{ "XF86AudioPause", "Pause track", panel("media-pause"), false, true },
		{ "Pause", "Pause track", panel("media-pause"), false, true },
		{ "XF86AudioPrev", "Previous track", panel("media-prev"), false, false },
	}) do
		bind(m[1], m[2], m[3], { locked = m[5], repeating = m[4] })
	end
end

local function monitor_fullscreen(m)
	local ws = m and (m.active_special_workspace or m.active_workspace)
	return ws ~= nil and ws.has_fullscreen == true
end

local function any_workspace_fullscreen()
	for _, w in ipairs(hl.get_workspaces()) do
		if w.has_fullscreen then
			return true
		end
	end
	return false
end

-- Over a fullscreen window the bar hides; the pointer resting 0.2 s at the bar's edge brings
-- it back (Panels.qml). Asked here: a strip of the shell's there would take the edge from the app.
-- Only while some window is fullscreen: the timer stops itself once none is left.
do
	local rested, rested_mon = 0, nil
	local watch
	watch = hl.timer(function()
		local c, m = hl.get_cursor_pos(), hl.get_monitor_at_cursor()
		local at_edge = false
		if c and m then
			if util.bar_bottom() then
				local _, mh = util.logical_size(m)
				at_edge = m.y + mh - c.y <= 2
			else
				at_edge = c.y - m.y < 2
			end
		end
		if not (m and monitor_fullscreen(m) and at_edge) then
			rested, rested_mon = 0, nil
			if any_workspace_fullscreen() then
				return
			end
			watch:set_enabled(false)
			return
		end
		if rested_mon ~= m.name then
			rested, rested_mon = 0, m.name
		end
		rested = rested + 1
		if rested == 2 then
			hl.dispatch(hl.dsp.event("bar-peek:" .. m.name))
		end
	end, { timeout = 100, type = "repeat" })
	local function sync_watch()
		if any_workspace_fullscreen() then
			watch:set_enabled(true)
		end
	end
	watch:set_enabled(any_workspace_fullscreen())
	hl.on("window.fullscreen", function()
		watch:set_enabled(true)
	end)
	for _, ev in ipairs({ "window.open", "workspace.active", "workspace.special_active" }) do
		hl.on(ev, sync_watch)
	end
end

-- Wayland DND (dragging a file or browser tab) clears pointer focus so wheel events never
-- reach Quickshell's bar. While LMB is held from outside the bar, step workspaces directly
-- from compositor wheel binds when the pointer is over the bar band.
do
	local function in_bar_band(c, m)
		if not (c and m) then
			return false
		end
		local h = util.bar_band_height()
		if util.bar_bottom() then
			local _, mh = util.logical_size(m)
			return m.y + mh - c.y <= h
		end
		return c.y - m.y < h
	end
	local function monitor_fullscreen(m)
		local ws = m and (m.active_special_workspace or m.active_workspace)
		return ws ~= nil and ws.has_fullscreen == true
	end
	local drag_scroll_binds = {}
	local function set_drag_scroll(on)
		for _, b in ipairs(drag_scroll_binds) do
			if b then
				b:set_enabled(on)
			end
		end
	end
	local function drag_step(dir)
		if hl.is_key_down("Super_L") or hl.is_key_down("Super_R") then
			return
		end
		local c, m = hl.get_cursor_pos(), hl.get_monitor_at_cursor()
		if not (m and in_bar_band(c, m) and not monitor_fullscreen(m)) then
			return
		end
		local was = hl.get_config("cursor.warp_on_change_workspace")
		hl.config({ cursor = { warp_on_change_workspace = 0 } })
		local ok, err = pcall(workspaces.step, dir, m.name)
		hl.config({ cursor = { warp_on_change_workspace = was } })
		if not ok then
			error(err)
		end
	end
	for _, spec in ipairs({ { "mouse_up", "left" }, { "mouse_down", "right" } }) do
		local b = hl.bind(spec[1], function()
			drag_step(spec[2])
		end, { non_consuming = true, ignore_mods = true })
		table.insert(drag_scroll_binds, b)
	end
	local function dismiss_panel_if_outside(c, m)
		if not c then
			return false
		end
		local panel_open = false
		for _, l in ipairs(hl.get_layers()) do
			local ns = l.namespace
			if (ns == "quickshell-dim" or ns == "quickshell-panel") and l.mapped and l.w > 1 and l.h > 1 then
				panel_open = true
				if c.x >= l.x and c.x < l.x + l.w and c.y >= l.y and c.y < l.y + l.h then
					return false
				end
			end
		end
		if not panel_open or in_bar_band(c, m) then
			return false
		end
		hl.dispatch(hl.dsp.event("panel-dismiss"))
		return true
	end
	set_drag_scroll(false)
	hl.bind("mouse:272", function()
		local c, m = hl.get_cursor_pos(), hl.get_monitor_at_cursor()
		if dismiss_panel_if_outside(c, m) then
			return
		end
		if not in_bar_band(c, m) then
			set_drag_scroll(true)
		end
	end, { non_consuming = true, ignore_mods = true })
	hl.bind("mouse:272", function()
		set_drag_scroll(false)
	end, { release = true, non_consuming = true, ignore_mods = true })
end

return M
