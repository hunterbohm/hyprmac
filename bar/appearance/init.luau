-- HyprMac appearance: one button in OmniWM's bar that switches macOS between Light and Dark mode.
-- OmniWM's bar covers the macOS menu bar and its Control Center has no appearance switch, so this opens
-- hyprmac://appearance/toggle and HyprMac flips the System Settings > Appearance setting.

local look = require("../lib/look")

function render(ctx)
    local dark = ctx.data.appearance == "dark"
    return look.bar(ctx, {
        help = if dark then "Dark mode (click for Light)" else "Light mode (click for Dark)",
        onClick = function()
            omniwm.open("hyprmac://appearance/toggle")
        end,
        -- Apple's own Dark Mode symbol: the moon is the Focus button's, as in Control Center.
        look.glyph{ name = "circle.lefthalf.filled", size = look.px(ctx, "symbol") },
    })
end
