-- Pure 2D monitor rectangle geometry, saved-layout validation, deterministic packing,
-- and directional neighbor lookup. Zero mutable state or compositor side effects.

local util = require("hyprland.util")

local ENTRY_DIRS = { left = true, right = true, up = true, down = true }

local M = {}

function M.is_enabled_monitor(m)
	return m.name ~= "FALLBACK" and m.enabled ~= false
end

function M.monitor_output(m)
	return (m.description ~= nil and m.description ~= "") and ("desc:" .. m.description) or m.name
end

function M.active_outputs(monitors)
	local out = {}
	for _, m in ipairs(monitors) do
		if M.is_enabled_monitor(m) then table.insert(out, M.monitor_output(m)) end
	end
	return out
end

function M.parse_pos(pos)
	if type(pos) ~= "string" then return nil, nil end
	local x, y = pos:match("^%s*(-?%d+)x(-?%d+)%s*$")
	if x == nil then return nil, nil end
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
function M.rects_valid(rects)
	local n = #rects
	if n < 2 then return true end
	for i = 1, n - 1 do
		for j = i + 1, n do
			if rects_overlap(rects[i], rects[j]) then return false end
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
function M.saved_positions_for(saved, active_outputs)
	if #active_outputs < 2 then return {} end
	local copy = {}
	for i, o in ipairs(active_outputs) do copy[i] = o end
	table.sort(copy)
	local keyed = saved["layout:" .. table.concat(copy, "|")]
	if type(keyed) == "table" then return keyed end
	local legacy = {}
	for _, o in ipairs(active_outputs) do
		local entry = saved[o]
		if type(entry) ~= "table" or type(entry.position) ~= "string" then return {} end
		legacy[o] = entry.position
	end
	return legacy
end

function M.machine_spec(machine, output)
	local laptop = machine.laptop
	if laptop ~= nil and output == laptop.output then return laptop end
	for _, m in ipairs(machine.monitors or {}) do
		if m.output == output then return m end
	end
	return { output = output }
end

function M.planned_size(m, machine, saved)
	local out = M.monitor_output(m)
	local spec = M.machine_spec(machine, out)
	local chosen = saved and saved[out] or {}
	local mode = chosen.mode or spec.mode
	local mw, mh = m.width, m.height
	if type(mode) == "string" then
		local pw, ph = mode:match("^(%d+)x(%d+)")
		if pw ~= nil and ph ~= nil then mw, mh = tonumber(pw), tonumber(ph) end
	end
	return util.logical_size({
		width = mw,
		height = mh,
		scale = chosen.scale or spec.scale or 1,
		transform = chosen.transform or spec.transform or 0,
	})
end

-- Validates that `monitors` form a gap-free, overlap-free layout under `planned`
-- positions (falling back to live x/y unless `opts.planned_only`).
function M.validate_rects(monitors, planned, machine, saved, opts)
	opts = opts or {}
	if opts.strict and (planned == nil or next(planned) == nil) then return false end
	local rects, matched = {}, 0
	for _, m in ipairs(monitors) do
		if M.is_enabled_monitor(m) then
			local px, py = M.parse_pos(planned and planned[M.monitor_output(m)])
			if px ~= nil and py ~= nil then matched = matched + 1 end
			local mx = px ~= nil and px or (not opts.planned_only and m.x or nil)
			local my = py ~= nil and py or (not opts.planned_only and m.y or nil)
			if mx ~= nil and my ~= nil and mx > -10000 then
				local mw, mh = M.planned_size(m, machine, saved)
				table.insert(rects, { x = mx, y = my, w = mw, h = mh })
			elseif opts.strict then
				return false
			end
		end
	end
	if opts.strict then return matched > 0 and #rects >= 2 and M.rects_valid(rects) end
	if opts.planned_only and #rects ~= #monitors then return true end
	return M.rects_valid(rects)
end

