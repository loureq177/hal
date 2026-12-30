-- Hyprland configuration entry point: env, autostart, input, modules, and user overrides.
-- Order matters: env & autostart before specials, binds after the rest, settings.lua last.

local cfg_home = os.getenv("XDG_CONFIG_HOME") or ((os.getenv("HOME") or "") .. "/.config")
package.path = cfg_home .. "/hypr/?.lua;" .. package.path

local ui = require("ui")
local util = require("hyprland.util")
local apps = util.apps
local machine = util.machine

-- --- Environment -------------------------------------------------------------

local exported = { "WAYLAND_DISPLAY", "XDG_CURRENT_DESKTOP", "HYPRLAND_INSTANCE_SIGNATURE" }
local function env(name, value)
	hl.env(name, value)
	table.insert(exported, name)
end

local function read_file(path)
	local f = io.open(path)
	if f == nil then
		return ""
	end
	local out = f:read("*a") or ""
	f:close()
	return (out:gsub("%s+$", ""))
end

local function drm_cards()
	local cards = {}
	local p = io.popen("ls -d /sys/class/drm/card[0-9]* 2>/dev/null")
	if p ~= nil then
		for card in p:lines() do
			local name = card:match("/(card%d+)$")
			if name ~= nil then
				table.insert(cards, { path = card, name = name, vendor = read_file(card .. "/device/vendor") })
			end
		end
		p:close()
	end
	return cards
end

-- Integrated GPU detection: Intel via boot_vga (falling back to 00:02.0), AMD via empty mem_info_vram_vendor.
local function integrated(card)
	if card.vendor == "0x8086" then
		if read_file(card.path .. "/device/boot_vga") == "1" then
			return true
		end
		local p = io.popen("readlink -f " .. card.path .. "/device")
		if p == nil then
			return false
		end
		local resolved = p:read("*a") or ""
		p:close()
		return resolved:find("0000:00:02.0", 1, true) ~= nil
	end
	return card.vendor == "0x1002" and read_file(card.path .. "/device/mem_info_vram_vendor") == ""
end

-- With an iGPU + dGPU, render the session on the iGPU; the dGPU is for what asks for it.
local function prefer_integrated(cards)
	local igpu, others = nil, {}
	for _, card in ipairs(cards) do
		if igpu == nil and integrated(card) then
			igpu = card
		else
			table.insert(others, card)
		end
	end
	if igpu == nil or others[1] == nil then
		return
	end
	local devices, other_amd = { "/dev/dri/" .. igpu.name }, false
	for _, card in ipairs(others) do
		table.insert(devices, "/dev/dri/" .. card.name)
		other_amd = other_amd or card.vendor == "0x1002"
	end
	env("AQ_DRM_DEVICES", os.getenv("AQ_DRM_DEVICES") or table.concat(devices, ":"))
	local amd = igpu.vendor == "0x1002"
	local icd = "/usr/share/vulkan/icd.d/" .. (amd and "radeon" or "intel") .. "_icd.json"
	if not util.file_exists(icd) then
		local p_arch = io.popen("uname -m")
		local arch = p_arch ~= nil and (p_arch:read("*l") or "") or ""
		if p_arch ~= nil then
			p_arch:close()
		end
		if arch ~= "" then
			icd = icd:gsub("_icd.json$", "_icd." .. arch .. ".json")
		end
	end
	env("VK_DRIVER_FILES", icd)
	if amd and other_amd then
		local dev = read_file(igpu.path .. "/device/device"):gsub("^0x", "")
		if dev ~= "" then
			env("MESA_VK_DEVICE_SELECT", "1002:" .. dev .. "!")
		end
	end
	local libva = "radeonsi"
	if not amd then
		libva = (not util.file_exists("/usr/lib/dri/iHD_drv_video.so") and util.file_exists("/usr/lib/dri/i965_drv_video.so"))
				and "i965"
			or "iHD"
	end
	env("LIBVA_DRIVER_NAME", libva)
