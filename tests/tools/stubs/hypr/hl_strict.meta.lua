---@meta
-- Strict nullable augmentations for Hyprland's Lua API (extends /usr/share/hypr/stubs/hl.meta.lua).
-- Forces lua-language-server `need-check-nil` on nullable/expired userdata fields and event callbacks.

---@class HL.Window
---@field at HL.Vec2|nil
---@field size HL.Vec2|nil
---@field workspace HL.Workspace|nil
---@field monitor HL.Monitor|nil

---@class HL.Workspace
---@field id integer|nil
---@field monitor HL.Monitor|nil
---@field last_window HL.Window|nil
---@field fullscreen_window HL.Window|nil
---@field get_windows fun(self: HL.Workspace): HL.Window[]|nil

---@class HL.Monitor
---@field active_workspace HL.Workspace|nil
---@field active_special_workspace HL.Workspace|nil

---@class HL.API
---@field on fun(event: "window.open"|"window.open_early"|"window.close"|"window.destroy"|"window.active"|"window.fullscreen"|"window.class"|"window.title"|"window.move_to_workspace", cb: fun(win?: HL.Window)): HL.EventSubscription
---@field on fun(event: "window.update_state", cb: fun(win?: HL.Window, changes?: HL.WindowStateUpdate)): HL.EventSubscription
---@field on fun(event: "workspace.active"|"workspace.created"|"workspace.created_early"|"workspace.removed"|"workspace.move_to_monitor"|"workspace.special_active", cb: fun(ws?: HL.Workspace)): HL.EventSubscription
---@field on fun(event: "monitor.added"|"monitor.removed"|"monitor.focused"|"monitor.layout_changed", cb: fun(mon?: HL.Monitor)): HL.EventSubscription
---@field on fun(event: HL.EventName, cb: fun(...)): HL.EventSubscription
---@field get_cursor_pos fun(): HL.Vec2|nil
---@field get_active_window fun(): HL.Window|nil
---@field get_active_workspace fun(monitor?: HL.MonitorSelector): HL.Workspace|nil
---@field get_active_special_workspace fun(monitor?: HL.MonitorSelector): HL.Workspace|nil
---@field get_active_monitor fun(): HL.Monitor|nil
---@field get_monitor fun(selector: HL.MonitorSelector): HL.Monitor|nil
---@field get_monitor_at fun(x: number|HL.Vec2, y?: number): HL.Monitor|nil
---@field get_monitor_at_cursor fun(): HL.Monitor|nil
---@field get_window fun(selector: HL.WindowSelector): HL.Window|nil
---@field get_workspace fun(selector: HL.WorkspaceSelector): HL.Workspace|nil
