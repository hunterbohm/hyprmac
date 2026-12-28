# HyprMac

Hyprland's feel on a Mac: tiling with gaps, animations, gradient borders, and Hyprland shortcuts, set up
from a `hyprland.conf` in Hyprland's own syntax. Your normal Mac apps keep working.

macOS can't run Hyprland itself. HyprMac has two parts:

- **[OmniWM](https://github.com/BarutSRB/OmniWM)** does the tiling. It has a dwindle layout (Hyprland's
  default), a scrolling layout, animations and borders.
- **The HyprMac agent** reads `~/.config/hyprmac/hyprland.conf`. It catches your shortcuts and carries out
  each Hyprland dispatcher through OmniWM. It also writes your look-and-feel settings (gaps, borders,
  animations, layout, mouse binds and workspaces) into OmniWM's settings.

Needs an Apple Silicon Mac with macOS 26 or later, Homebrew, and the Xcode Command Line Tools.

## Install

Needs Homebrew (it installs OmniWM). Pick one:

**Download (signed and notarized by Apple, no Xcode tools needed)**

1. Download `HyprMac-<version>.zip` from the [latest release](https://github.com/hunterbohm/hyprmac/releases/latest) and unzip it.
2. Run `HyprMac.app/Contents/Resources/install.sh`. It checks the app is notarized, copies it to `~/Applications`
   and sets everything up.

**From source** (needs the Xcode Command Line Tools)

```sh
./install.sh
```

Both do the same setup:

- installs OmniWM, Ghostty if it's missing, and libimobiledevice (it reads your iPhone's battery);
- puts `HyprMac.app` in `~/Applications` (built from source, or the signed download);
- adds `hyprmac` and `hyprctl` to `~/.local/bin`;
- copies the default config, unless you already have one;
- puts HyprMac's battery panel, menu bar apps tray, Light/Dark mode button and Focus button in OmniWM's bar;
- starts everything at login.

macOS then asks for two permissions in System Settings → Privacy & Security:

- **Accessibility**: turn on OmniWM and HyprMac.
- **Input Monitoring**: turn on OmniWM.

OmniWM also shows its own permission window the first time. Screen Recording is optional there and
gives overview its window previews. Press Continue, and HyprMac applies its settings by itself. The
installer waits until both are on. Running it again is safe. A source build is signed with its own
certificate (made once on your Mac), so macOS keeps its permission when it is rebuilt. Switching between a
source build and a download changes who signed HyprMac, so turn its Accessibility switch on once more; updates
between downloads keep it.

### Updates

A downloaded copy keeps itself current. About once a day it checks GitHub for a newer release, downloads and
checks it in the background, and installs it when you have been idle for 5 minutes, or at your next login or
relaunch, whichever comes first. It never installs while you hold a submap or have record mode or the prompter up.
The install restarts only HyprMac's own agent (a second or two). OmniWM keeps running, so your windows and workspace
layout stay as they are, and the Accessibility switch stays on. A toast says "HyprMac updated to X" afterwards.

It installs a release only if that release is notarized by Apple, signed by the same Apple developer team as the
copy you are running, has the same bundle id, and is newer; it checks the downloaded app again right before
installing. Anything else is refused.

- Turn automatic installs off: put `auto_update = false` inside `hyprmac { }` in `hyprland.conf`. You still get a
  "HyprMac X is available" toast, and `hyprctl update` installs it when you choose.
- Turn the daily check off as well: `check_updates = false` in the same block.
- `hyprctl update` installs now, `hyprctl update --check` only looks, and `hyprctl status` shows which mode you are in.
- If an automatic install fails, it is not retried by itself; `hyprctl update` shows why (details in
  `~/.local/state/hyprmac/update-install.log`).

A build from source never updates itself: `git pull`, then `./install.sh`.

Quit AeroSpace or yabai first, because two tiling managers fight over the same windows.

To undo everything, run `./uninstall.sh`. It keeps your config; `--purge` deletes it as well, and
`--remove-omniwm` also uninstalls OmniWM.

## Keys

SUPER is your **Option (⌥)** key, which sits where Super does on a PC keyboard. ALT is Command (⌘), and
CTRL is Control. You can also name a Mac key directly with `OPTION`, `COMMAND`, `CONTROL` or `HYPER`
(all four held). To make SUPER a different key, set `super_key` inside `hyprmac { }`.

