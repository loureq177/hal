-- Shared Hyprland Lua helpers: XDG user-file loading, rotated monitor geometry,
-- and small actions invoked by Quickshell so they stay under lua-language-server.

local M = {}

function M.config_dir()
	return os.getenv("XDG_CONFIG_HOME") or (os.getenv("HOME") .. "/.config")
end

-- dofile (not require, which errors even in pcall); returns {} when missing or invalid.
function M.load_table(rel)
	local ok, t = pcall(dofile, M.config_dir() .. "/" .. rel)
	return ok and type(t) == "table" and t or {}
end

local function list(t)
	return type(t) == "table" and t or {}
end

-- Machine-local overrides (local.lua) and apply-apps output (apps/apps.lua).
local raw_machine = M.load_table("hypr/local.lua")
M.machine = {
	keyboard = list(raw_machine.keyboard),
	env = type(raw_machine.env) == "function" and raw_machine.env or function(_) end,
	binds = type(raw_machine.binds) == "function" and raw_machine.binds or function(_, _) end,
	laptop = type(raw_machine.laptop) == "table" and raw_machine.laptop or nil,
	monitors = list(raw_machine.monitors),
	autostart = list(raw_machine.autostart),
}

local raw_apps = M.load_table("apps/apps.lua")
M.apps = {
	browser = type(raw_apps.browser) == "table" and raw_apps.browser or { exec = "firefox" },
	specials = type(raw_apps.specials) == "table" and raw_apps.specials or {},
}

-- Logical size of monitor `m`, accounting for 90°/270° rotation and Wayland N/120 scale snapping.
function M.logical_size(m)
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

local bar_is_bottom = nil
local bar_band_h = 32

-- Whether the shell bar sits on the bottom edge (persisted in quickshell/prefs.json).
function M.bar_bottom()
	if bar_is_bottom == nil then
		local f = io.open(M.config_dir() .. "/quickshell/prefs.json")
		if f ~= nil then
			local text = f:read("*a") or ""
			f:close()
			bar_is_bottom = text:match('"barPosition"%s*:%s*"bottom"') ~= nil
		else
			bar_is_bottom = false
		end
	end
	return bar_is_bottom
end