-- Packs live monitors into explicit gap-free, overlap-free coordinates when saved/default
-- positions are stale or currently overlap, preserving horizontal order or 2-screen stacking.
function M.pack(monitors, machine, saved, hint)
	local items = {}
	for _, m in ipairs(monitors) do
		if M.is_enabled_monitor(m) then
			local out = M.monitor_output(m)
			local w, h = M.planned_size(m, machine, saved)
			local hx, hy = M.parse_pos(hint and hint[out])
			if hx == nil and m.x ~= nil and m.x > -10000 then hx, hy = m.x, m.y or 0 end
			table.insert(items, { out = out, w = w, h = h, hx = hx or 0, hy = hy or 0 })
		end
	end
	if #items < 2 then return {} end
	if #items == 2 and math.abs(items[1].hy - items[2].hy) > math.abs(items[1].hx - items[2].hx) then
		table.sort(items, function(a, b) return a.hy ~= b.hy and a.hy < b.hy or a.out < b.out end)
		return { [items[1].out] = "0x0", [items[2].out] = math.floor((items[1].w - items[2].w) / 2) .. "x" .. items[1].h }
	end
	table.sort(items, function(a, b)
		if a.hx ~= b.hx then return a.hx < b.hx end
		if a.hy ~= b.hy then return a.hy < b.hy end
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

function M.panel_fits(p, others, pos, lay, machine, saved)
	if p == nil or M.parse_pos(pos) == nil then return true end
	local mons, plan = { p }, { [M.monitor_output(p)] = pos }
	for _, m in ipairs(others) do table.insert(mons, m) end
	for k, v in pairs(lay or {}) do
		if plan[k] == nil then plan[k] = v end
	end
	return M.validate_rects(mons, plan, machine, saved)
end

-- Resolves unparked built-in panel position plus peer layout action ("apply"|"sync"|"clear").
function M.resolve_panel_layout(p, built_in, others, default_pos, machine, saved)
	local b_out = p ~= nil and M.monitor_output(p) or built_in.output
	local active_outputs = M.active_outputs(others)
	table.insert(active_outputs, b_out)
	local saved_layout = M.saved_positions_for(saved, active_outputs)
	local saved_pos = saved_layout[b_out] or saved_layout[built_in.output]
	local all_mons = p ~= nil and { p } or {}
	for _, m in ipairs(others) do table.insert(all_mons, m) end
	if #others == 0 then return "auto", "clear", nil end
	if saved_pos ~= nil and M.panel_fits(p, others, saved_pos, saved_layout, machine, saved) then
		return saved_pos, "apply", saved_layout
	end
	if M.parse_pos(default_pos) ~= nil and M.panel_fits(p, others, default_pos, nil, machine, saved) then
		return default_pos, "clear", nil
	end
	if M.parse_pos(default_pos) == nil and p ~= nil and (p.x == nil or p.x > -10000)
		and M.validate_rects(all_mons, nil, machine, saved) then
		return "auto", "clear", nil
	end
	if p ~= nil then
		local hint = next(saved_layout) ~= nil and saved_layout or { [b_out] = default_pos }
		if hint ~= saved_layout then
			for _, m in ipairs(others) do
				local out = M.monitor_output(m)
				hint[out] = M.machine_spec(machine, out).position
			end
		end
		local packed = M.pack(all_mons, machine, saved, hint)
		return packed[b_out] or "auto", "apply", packed
	end
	return "auto", "sync", nil
end

-- Nearest active monitor in 2D direction `dir` from `from`, matching the display arrangement.
-- `rx, ry` (window center or cursor) picks between side-by-side monitors above/below.
---@param monitors HL.Monitor[]
---@param is_live fun(m: HL.Monitor, include_parked?: boolean): boolean
---@param from HL.Monitor|nil
---@param dir string
---@param rx number|nil
---@param ry number|nil
---@return HL.Monitor|nil
function M.neighbor_monitor(monitors, is_live, from, dir, rx, ry)
	if from == nil or not ENTRY_DIRS[dir] then return nil end
	local fw, fh = util.logical_size(from)
	local horiz = dir == "left" or dir == "right"
	local neg = dir == "left" or dir == "up"
	local fp, fs = horiz and from.x or from.y, horiz and fw or fh
	local fo, fos = horiz and from.y or from.x, horiz and fh or fw
	local co = horiz and (ry or (from.y + fh / 2)) or (rx or (from.x + fw / 2))
	local best, best_gap, best_dist, best_center
	for _, m in ipairs(monitors) do
		if m.name ~= from.name and is_live(m) then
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
				if better then best, best_gap, best_dist, best_center = m, gap, dist, cdist end
			end
		end
	end
	return best
end

return M
