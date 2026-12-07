-- HyprMac tray: your menu bar apps (Tailscale, CleanShot, Bitwarden...) inside OmniWM's bar.
-- HyprMac lists them as the `hyprmac_tray` value, each with its click link (it carries a token only the
-- bar gets). Opening that link makes HyprMac open the app's real menu bar menu.
-- Like Omarchy's tray, apps you pin stay in the bar and the rest wait in a drawer behind an arrow. The drawer
-- opens as a panel under the arrow: sliding it open inside the bar made the tray wider than the room beside
-- the MacBook's notch, and OmniWM 0.9 then drops the whole widget, arrow included. Right-click an icon to pin
-- it or put it back in the drawer. Pins live in the widget's store, which outlasts OmniWM restarts; new apps
-- start in the drawer.

local look = require("../lib/look")

local PINS = "pinned"
local MOTION = { response = 0.32, bounce = 0.08 }
local PER_ROW = 6 -- drawer icons per row in the panel

local function items(ctx)
    local raw = ctx.data.vars and ctx.data.vars.hyprmac_tray
    local list = if raw then json.decode(raw) else nil
    return if type(list) == "table" then list else {}
end

local function pins()
    local ok, ids = pcall(omniwm.store.get, PINS)
    local set = {}
    if ok and type(ids) == "table" then
        for _, id in ids do
            if type(id) == "string" then set[id] = true end
        end
    end
    return set
end

local function togglePin(id)
    return function(ctx)
        local set = pins()
        set[id] = if set[id] then nil else true
        local list = {}
        for pinned in set do list[#list + 1] = pinned end
        table.sort(list)
        local ok, err = omniwm.store.set(PINS, list)
        if not ok and err then omniwm.log("HyprMac tray could not save pins: " .. tostring(err)) end
        ctx.state.revision = (ctx.state.revision or 0) + 1
    end
end

local function icon(item, pinned, cell, size)
    local link = if type(item.url) == "string" then item.url else "hyprmac://tray/" .. item.id
    local name = if type(item.title) == "string" and item.title ~= "" and item.title ~= item.name
        then item.name .. ": " .. item.title else item.name
    return ui.stack{ key = item.id, w = cell, h = cell, radius = look.radius(6), hover = look.hover,
        help = name .. (if pinned then " (right-click to move it into the drawer)" else " (right-click to pin it)"),
        appear = { opacity = 0, dx = 8, animate = MOTION },
        exit = { opacity = 0, dx = 8, animate = 0.12 },
        onClick = function()
            omniwm.open(link)
        end,
        onRightClick = togglePin(item.id),
        ui.icon{ app = item.bundle, w = size, h = size, placeholder = "app.dashed" } }
end

local function split(ctx)
    local pinned = pins()
    local front, drawer = {}, {}
    for _, item in items(ctx) do
        if type(item) == "table" and type(item.id) == "string" and type(item.bundle) == "string" then
            if type(item.name) ~= "string" then item.name = item.bundle end
            if pinned[item.id] then front[#front + 1] = item else drawer[#drawer + 1] = item end
        end
    end
    return front, drawer
end

local function sizes(ctx)
    local scale = look.scale(ctx)
    -- Bigger than a macOS menu bar icon (16) with a gap between cells, so neighbours are easy to tell apart.
    return 20 * scale, math.max(26 * scale, ctx.data.bar.style.height - 6), scale
end

function popout(ctx)
    local _, drawer = split(ctx)
    local size, cell, scale = sizes(ctx)
    local lines = {}
    for index, item in drawer do
        if (index - 1) % PER_ROW == 0 then lines[#lines + 1] = { gap = 4 * scale } end
        local line = lines[#lines]
        line[#line + 1] = icon(item, false, cell, size)
    end
    local rows = { gap = 4 * scale, center = false }
    for _, line in lines do rows[#rows + 1] = ui.row(line) end
    rows[#rows + 1] = look.text{ text = "Right-click an app to pin it in the bar", size = 11,
        color = "secondaryForeground" }
    return ui.stack{ pad = 8 * scale, ui.column(rows) }
end

function render(ctx)
    local front, drawer = split(ctx)
    if #front == 0 and #drawer == 0 then
        return ui.box{ w = 0, h = 0 }
    end
    local size, cell, scale = sizes(ctx)
    local row = { gap = 3 * scale }
    -- The arrow opens the drawer as a panel, so the bar keeps its width and the arrow and pinned apps stay put.
    if #drawer > 0 then
        row[#row + 1] = ui.stack{ key = "arrow", w = math.max(14 * scale, cell * 0.6), h = cell,
            radius = look.radius(6), hover = look.hover,
            help = #drawer .. " more menu bar apps",
            onClick = ui.popout,
            look.glyph{ name = "chevron.down", size = 10 * scale, weight = "semibold", color = "secondaryForeground" } }
    end
    for _, item in front do row[#row + 1] = icon(item, true, cell, size) end
    return look.bar(ctx, row)
end