-- Height of the top/bottom bar hit band (matching Bar.qml's wheelZone).
function M.bar_band_height()
	return bar_band_h
end

function M.file_exists(path)
	local f = io.open(path)
	if f == nil then
		return false
	end
	f:close()
	return true
end

-- Applies bar-edge outer gaps and single-window fill rule for the current bar position.
function M.apply_bar_gaps(ui)
	local bottom = M.bar_bottom()
	if type(ui.bar) == "table" then
		bar_band_h = (ui.bar.height or 30) + (ui.bar.margin_y or 2)
	end
	local g, top_gap = ui.spacing.gaps_out, ui.bar.top_gap
	local edge = g + top_gap
	hl.config({
		general = {
			gaps_out = { top = bottom and g or edge, right = g, bottom = bottom and edge or g, left = g },
		},
	})
	if ui.spacing.fill_single then
		hl.workspace_rule({
			workspace = "w[tv1]s[false]",
			gaps_out = { top = bottom and 0 or top_gap, right = 0, bottom = bottom and top_gap or 0, left = 0 },
			gaps_in = 0,
			no_shadow = true,
		})
	end
end

-- Loads fresh ui.lua from XDG_CONFIG_HOME (falling back to cached require("ui") in unit tests).
function M.load_ui()
	local ui = M.load_table("hypr/ui.lua")
	if type(ui.spacing) == "table" then
		return ui
	end
	local ok, cached = pcall(require, "ui")
	return ok and type(cached) == "table" and cached or nil
end

-- Live-updates bar edge cache and outer gaps when Settings flips top/bottom bar position.
function M.set_bar_position(pos)
	bar_is_bottom = pos == "bottom"
	local ui = M.load_ui()
	if ui ~= nil then
		M.apply_bar_gaps(ui)
	end
end

-- Moving the cursor to where it already is hands the pointer to whatever lies under it.
-- follow_mouse 2 for that moment: the keyboard stays, a pointer at rest has chosen nothing.
function M.refresh_pointer()
	local c = hl.get_cursor_pos()
	if c == nil then
		return
	end
	local was = hl.get_config("input.follow_mouse")
	hl.config({ input = { follow_mouse = 2 } })
	hl.dispatch(hl.dsp.cursor.move({ x = c.x, y = c.y }))
	hl.config({ input = { follow_mouse = was } })
end

function M.has_exclusive_layer()
	for _, l in ipairs(hl.get_layers() or {}) do
		if l.keyboard_interactivity == 1 then
			return true
		end
	end
	return false
end

-- Runs `fn` once no layer holds exclusive keyboard focus (a closing panel releases it a frame later).
function M.when_keyboard_free(fn, tries)
	tries = tries or 30
	if M.has_exclusive_layer() then
		if tries > 0 then
			hl.timer(function()
				M.when_keyboard_free(fn, tries - 1)
			end, { timeout = 10, type = "oneshot" })
		end
		return
	end
	fn()
end

-- Focuses window `address` once no layer holds the keyboard: Hyprland refuses it the focus till
-- then, and a closing panel lets go a frame or two after it was told.
function M.focus_when_free(address, tries)
	M.when_keyboard_free(function()
		hl.dispatch(hl.dsp.focus({ window = "address:" .. address }))
	end, tries)
end

local function best_window(match_fn, title_hint)
	local hint = type(title_hint) == "string" and title_hint:lower() or ""
	local best, best_rank, best_age = nil, -1, math.huge
	for _, w in ipairs(hl.get_windows({ mapped = true }) or {}) do
		if match_fn(w) then
			local special = w.workspace ~= nil and w.workspace.special
			local title_hit = hint ~= "" and type(w.title) == "string" and w.title:lower():find(hint, 1, true) ~= nil
			local rank = (special and 0 or 2) + (title_hit and 1 or 0)
			local age = type(w.focus_history_id) == "number" and w.focus_history_id or math.huge
			if rank > best_rank or (rank == best_rank and age < best_age) then
				best, best_rank, best_age = w, rank, age
			end
		end
	end
	return best
end

-- Focuses a mapped window matching `app_class`, preferring one whose title contains `title_hint`
-- (and non-special workspaces over special ones) when multiple windows share the class.
function M.focus_app(app_class, title_hint)
	local cls = type(app_class) == "string" and app_class:lower() or ""
	if cls == "" then
		return
	end
	local tail = cls:match("([^.]+)$") or cls
	local best = best_window(function(w)
		return type(w.class) == "string" and w.class:lower() == cls
	end, title_hint) or best_window(function(w)
		local wc = type(w.class) == "string" and w.class:lower() or ""
		return wc ~= "" and (wc:match("([^.]+)$") or wc) == tail
	end, title_hint)
	if best ~= nil then
		hl.dispatch(hl.dsp.focus({ window = best }))
		return
	end
	local escaped = app_class:gsub("([%.%+%*%?%^%$%(%)%[%]%{%}%|%\\])", "\\%1")
	hl.dispatch(hl.dsp.focus({ window = "class:^(?i)" .. escaped .. "$" }))
end

-- Focuses a mapped window owned by `pid`, preferring non-special workspaces and `title_hint`.
function M.focus_pid(pid, title_hint)
	local target = tostring(pid or ""):match("^%d+$")
	if target == nil then
		return
	end
	local best = best_window(function(w)
		return tostring(w.pid or "") == target
	end, title_hint)
	if best ~= nil and type(best.address) == "string" and best.address ~= "" then
		M.focus_when_free(best.address)
	end
end

-- Closes every window on special workspace `name`, removing it (and stops the agent sandbox).
function M.close_special(name)
	if name == "sandbox" then
		local home = os.getenv("HOME") or ""
		hl.exec_cmd(string.format("%q sandbox stop --all", home .. "/.local/bin/hal"))
		return
	end
	for _, w in ipairs(hl.get_windows({ workspace = "special:" .. name })) do
		hl.dispatch(hl.dsp.window.close({ window = w }))
	end
end

-- Focus mode dims inactive windows even with dimming normally off, restoring on exit.
local focus_dim_was = nil
function M.focus_dim(on)
	if on then
		if focus_dim_was == nil then
			focus_dim_was = {
				hl.get_config("decoration.dim_inactive"),
				hl.get_config("decoration.dim_strength"),
			}
		end
		hl.config({ decoration = { dim_inactive = true, dim_strength = 0.4 } })
	elseif focus_dim_was ~= nil then
		hl.config({
			decoration = { dim_inactive = focus_dim_was[1], dim_strength = focus_dim_was[2] },
		})
		focus_dim_was = nil
	end
end

-- Focus mode app/Quick-App hard distraction blocker: parks blocked windows in `special:focus-held`
-- while Focus is active, shows an OSD notice on attempts, and restores windows when Focus ends.
local focus_block = { active = false, apps = {} }
local last_guard = { target = "", at = 0 }

local function parse_csv(csv)
	local out = {}
	for tok in tostring(csv or ""):gmatch("[^,%s;]+") do
		local low = tok:lower()
		if low ~= "" then
			table.insert(out, low)
		end
	end
	return out
end

function M.focus_block_match(name, class_name, title)
	if not focus_block.active or #focus_block.apps == 0 then
		return nil
	end
	local lname = tostring(name or ""):lower()
	local lclass = tostring(class_name or ""):lower()
	local ltitle = tostring(title or ""):lower()
	for _, tok in ipairs(focus_block.apps) do
		local hit = (lname ~= "" and lname == tok)
			or (lclass ~= "" and lclass:find(tok, 1, true) ~= nil)
			or (ltitle ~= "" and ltitle:find(tok, 1, true) ~= nil)
		if hit then
			return lname ~= "" and lname or tok
		end
	end
	return nil
end

function M.focus_block_notify(target)
	local tok = tostring(target or "")
	if tok == "" then
		return
	end
	local now = os.time()
	if last_guard.target == tok and now - last_guard.at < 1 then
		return
	end
	last_guard.target = tok
	last_guard.at = now
	local home = os.getenv("HOME") or ""
	hl.exec_cmd(string.format("%q focus blocked %q", home .. "/.local/bin/hal", tok))
end

local function restore_held_windows(force_all)
	local active_ws = hl.get_active_workspace()
	local target_id = active_ws and not active_ws.special and active_ws.id or 1
	for _, w in ipairs(hl.get_windows({ workspace = "special:focus-held" }) or {}) do
		if w.mapped and (force_all or M.focus_block_match("", w.class, w.title) == nil) then
			hl.dispatch(hl.dsp.window.move({ workspace = target_id, window = w, follow = false }))
		end
	end
end

function M.focus_block_sync(active, apps_csv)
	focus_block.active = active == true
	focus_block.apps = parse_csv(apps_csv)
	if not focus_block.active or #focus_block.apps == 0 then
		restore_held_windows(true)
		return
	end
	restore_held_windows(false)
	local showing = hl.get_active_special_workspace()
	if showing ~= nil and type(showing.name) == "string" then
		local sp_name = (showing.name:gsub("^special:", ""))
		if M.focus_block_match(sp_name, "", "") ~= nil then
			hl.dispatch(hl.dsp.workspace.toggle_special(sp_name))
		end
	end
	for _, w in ipairs(hl.get_windows({ mapped = true }) or {}) do
		if w.workspace ~= nil and not w.workspace.special and M.focus_block_match("", w.class, w.title) ~= nil then
			hl.dispatch(hl.dsp.window.move({ workspace = "special:focus-held", window = w, follow = false }))
		end
	end
end

return M