end

local cards = drm_cards()
prefer_integrated(cards)
machine.env(env)

env("GSK_RENDERER", "gl")
env("GTK_A11Y", "none")
env("XDG_SESSION_DESKTOP", "Hyprland")
env("GDK_WAYLAND_DISABLE", "ext_background_effect_manager_v1")
env("QS_ICON_THEME", ui.theme.icon)
for _, prefix in ipairs({ "XCURSOR", "HYPRCURSOR" }) do
	env(prefix .. "_THEME", ui.theme.cursor)
	env(prefix .. "_SIZE", tostring(ui.font.size_cursor))
end
env("SAL_USE_VCLPLUGIN", "gtk3")
env("QT_QPA_PLATFORMTHEME", "qt6ct")
for _, card in ipairs(cards) do
	if card.vendor == "0x10de" then
		-- NVDEC drops parts of keyframes in H.264 screencasts: libav decodes H.264.
		env("GST_PLUGIN_FEATURE_RANK", "nvh264dec:NONE")
		break
	end
end

-- --- Autostart ---------------------------------------------------------------

local sandbox = os.getenv("HAL_SANDBOX") == "1"

-- Xwayland is off (xwayland-satellite owns :0); Hyprland drops DISPLAY on reload.
hl.on("config.reloaded", function()
	if not sandbox then
		hl.env("DISPLAY", ":0")
	end
end)

hl.on("hyprland.start", function()
	if sandbox then
		return
	end
	env("DISPLAY", ":0")
	-- Write the boot-lock marker synchronously before starting hyprland-session.target so
	-- Quickshell locks on frame 0 with zero race against an async shell fork.
	local run_dir = os.getenv("XDG_RUNTIME_DIR")
	if run_dir ~= nil and run_dir ~= "" then
		local f = io.open(run_dir .. "/quickshell-lock-on-start", "w")
		if f ~= nil then
			f:write("1\n")
			f:close()
		end
	end
	local cmds = {
		"sh -c 'dbus-update-activation-environment --systemd "
			.. table.concat(exported, " ")
			.. "; systemctl --user reset-failed; systemctl --user restart hyprland-session.target'",
		"~/.local/libexec/hal/apply-ui --gtk",
		"~/.local/libexec/hal/wallpaper init",
	}
	for _, cmd in ipairs(machine.autostart) do
		table.insert(cmds, cmd)
	end
	for _, cmd in ipairs(cmds) do
		hl.exec_cmd(cmd)
	end
end)

-- --- Monitors, input, look, specials, binds ----------------------------------

require("hyprland.workspaces")

hl.config({
	input = {
		kb_layout = machine.keyboard.layout,
		kb_variant = machine.keyboard.variant,
		kb_options = machine.keyboard.options,
		repeat_delay = 200,
		repeat_rate = 20,
		sensitivity = 0.2,
		touchpad = { natural_scroll = true },
	},
	cursor = { warp_on_change_workspace = true },
	binds = {
		window_direction_monitor_fallback = false,
		hide_special_on_workspace_change = true,
	},
	gestures = {
		workspace_swipe_touch = true,
		workspace_swipe_cancel_ratio = 0.02,
	},
	debug = {
		-- Allow all wp_fractional_scale_v1 (N/120) scales without Hyprland snapping them away.
		disable_scale_checks = true,
	},
})
hl.gesture({ fingers = 3, direction = "horizontal", action = "workspace" })

require("hyprland.look")
require("hyprland.specials")
require("hyprland.binds")

-- --- User overrides (~/.config/hypr/settings.lua) ----------------------------

for name, value in pairs(util.load_table("hypr/settings.lua")) do
	local tree = value
	local parts = {}
	for part in string.gmatch(name, "[^:.]+") do
		table.insert(parts, part)
	end
	for i = #parts, 1, -1 do
		tree = { [parts[i]] = tree }
	end
	pcall(hl.config, tree)
end
