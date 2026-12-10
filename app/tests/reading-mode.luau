-- Tests for config/omniwm/reading-mode.luau against a fake `omniwm`: the handlers it registers get OmniWM-shaped
-- events, and the tests check the actions it dispatches. Run by app/test.sh with the `luau` CLI.

local handlers, dispatched, timers = {}, {}, {}
local omniwm = {
    on = function(name, fn, _) handlers[name] = fn end,
    dispatch = function(...)
        local words = {}
        for _, a in { ... } do
            table.insert(words, if type(a) == "table" then string.format("%d %d %d %d", a.x, a.y, a.width, a.height) else tostring(a))
        end
        table.insert(dispatched, table.concat(words, " "))
    end,
    timer = function(_, fn) table.insert(timers, fn) end,
}
local reading = require("../../config/omniwm/reading-mode")
reading.install(omniwm)

-- One 1024×768 screen whose working frame is 1004×658 at (10, 68), and an ultrawide.
local MONITORS = {
    { id = "1", workingFrame = { x = 10, y = 68, width = 1004, height = 658 } },
    { id = "2", workingFrame = { x = 1024, y = 0, width = 3420, height = 1360 } },
}
local failures = 0
local function expect(ok, what)
    if not ok then
        failures += 1
        print("FAIL: " .. what)
    end
end
local function sameList(a, b)
    if #a ~= #b then return false end
    for i = 1, #a do if a[i] ~= b[i] then return false end end
    return true
end
local function show(list) return "[" .. table.concat(list, " | ") .. "]" end

-- A window row as OmniWM's `windows` + `details` reads give it.
local function W(id, workspace, floating, monitor)
    return { id = id, workspace = workspace, floating = floating, monitor = monitor or "1" }
end
local function mark(id, width) return { name = "hyprmac-reading:" .. (width or 1600) .. ":ow_" .. id, id = id } end

local function moved(id, from, to, windows, marks)
    table.clear(dispatched)
    table.clear(timers)
    handlers["window.move_to_workspace"]({ id = id, previousWorkspaceName = from, workspaceName = to,
        windows = windows, monitors = MONITORS, marks = marks })
    return table.clone(dispatched)
end
local function stateChanged(id, floating, windows, marks)
    table.clear(dispatched)
    handlers["window.update_state"]({ id = id, floating = floating, windows = windows, monitors = MONITORS, marks = marks })
    return table.clone(dispatched)
end
local function check(got, want, what) expect(sameList(got, want), what .. ": got " .. show(got)) end

local COLUMN = "171 118 683 559" -- the reading column on screen 1
local function placed(id) return "window set-floating-frame " .. id .. " " .. COLUMN end

-- The column: 68% of the working width by 85% of its height, centered; at most the max width
local c = reading.column(MONITORS[1], 1600)
expect(c.x == 171 and c.y == 118 and c.width == 683 and c.height == 559, "column: 68% × 85% of the working frame, centered")
c = reading.column(MONITORS[2], 1600)
expect(c.width == 1600 and c.x == 1024 + 910 and c.height == 1156 and c.y == 102, "column: capped at the max width on an ultrawide")
expect(reading.column(nil, 1600) == nil, "column: no monitor, no column")
local widths = reading.readingWidths({ mark("A", 1200), mark("B"), { name = "work", id = "C" } })
expect(widths.A == 1200 and widths.B == 1600 and widths.C == nil, "marks: reading windows with their widths; other marks ignored")

-- ⌥⇧F: HyprMac marks the window and floats it; the module places it as the column
check(stateChanged("A", true, { W("A", "1", true) }, { mark("A") }), { placed("A") }, "⌥⇧F places the floated reading window")
check(stateChanged("F", true, { W("F", "1", true) }, { mark("A") }), {}, "a window floated some other way is left alone")
check(stateChanged("A", false, { W("A", "1", false) }, { mark("A") }), {}, "tiling a reading window places nothing")
-- a max width given to ⌥⇧F narrows the column (and it centers on that screen)
check(stateChanged("A", true, { W("A", "1", true) }, { mark("A", 500) }), { "window set-floating-frame A 262 118 500 559" },
    "the max width ⌥⇧F was given is kept")

-- 1. The reading window follows a move to a workspace with another app: it tiles there, and the workspace shows once
-- it has tiled
local follow = { name = "hyprmac-follow", id = "A" }
check(moved("A", "1", "2", { W("A", "2", true), W("Y", "2", false) }, { mark("A"), follow }),
    { "mark remove hyprmac-follow", "window toggle-floating A" }, "moved to an occupied workspace, the reading window tiles")
check(stateChanged("A", false, { W("A", "2", false), W("Y", "2", false) }, { mark("A") }), { "window navigate A" },
    "followed: the moved window shows once it has tiled")
-- 2. ...moved back to its empty workspace, it floats back as the column, then shows
check(moved("A", "2", "1", { W("A", "1", false), W("Y", "2", false) }, { mark("A"), follow }),
    { "mark remove hyprmac-follow", "window toggle-floating A" }, "moved back alone, it floats back")
check(stateChanged("A", true, { W("A", "1", true), W("Y", "2", false) }, { mark("A") }), { placed("A"), "window navigate A" },
    "floated back, it is placed as the column and then shown")
