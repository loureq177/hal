-- Colours, sizes and the theme come from ui.lua, which apply-ui renders from
-- ui.toml for the shell and the apps as well.

local ui = require("ui")
local util = require("hyprland.util")

local M = {}

local ANIMATIONS = {
	{ leaf = "global", speed = 10, bezier = "default" },
	{ leaf = "border", speed = 3, bezier = "easeOutQuint" },
	-- Focus moving: the dim (Focus's, or set on) changes with the border.
	{ leaf = "fadeDim", speed = 3, bezier = "easeOutQuint" },
	{ leaf = "windows", speed = 3, bezier = "easeOutQuint" },
	{ leaf = "windowsIn", speed = 3, bezier = "easeOutQuint", style = "popin 80%" },
	{ leaf = "windowsOut", speed = 3, bezier = "easeOutQuint", style = "popin 85%" },
	{ leaf = "fadeIn", speed = 1.73, bezier = "almostLinear" },
	{ leaf = "fadeOut", speed = 1.46, bezier = "almostLinear" },
	{ leaf = "fade", speed = 4, bezier = "default" },
	{ leaf = "layersIn", speed = 1.79, bezier = "almostLinear", style = "fade" },
	{ leaf = "layersOut", speed = 1.39, bezier = "almostLinear", style = "fade" },
	{ leaf = "fadeLayersIn", speed = 3, bezier = "easeOutQuint" },
	{ leaf = "fadeLayersOut", speed = 1.8, bezier = "almostLinear" },
	{ leaf = "workspacesIn", speed = 3, bezier = "easeOutQuint" },
	{ leaf = "workspacesOut", speed = 3, bezier = "easeOutQuint" },
	{ leaf = "zoomFactor", speed = 7, bezier = "quick" },
	{ leaf = "specialWorkspaceIn", speed = 3, bezier = "easeOutQuint", style = "slide bottom" },
	{ leaf = "specialWorkspaceOut", speed = 3, bezier = "easeOutQuint", style = "slide top" },
}

local function apply_animations(u)
	local scale = ((u.animation and u.animation.duration) or 360) / 300
	for _, a in ipairs(ANIMATIONS) do
		hl.animation({
			leaf = a.leaf,
			speed = math.floor(a.speed * scale * 100 + 0.5) / 100,
			bezier = a.bezier,
			style = a.style,
			enabled = true,
		})
	end
end

-- Live-applies ui.lua look, spacing, and animation values without a full reload
-- (leaves runtime state such as Focus Mode's dim_inactive/dim_strength untouched).
function M.apply_ui(u)
	u = u or util.load_ui()
	if type(u) ~= "table" or type(u.spacing) ~= "table" then
		return
	end
	hl.config({
		general = {
			gaps_in = u.spacing.gaps_in,
			border_size = u.border.size,
			col = {
				active_border = { colors = { u.colors.accent_blue, u.colors.accent_purple }, angle = 45 },
				inactive_border = u.colors.border,
			},
		},
		decoration = {
			rounding = u.rounding.window,
			rounding_power = u.rounding.power,
			active_opacity = u.opacity.active,
			inactive_opacity = u.opacity.inactive,
			dim_special = u.opacity.dim_special,
			dim_around = u.opacity.dim_special,
			shadow = { color = u.colors.shadow },
		},
		misc = { background_color = u.colors.shadow },
	})
	util.apply_bar_gaps(u)
	apply_animations(u)
end

hl.config({
	general = {
		resize_on_border = true,
		snap = { enabled = true },
	},
	decoration = {
		-- The border tells the focused window: a dim one on another screen looks off, not unfocused.
		dim_inactive = false,
		dim_strength = 0.15,
		shadow = { range = 16, render_power = 4 },
		blur = {
			passes = 3,
			-- live (non-xray) blur halves the frame rate on outputs driven through the multi-GPU blit
			xray = true,
			vibrancy = 0.4,
			noise = 0,
		},
	},
	dwindle = { preserve_split = true, use_active_for_splits = true },
	xwayland = { enabled = false },
	misc = {
		force_default_wallpaper = 0,
		disable_hyprland_logo = true,
		focus_on_activate = true,
		-- hypridle wakes the screens instead, one at a time (workspaces.lua).
		key_press_enables_dpms = false,
		mouse_move_enables_dpms = false,
		allow_session_lock_restore = true,
	},
})

-- The shell drawers' curve and time, no overshoot (a resizing client would draw
-- twice). Scaled from ui.animation.duration (300 ms baseline = Hyprland speed 3).
hl.curve("easeOutQuint", { type = "bezier", points = { { 0.23, 1 }, { 0.32, 1 } } })
hl.curve("almostLinear", { type = "bezier", points = { { 0.5, 0.5 }, { 0.75, 1 } } })
hl.curve("quick", { type = "bezier", points = { { 0.15, 0 }, { 0.1, 1 } } })

M.apply_ui(ui)

for _, rule in ipairs({
	{ name = "no-anim-capture", match = { namespace = "^(hyprpicker|selection)$" }, no_anim = true },
	{ name = "no-anim-wallpaper", match = { namespace = "^wallpaper$" }, no_anim = true },
	-- Bar, OSD, toasts, WhichKey sit on Overlay at default order=0 (always above panels).
	{
		name = "blur-shell-bar",
		match = { namespace = "^quickshell$" },
		blur = true,
		blur_popups = true,
		no_anim = true,
		ignore_alpha = 0.72,
	},
	-- Panel-sized surfaces (never fullscreen blur) sit on Overlay at order=1 (below bar, above scrim).
	{
		name = "blur-shell-panels",
		match = { namespace = "^quickshell-panel$" },
		blur = true,
		blur_popups = true,
		no_anim = true,
		ignore_alpha = 0.72,
		order = 1,
	},
	-- 1x1 unblurred compositor dim_around scrim: animates smoothly via fadeLayersIn/fadeLayersOut.
	{
		name = "dim-shell-scrim",
		match = { namespace = "^quickshell-scrim$" },
		dim_around = true,
		blur = false,
		animation = "fade",
		order = 2,
	},
	{
		name = "no-anim-shell-overlay",
		match = { namespace = "^quickshell-noblur$" },
		no_anim = true,
	},
}) do
	hl.layer_rule(rule)
end

-- Window rules (quick apps live in quickapps.lua). Catch-all rules MUST come first so specific rules override cleanly.
local gap = ui.spacing.gaps_out
local pad = 2 * (gap + ui.border.size)
for _, rule in ipairs({
	{ name = "suppress-maximize-events", match = { class = ".*" }, suppress_event = "maximize" },
	{ name = "idle-inhibit-fullscreen", match = { class = ".*" }, idle_inhibit = "fullscreen" },
	-- Floating windows stay within usable space below the bar (bar.offset + outer gaps + borders).
	{
		name = "max-floating-size",
		match = { float = true, fullscreen = false },
		max_size = string.format("monitor_w-%d monitor_h-%d", pad, ui.bar.offset + pad),
	},
	{
		name = "picture-in-picture",
		match = { title = "^(Picture-in-Picture)$" },
		float = true,
		pin = true,
		idle_inhibit = "always",
	},
	{
		name = "webcam-overlay",
		match = { title = "^(WebcamOverlay)$" },
		float = true,
		pin = true,
		no_initial_focus = true,
		no_dim = true,
		no_anim = true,
	},
	-- Steam places toasts by X11 coordinates, which xwayland-satellite drops.
	{
		name = "steam-toasts",
		match = { class = "^(steam)$", title = "^(notificationtoasts_.*)$" },
		float = true,
		pin = true,
		move = string.format("monitor_w-window_w-%d monitor_h-window_h-%d", gap, gap),
		no_initial_focus = true,
		no_dim = true,
	},
	{
		name = "screenshot-editor",
		match = { class = "^(com.gabm.satty)$" },
		float = true,
		size = "monitor_w*0.8 monitor_h*0.8",
		center = true,
	},
	{ name = "small-tools", match = { class = "^(org.gnome.Calculator|xdg-desktop-portal-gtk)$" }, float = true, center = true },
	-- Pinned above special workspaces so opening it over a special app doesn't dismiss the special.
	{ name = "share-picker", match = { class = "^(hyprland-share-picker)$" }, float = true, center = true, pin = true },
}) do
	hl.window_rule(rule)
end

-- Keep focus on floating Bitwarden popouts (unlock/passkeys) under follow_mouse.
hl.on("window.open", function(w)
	if w == nil or not w.floating then
		return
	end
	local cls = type(w.class) == "string" and w.class or ""
	if not (cls:find("^chrome%-nngceckbapebfimnlniiiahkandclblb%-") or w.title == "Bitwarden") then
		return
	end
	if type(w.at) == "table" and type(w.size) == "table" then
		hl.dispatch(hl.dsp.cursor.move({ x = w.at.x + w.size.x / 2, y = w.at.y + w.size.y / 2 }))
	end
end)

return M