| Keys | Does |
|---|---|
| ⌥ Return | new Ghostty window |
| ⌥ ⇧ Return / ⌥ E | browser / new Finder window |
| ⌥ B C T O D | jump to Helium, Codex, Ghostty, Obsidian, Vesktop (opens the app if it has no window) |
| ⌥ H J K L | move focus |
| ⌥ ⇧ H J K L | move the window: swaps with the tile that way; on a dwindle workspace with nothing there, it goes beside, above or below its partner (like AeroSpace) |
| ⌥ ⌃ H J K L | move the window into a stack |
| ⌥ 1–9, 0 | go to workspace 1–10 (⌃ 1–0 too) |
| ⌥ ⇧ 1–9, 0 | send the window to that workspace and go with it |
| ⌥ A / ⌥ S | the right / left workspace on a second screen |
| ⌥ Tab, ⌥ scroll | previous workspace, next or previous workspace |
| ⌥ W | close the window |
| ⌥ F | fullscreen |
| ⌥ ⇧ F | reading mode: float the window as a centered column; again to tile it. It tiles while another app shares its workspace and floats back when it is alone again |
| ⌥ V | float or tile |
| ⌥ / | flip the split |
| ⌥ , | even out the sizes |
| ⌥ − / ⌥ = | narrower / wider (add ⇧ for height) |
| ⌥ R | resize mode: H J K L, B to even out, Esc to leave |
| ⌥ Z / ⌥ ⇧ Z | show or hide the scratchpad / send the window there |
| ⌥ ⇧ / | switch this workspace between dwindle and scrolling |
| ⌥ ⇧ O | overview |
| ⌥ ` | drop-down terminal |
| ⌃ ⌥ Space | command palette |
| ⌥ + left drag / right drag | move / resize a window |
| ⌃ ⌥ J K, ⌃ ⌥ ⇧ J K | focus the next screen, send the window to the next screen |
| Hyper R | record mode: tile everything inside a centered 2134×1200 stage, border off; again to stop |
| Hyper P | prompter: float the focused window (an Obsidian note) in the margin right of the stage |
| Hyper L | your theme switch |

Hyper is ⌘⌃⌥⇧ held together. Record mode and the prompter end when the agent restarts.

`hyprctl binds` lists every key in your config.

Gaps: 10 points when another screen is connected, none on the MacBook screen alone
(`laptop_gaps = false` in `hyprmac { }`). A lone window keeps its gaps, as in Hyprland.
Every screen gets the same gap below the bar: OmniWM counts the top gap from each screen's own menu bar,
so HyprMac gives a screen whose menu bar differs from the main one (a monitor next to a MacBook with a notch)
its own top gap in OmniWM's `[[monitorGapOverrides]]`.

## Bar

OmniWM draws the bar. Click its battery for HyprMac's battery panel: the Mac's battery, then your
devices, as in Apple's Batteries widget.

- **iPhone and iPad**: read over Wi-Fi once a minute. The phone needs to sync with this Mac over Wi-Fi
  (Finder → your iPhone → "Show this iPhone when on Wi-Fi") and be on the same network. A sleeping phone
  drops off Wi-Fi now and then, so the panel keeps the last reading and says how old it is.
- **AirPods, keyboard, mouse**: Bluetooth devices that are connected and report a battery. AirPods show
  left, right and case. The first time, the panel has a button to give OmniWM Bluetooth access.

**Menu bar apps** (Tailscale, CleanShot, Bitwarden and so on) sit in OmniWM's bar next to the volume and
Wi-Fi, like Waybar's tray. OmniWM's bar covers the macOS menu bar, so HyprMac finds each app's menu bar
item, shows the app's icon in the bar, and opens the app's real menu when you click it. The menu opens
where the app's hidden menu bar item sits, on the right side of the screen you clicked.
- macOS keeps menu bar items only on the screen whose menu bar is active. When you click the tray on
  another screen, HyprMac first focuses that screen's window, or clicks its bare desktop when it has none,
  so the menu opens there.
- On macOS 27 the tray also shows items macOS tucks behind its own overflow arrow, and live activities
  (T3 Code's agents, for one) under their app's icon.
- When OmniWM restarts (its setup guide does that), HyprMac sends the list again within a few seconds.
- Like Omarchy's tray, apps sit in a drawer behind a `⌄` arrow until you pin them. Click the arrow and the
  drawer opens as a panel under it, so the bar keeps its width beside the MacBook's notch. Right-click an app
  to pin it next to the arrow, and right-click a pinned app to put it back in the drawer. Pins are kept across
  restarts; apps you haven't pinned, new ones included, start in the drawer.
- Leave an app out with `tray_hide = Google Drive, Another App` in `hyprmac { }` (app names or bundle IDs).
- Quit menu bar hiders such as Thaw, Ice or Bartender: the bar shows every item itself.
- Workspaces with no windows don't show in the bar, which leaves room for the tray on a MacBook.
- The bar has no blurred strip behind it, like the macOS menu bar, and hides while a video or app is full
  screen. HyprMac keeps the real macOS menu bar invisible under it, so it no longer shows through when the
  pointer reaches the top of the screen or a menu opens. App menus (File, Edit) stay hidden too, also in full
  screen; a full-screen app's title bar still slides down.
- Tray icons are 20 points with a small gap between them, bigger than macOS's own menu bar icons, so they are
  easy to tell apart and click.

**Light and Dark mode**: in OmniWM's Control Center (the switches icon), under Dark Mode, so it takes no room
in the bar.

**Focus**: the bar shows a Focus icon only while a Focus is on: that mode's own icon in its color (Work's ID
card, Sleep's bed), within a second. Click it for the panel with your modes. With Focus off, open Control
Center and click Focus, under Dark Mode, to see your modes (Do Not Disturb, Work, Sleep and the rest); click
one to turn it on, or the one that is on to turn it off. Two things to set up once, both from that list:
- **Full Disk Access** for HyprMac (System Settings → Privacy & Security), to read your modes and which one is
  on: macOS keeps them in `~/Library/DoNotDisturb`, which needs it.
- **Add the HyprMac Focus shortcut**: the list makes it, and Shortcuts asks you to add it. Shortcuts is the
  only way macOS lets an app other than Apple's switch Focus. When you add a Focus mode, the list asks you to
  add the shortcut again (choose Replace).

A Focus that a schedule turned on shows as a filled moon. Scripts can open `hyprmac://focus/toggle/<mode id>`.