-- OmniWM refusing the toggle: the moved window still shows, a second later
moved("A", "1", "2", { W("A", "2", true), W("Y", "2", false) }, { mark("A"), follow })
expect(#timers == 1, "a followed move waiting on a toggle sets a fallback timer")
table.clear(dispatched); timers[1]()
check(dispatched, { "window navigate A" }, "the fallback shows the moved window when no state change came")

-- 3. Another app moves silently into the reading window's workspace: the reading window tiles, focus is left alone
check(moved("B", "2", "1", { W("A", "1", true), W("B", "1", false), W("Z", "2", false) }, { mark("A") }),
    { "window toggle-floating A" }, "an app moved in silently tiles the reading window, no navigate")
-- followed in: the workspace shows after the reading window has tiled
check(moved("B", "2", "1", { W("A", "1", true), W("B", "1", false) }, { mark("A"), { name = "hyprmac-follow", id = "B" } }),
    { "mark remove hyprmac-follow", "window toggle-floating A" }, "an app followed in tiles the reading window first")
check(stateChanged("A", false, { W("A", "1", false), W("B", "1", false) }, { mark("A") }), { "window navigate B" },
    "...then shows the moved app")

-- 4. The app moves back out: the reading window alone again floats back (on a hidden workspace too: OmniWM keeps the
-- frame and applies it when the workspace shows)
check(moved("B", "1", "2", { W("A", "1", false), W("B", "2", false) }, { mark("A") }),
    { "window toggle-floating A" }, "an app moved out leaves the reading window to float back")
-- followed out: nothing to wait for on the destination, so it shows at once
check(moved("B", "1", "2", { W("A", "1", false), W("B", "2", false) }, { mark("A"), { name = "hyprmac-follow", id = "B" } }),
    { "mark remove hyprmac-follow", "window toggle-floating A", "window navigate B" },
    "an app followed out shows at once; the reading window left behind floats back")

-- 5. The reading window moves alone to an empty workspace: it stays floating, refit to the screen it landed on
check(moved("A", "1", "3", { W("A", "3", true, "2") }, { mark("A") }), { "window set-floating-frame A 1934 102 1600 1156" },
    "moved to an empty workspace on another screen, it fits that screen's column")
check(moved("A", "1", "3", { W("A", "3", true), W("A2", "3", true) }, { mark("A") }), { placed("A") },
    "a dialog or other floating window on the destination doesn't count")

-- 6. Two reading windows meet: both tile; parted, both float back
check(moved("C", "2", "1", { W("A", "1", true), W("C", "1", true) }, { mark("A"), mark("C") }),
    { "window toggle-floating A", "window toggle-floating C" }, "two reading windows on one workspace both tile")
check(moved("C", "1", "2", { W("A", "1", false), W("C", "2", false) }, { mark("A"), mark("C") }),
    { "window toggle-floating A", "window toggle-floating C" }, "parted, both float back")

-- A followed window that loses focus to nothing right after it was shown (OmniWM finishing a floating window's move)
-- is shown again, once; focus moving to any window ends that
moved("F", "2", "1", { W("A", "1", true), W("F", "1", true) }, { mark("A"), { name = "hyprmac-follow", id = "F" } })
table.clear(dispatched); handlers["window.active"]({ id = nil })
check(dispatched, { "window navigate F" }, "a followed window that lost focus to nothing is shown again")
table.clear(dispatched); handlers["window.active"]({ id = nil })
check(dispatched, {}, "...only once")
moved("F", "2", "1", { W("A", "1", true), W("F", "1", true) }, { mark("A"), { name = "hyprmac-follow", id = "F" } })
handlers["window.active"]({ id = "F" }); table.clear(dispatched); handlers["window.active"]({ id = nil })
check(dispatched, {}, "once the followed window has focus, losing it later is left alone")
moved("F", "2", "1", { W("A", "1", true), W("F", "1", true) }, { mark("A"), { name = "hyprmac-follow", id = "F" } })
for _, t in timers do t() end
table.clear(dispatched); handlers["window.active"]({ id = nil })
check(dispatched, {}, "a second after it was shown, losing focus is left alone")

-- 7. Windows not in reading mode never change, and floating ones don't count as company
check(moved("B", "2", "1", { W("A", "1", false), W("B", "1", false) }, {}), {}, "nothing in reading mode, nothing happens")
check(moved("F", "2", "1", { W("A", "1", true), W("F", "1", true) }, { mark("A") }), {},
    "a dialog or other floating window joining doesn't tile the reading window")
check(moved("B", "1", "2", { W("A", "1", false), W("F", "1", true), W("B", "2", false) }, { mark("A") }),
    { "window toggle-floating A" }, "left with only a floating window, the reading window floats back; the float is untouched")
check(moved("B", "2", "3", { W("A", "1", true), W("Y", "1", false), W("B", "3", false), W("C", "4", false) },
    { mark("A"), mark("C") }), {}, "reading windows on workspaces the move didn't touch stay as they are")
local scratch = W("S", "1", true); scratch.scratchpad = true
check(moved("B", "2", "1", { W("A", "1", true), scratch }, { mark("A"), mark("S") }), {},
    "a scratchpad window doesn't count and isn't touched")
-- a follow with nothing to change shows the moved window at once
check(moved("B", "2", "3", { W("B", "3", false) }, { { name = "hyprmac-follow", id = "B" } }),
    { "mark remove hyprmac-follow", "window navigate B" }, "a followed move with no reading windows shows at once")

if failures == 0 then
    print("reading-mode.luau: all passed")
else
    print("reading-mode.luau: " .. failures .. " failed")
    error("failed")
end
