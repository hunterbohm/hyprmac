-- HyprMac reading mode, run inside OmniWM (installed by HyprMac; install.sh replaces this file).
--
-- HyprMac's ⌥⇧F marks the focused window `hyprmac-reading:<max width>:<window>` and floats it. From then on this
-- module keeps it in reading mode: a floating reading window is placed as the reading column, a reading window that
-- shares its workspace (with tiled windows or other reading windows) is tiled, and one left alone floats back as the
-- column. Only workspace moves tile or float it back, and only on the two workspaces the move touched. The marks are
-- the state: OmniWM drops them when a window closes, and HyprMac removes them for ⌥⇧F off and `togglefloating`.
-- `movetoworkspace` marks the moved window `hyprmac-follow`; this module then shows it once its layout is final, so the
-- workspace is revealed once, already laid out.

local PREFIX = "hyprmac-reading:"
local FOLLOW = "hyprmac-follow"
local DEFAULT_WIDTH = 1600
local READS = { "windows", "monitors", "frames", "details", "marks" }

-- The reading column on a monitor: 68% of its working frame's width (at most `maxWidth`) by 85% of its height,
-- centered. Frames are OmniWM's: points from the main display's bottom-left corner, y up.
local function column(monitor, maxWidth: number)
    local f = monitor and monitor.workingFrame
    if not f then return nil end
    local width = math.floor(math.min(f.width * 0.68, maxWidth) + 0.5)
    local height = math.floor(f.height * 0.85 + 0.5)
    return {
        x = f.x + math.floor((f.width - width) / 2 + 0.5),
        y = f.y + math.floor((f.height - height) / 2 + 0.5),
        width = width,
        height = height,
    }
end

-- Window id -> the reading column's max width, for every window in reading mode.
local function readingWidths(marks)
    local widths = {}
    for _, m in marks or {} do
        if string.sub(m.name, 1, #PREFIX) == PREFIX then
            widths[m.id] = tonumber(string.match(m.name, "^hyprmac%-reading:(%d+)")) or DEFAULT_WIDTH
        end
    end
    return widths
end

local function monitorOf(e, w)
    for _, m in e.monitors or {} do
        if m.id == w.monitor then return m end
    end
end

-- Registers the handlers with OmniWM's `omniwm` (init.luau: `require("./hyprmac/reading-mode").install(omniwm)`).
local function install(wm)
    -- Window `waitFor` -> the moved window to show once `waitFor` has changed state.
    local follows = {}
    -- The followed window just shown. A floating window shown in the move's own callback can lose focus to nothing
    -- right after, as OmniWM finishes the move; then it is shown again.
    local showing = nil

    local function show(id)
        wm.dispatch("window", "navigate", id)
        showing = id
        wm.timer({ afterSeconds = 1 }, function()
            if showing == id then showing = nil end
        end)
    end

    wm.on("window.active", function(e)
        local id = showing
        showing = nil
        if id and e.id == nil then wm.dispatch("window", "navigate", id) end
    end)

    local function place(e, w, width)
        local r = column(monitorOf(e, w), width)
        if r then wm.dispatch("window", "set-floating-frame", w.id, r) end
    end

    -- HyprMac's ⌥⇧F floated a window it marked (or this module floated one back): place it as the reading column.
    -- Show a followed window once the window it waits for has changed.
    wm.on("window.update_state", function(e)
        local movedId = follows[e.id]
        if e.floating then
            local width = readingWidths(e.marks)[e.id]
            for _, w in e.windows or {} do
                if w.id == e.id and width then place(e, w, width) end
            end
        end
        if movedId then
            follows[e.id] = nil
            show(movedId)
        end
    end, { reads = READS })

    wm.on("window.move_to_workspace", function(e)
        local widths = readingWidths(e.marks)
        local followed = false
        for _, m in e.marks or {} do
            if m.name == FOLLOW then
                wm.dispatch("mark", "remove", FOLLOW)
                followed = m.id == e.id
            end
        end
        local waitFor = nil
        for _, ws in { e.previousWorkspaceName, e.workspaceName } do
            -- What makes a workspace shared: tiled windows and reading windows. Dialogs and other floats don't count.
            local count, mine = 0, {}
            for _, w in e.windows or {} do
                if w.workspace == ws and not w.scratchpad and (not w.floating or widths[w.id]) then
                    count += 1
                    if widths[w.id] then table.insert(mine, w) end
                end
            end
            for _, w in mine do
                local toggles = (count > 1 and w.floating) or (count == 1 and not w.floating)
                if toggles then
                    -- Floated back windows are placed by the update_state handler; a hidden one gets the frame when
                    -- its workspace shows.
                    wm.dispatch("window", "toggle-floating", w.id)
                    if ws == e.workspaceName then waitFor = w.id end
                elseif count == 1 and w.id == e.id then
                    -- Moved alone, still floating: fit it to the column of the screen it landed on.
                    place(e, w, widths[w.id])
                end
            end
        end
        if followed then
            if waitFor then
                follows[waitFor] = e.id
                -- Should OmniWM refuse the toggle, show the moved window anyway.
                wm.timer({ afterSeconds = 1 }, function()
                    if follows[waitFor] == e.id then
                        follows[waitFor] = nil
                        show(e.id)
                    end
                end)
            else
                show(e.id)
            end
        end
    end, { reads = READS })
end

return { install = install, column = column, readingWidths = readingWidths }