**Notifications**: the bell in OmniWM's bar opens your notifications. On macOS 26 OmniWM can't clear
them itself (it looks for a part of macOS 27), and its list stops updating.
- The installer edits OmniWM's notifications panel so that Clear All and × hide notifications in the bar
  at once. The bar remembers what you cleared, also after a restart. macOS's own Notification Center keeps
  its copy until it drops old ones itself.
- HyprMac watches for notifications coming and going and tells the panel to update, so the bell's count
  stays right.
- When OmniWM updates, HyprMac makes a fresh copy of its panel and edits it again within a minute, so an
  old copy can't break the bell. It does the same for Control Center's Focus section. `hyprctl patch-bar`
  does both at once.
- If you already made your own copy of that panel or of Control Center, HyprMac leaves it alone.

**Notification banners**: macOS draws them just below the menu bar, or at the very top of the screen when
the menu bar hides itself, which is under OmniWM's bar. HyprMac moves them down so they start just below
the bar.

## Config

Edit `~/.config/hyprmac/hyprland.conf`. Saving applies it at once, as in Hyprland. If a line has a
mistake, a red bar at the top of the screen shows the line number and what's wrong.

Supported Hyprland syntax:

- `$variables`, `source = file`, `exec-once`, `exec`.
- `bind` with the `l r e n m t i d s o` flags: `binde` repeats while held, `bindm` binds the mouse (OmniWM 0.9
  dropped the setting for which key the drag needs, so HyprMac can no longer pass it on), and
  `bindd` takes a description.
- `submap`, `unbind`, and `workspace = N, monitor:..., layout:..., name:...`.
- These sections:
  - `general`: gaps (`gaps_out` takes one value or top, right, bottom, left), borders, gradient colors,
    layout.
  - `animations`: `enabled`, plus HyprMac's `speed` and `pictures`. With `pictures = true`, moving, resizing or closing a
    tiled window, fullscreen and switching workspaces glide pictures of the windows at the screen's full rate while the real ones
    catch up underneath. HyprMac then asks for Screen Recording; without it, windows move the plain way.
  - `input`: `follow_mouse`.
  - `dwindle`: `split_width_multiplier`, `smart_split`, `default_split_ratio`.
- `monitor`, `windowrule`, `layerrule` and `env` lines are accepted and ignored.

Dispatchers:

- **Windows**: `exec`, `killactive`, `togglefloating`, `fullscreen`, `movefocus`, `movewindow` and
  `swapwindow` (including `mon:`), `moveintogroup`, `resizeactive`, `togglesplit`, `swapsplit`,
  `layoutmsg`, `centerwindow`, `changegroupactive`.
- **Workspaces**: `workspace` (a number, `±1`, `previous`, `name:`), `movetoworkspace`,
  `movetoworkspacesilent`, `togglespecialworkspace`.
- **Screens**: `focusmonitor`, `movecurrentworkspacetomonitor`.
- **Other**: `focuscurrentorlast`, `submap`, `dpms`.
- **HyprMac extras**:
  - `focusapp, <bundle id or app name>`
  - `layout, dwindle|scrolling|toggle`
  - `overview`
  - `balance`
  - `sendshortcut, MODS, key`
  - `readingmode [max width]`, `recordmode, WxH`, `prompter, WxH`
  - `reserve, right 336 [display UUID]`: keep room free at a screen edge for another app's panel, like Hyprland's `addreserved` (`reserve, right 0` frees it). The Hereby recorder's side strip uses it.
  - `omniwm, <any omniwmctl command>`
- **Ignored, with a note in the log** (macOS has no match): `pseudo`, `pin`, `togglegroup`, `exit`.

## Commands

```
hyprctl reload              reread the config
hyprctl dispatch DISPATCHER [ARG]
hyprctl binds               list your keys
hyprctl check [FILE]        check a config for mistakes
hyprctl status              is everything running?
```

The log is at `~/.local/state/hyprmac/hyprmac.log`.

## License

MIT, see [LICENSE](LICENSE). The bar's battery panel (`bar/battery-details/`) is based on
[OmniWM](https://github.com/OmniNull/OmniWM)'s battery widget and stays under OmniWM's license, GPL-2.0-only
([bar/battery-details/LICENSE](bar/battery-details/LICENSE)).
