# AirAgent

`ui` drives a Mac's GUI from the command line, so that an AI agent (or a script) can work the Mac the way a person
does: clicks, drags, scrolling, keys, typed text, menu choices, the accessibility tree of any app, and screenshots
scaled to points (a pixel in the image is a point you can click).

It started as the GUI test driver of [AirSCP](https://github.com/kleash/airscp) (`testenv/uidriver`).

## Build

```sh
./build.sh          # bin/ui and bin/Porter Screenshot.app
```

Once per Mac: System Settings ▸ Privacy & Security ▸ **Accessibility**: turn on the terminal app that runs `ui`.
Then run `bin/ui shot /tmp/x.png` once and, in **Screen Recording**, turn on "Porter Screenshot". Screenshots get a
small app of their own so that the terminal doesn't need Screen Recording. Rebuilding that app (`./build.sh --force`)
changes its signature: grant it again.

## Commands

```
ui shot PATH                     screenshot of the main display, scaled to points
ui click X Y [right|double]      click at screen point X Y (top-left origin, as in the screenshot)
ui drag X1 Y1 X2 Y2              press, move, release
ui scroll DY [X Y]               scroll by DY lines (negative = down)
ui type TEXT                     type TEXT as Unicode (any keyboard layout)
ui key COMBO                     cmd+n, cmd+shift+period, return, esc, tab, down, f5…
ui tree APP [DEPTH]              accessibility tree: role, title/description/value, identifier, frame
ui press APP TEXT [N]            AXPress the Nth element whose title, description or identifier is TEXT
ui menu APP "Menu>Item>Sub"      choose a menu bar item
ui activate APP                  bring APP to the front
ui windows APP                   window titles and frames
```

Only one driver at a time: it uses the real screen, mouse and keyboard.
