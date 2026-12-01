-- HyprMac focus: one button in OmniWM's bar that opens Apple's Focus list (Do Not Disturb, Work, Sleep and
-- the rest). The macOS menu bar is hidden under OmniWM's bar, so this opens hyprmac://focus and HyprMac opens
-- Control Center's Focus list. HyprMac sets `hyprmac_focus` to "on" while a Focus is on.

local look = require("../lib/look")

function render(ctx)
    local on = ctx.data.vars and ctx.data.vars.hyprmac_focus == "on"
    return look.bar(ctx, {
        help = if on then "A Focus is on (click to change)" else "Focus",
        onClick = function()
            omniwm.open("hyprmac://focus")
        end,
        look.glyph{ name = if on then "moon.fill" else "moon", size = look.px(ctx, "symbol"),
            color = if on then "accent" else nil },
    })
end
