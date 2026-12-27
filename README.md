# deskhand

deskhand lets an AI agent work a Mac the way a person does. It can:
- see an app's buttons and fields, and take screenshots
- click, drag and scroll
- press keys and type text
- choose menu items, the menu bar's status items and the Dock
- launch apps and arrange windows

It is one small, signed binary with no dependencies and no AI inside. It runs on macOS 13 or later, as a CLI and as an
MCP server, and ships with an agent skill that teaches its loop: look, act on elements, then wait for the result.

```
$ deskhand see TextEdit
[w0/0/0~85e4] AXTextArea "First Text View" @218,183 586x382
[w0/1/0/0~a028] AXCheckBox/AXSegment "bold" @226,124 21x20
…
$ deskhand set-value TextEdit w0/0/0~85e4 "Hello"
$ deskhand menu TextEdit "File>Save…"
$ deskhand wait TextEdit "Save" --role AXButton
[w0/9/0/11~7295] AXButton title="Save" id="OKButton" @605,391 81x26
```

## Install

**Claude Code** installs the skill, the MCP server, and `deskhand` on the Bash tool's PATH:

```sh
claude plugin marketplace add kleash/deskhand
claude plugin install deskhand@deskhand
```

**Gemini CLI** installs the skill and the MCP server:

```sh
gemini extensions install https://github.com/kleash/deskhand
```

**Anything else** (another MCP client or scripts): download `deskhand-<version>.zip` from
[Releases](https://github.com/kleash/deskhand/releases) and unzip it. It contains a signed, notarized `Deskhand.app`
and `bin/deskhand`. Point your MCP client at `bin/deskhand` with the argument `mcp`.

### Permissions (once per Mac)

Run `deskhand permissions` to see what is missing; `deskhand permissions --request` brings up the system prompts.
- **Accessibility** (called *Device Control and Data Access* on macOS 27): needed by the app that runs deskhand, such
  as Terminal, iTerm, VS Code or the agent's own app.
- **Screen Recording**: needed only by **Deskhand**. macOS 15 and later also ask now and then whether "Deskhand" may
  "bypass the system private window picker". When the host already has permission, `flow` can
  capture directly with ScreenCaptureKit. Otherwise it uses the bundled app.

### Screen privacy

Deskhand processes images and OCR locally. An MCP client receives the requested text and screenshots and may
send them to its model provider. Use a dedicated window and choose `ocr:X,Y,W,H` to return only the text from
a region. Keep saved screenshots in a private directory. Background mode controls where input goes. It does
not restrict what the client can read.

## Keep using your Mac while the agent works

Start the MCP server with `deskhand mcp --background`. In an MCP client, change the server's arguments to
`["mcp", "--background"]` and restart it. For the CLI or a plugin that launches its own MCP server, set
`DESKHAND_BACKGROUND=1` in the environment that starts it. This mode applies to every command, including batch steps.

Leave the agent's window open on the current Space. You can cover it with another app and keep moving your mouse
and typing. Deskhand sends mouse events directly to the target window and keys to the target process. Your activity
doesn't pause commands. Use separate apps so you and the agent don't change the same selection or text field.

For individual commands, use `--background` (MCP `background: true`). For example, with a document open in TextEdit,
choose one of these actions after inspecting the window.

```sh
deskhand see TextEdit
deskhand scroll -5 --app TextEdit --background
deskhand click --app TextEdit --background --query "First Text View"
deskhand type --app TextEdit --background "Hello"
```

- Prefer `press APP --background` for buttons and `set-value` for fields. A background press requires AXPress.
- `click`, `move`, `scroll` and `drag` accept `--app APP --background` with elements or global screen points.
  Use `shot --app APP` to see the window and add the printed origin to image coordinates. Both ends of a drag
  must be inside the app's main window. A scroll without a point targets its center.
- A successful event post means the event was sent. Some apps ignore background input, especially hover,
  shortcuts and drags, or bring themselves forward. Verify the result with `see`, `find` or `shot --app`.
  Deskhand never retries a background event through the shared mouse or keyboard.
- Enforced background mode rejects untargeted input, paste, clipboard changes, menu selection, Dock and status
  item clicks, app and window changes, AXRaise and permission requests. Without this mode or an individual flag,
  foreground commands still use the shared desktop.

## Run a sequence in one background window

Use `flow` for iPhone Mirroring or another window without accessible controls. It runs a sequence in a single
call, keeps the same window targeted, and uses local pixels throughout. Start with a read-only capture.

```sh
deskhand flow "iPhone Mirroring" --phone shot:window.png ocr
```

The equivalent MCP tool is `flow` with `{"app":"iPhone Mirroring","phone":true,"steps":["shot:window.png","ocr"]}`.
An `ocr` immediately after a shot reads the same frame. The optional `--phone` mode removes a 38 pt title strip
and scales the portrait content to 624×1304. It rejects other apps and unexpected aspect ratios. Without that
option the grid covers the full window at one pixel per point. Use the top left of the returned image as (0,0).

For example, in a test app with a Start button, `deskhand flow "Example" text:Start 'wait:Round 1' shot:next.png`
taps the unique label, waits for the result and returns a screenshot. A flow accepts 1–20 steps.

| Step | Behavior |
|---|---|
| `shot:FILE`, `ocr`, `ocr:X,Y,W,H` | Write a PNG, read the frame or read just a rectangle. Text boxes always use the full flow grid. |
| `tap:X,Y`, `drag:X1,Y1,X2,Y2`, `scroll:DY[,X,Y]` | Act inside the window. A scroll defaults to its center. |
| `down:X,Y`, `move:X,Y`, `up` | Start a hold, glide from the last position while pressed, then release. |
| `text:LABEL` | Tap the center of a single exact OCR line, ignoring case. |
| `image:X,Y,W,H:FILE` | Use an earlier same-size flow PNG. Select a distinctive 10–96 px box, search within ±24 px of its origin and tap the match. Weak or ambiguous matches stop the flow. |
| `track:X,Y,W,H:RRGGBB[,tolerance[,leadMs]]` | Preview a moving color in a search rectangle. Reports its center, velocity and predicted point without tapping. |
| `intercept:X,Y,W,H:RRGGBB[,tolerance[,leadMs]]` | Track again using fresh frames and send one background tap at the predicted point. |
| `wait:TEXT`, `gone:TEXT` | Look for a case-insensitive substring, or require two consecutive nonempty OCR reads without it. Place `wait:TEXT` before a tap to guard it. A timeout skips the tap and all later steps (CLI exit 1). |
| `live`, `sleep:SEC` | Wait for motion, or delay 0–30 seconds. Animations also count as motion. |

Deskhand checks step syntax and reference images before acting. If the window changes geometry, a check fails
or a wait expires, the remaining steps stop. Waits poll for up to 4 seconds by default (`--timeout S`, 0–30).
A fixed sequence has a 60-second budget. Capture and OCR already in progress can take longer, especially on first use.
Use a distinctive result to verify each action. Deskhand never repeats a tap automatically or switches to the shared pointer.

### Live steering

Start `deskhand flow "Example" stdin` once. Send one step per line to that process.
It prints a frame description and `ready` initially, then `ready` after each completed step, including the final `up`. For example,
to steer from (100,200), a controller could send these lines and use the PNG to choose the next direction.

```text
down:100,200
move:150,200
shot:view.png
move:100,150
up
```

For a local controller, use binary pipes. Send `shot\n` for raw pixels. Read the ASCII header
`rgba WIDTH HEIGHT N\n`, exactly N bytes of tightly packed top-to-bottom premultiplied RGBA8,
then `ready\n` immediately after the pixels. A 624×1304 frame uses 3,254,784 bytes.
Read the bytes by count because pixels can contain newline characters. The file form `shot:FILE`
still returns a PNG path. Live moves use at most two drag events to limit latency.

The finger stays down during short sleeps, screenshots, OCR and `live`. Send the next step within 2 seconds
of starting the previous one. This safety limit applies even during a long sleep or a stalled capture.
EOF, Ctrl-C, errors and inactivity release at the last point. Avoid force-killing the process. The OS cannot
run cleanup after SIGKILL. A stray `up` sends nothing. A second `down` or a tap during a hold aborts the flow.

The live session uses CLI stdin. For a predetermined path, pass the steps as ordinary CLI arguments or as
an MCP `flow` steps array. Each fixed flow releases on completion. Holds never carry into another call.

### Moving targets

Choose a rectangle from a recent flow shot that excludes other controls. For example, this previews a moving
blue object in part of a test window. It sends no input.

```sh
deskhand flow "Example" track:20,40,400,300:0080FF,40
```

When a tap is intended and the preview matches, replace `track` with `intercept` and follow with a result check.
Deskhand samples 3–5 frames and looks for one consistent path. It ignores static controls and small specks.
Choose a distinctive color with at least 96 nearby matching pixels. Tolerance is the allowed difference per RGB
channel (0–96, default 45). Timing accounts for estimated frame age and tap delivery. Extra lead (0–200 ms,
default 0) can compensate for measured mirroring lag. Slow captures, an unclear path or a target leaving the
rectangle can prevent a tap. Color alone cannot identify a specific object. Sudden turns or camera motion can
produce a miss, so keep unrelated and consequential controls outside the rectangle.

## Commands

`deskhand help` lists them all and `deskhand help CMD` shows one command's parameters. The MCP tools have the same
names and parameters.

| | |
|---|---|
| Look | `see`, `dialogs`, `shot`, `ocr`, `find [--full]`, `tree`, `displays`, `window list`, `app list`, `menu --list`, `menubar list`, `dock list` |
| Act on elements | `press`, `click --on/--query`, `set-value`, `action`, `menu`, `menubar click`, `dock click` |
| Input | `click X Y` (right, double, triple, `--modifiers`, `--text` by OCR), `drag`/`scroll`/`move` by coordinates or `--app` element, `key`, `type`, `paste`, `clipboard` |
| Apps and windows | `app launch/quit/activate/hide`, `window focus/move/resize/maximize/minimize/close` |
| Wait | `wait APP QUERY [--gone] [--timeout S]` |
| Background sequence | `flow APP [--phone] STEP...` |
| Several at once (MCP) | `batch`: steps in CLI words, run in order, stopping at the first failure or system prompt |

How it behaves:
- **Coordinates** outside `flow` are global screen points with a top-left origin. Screenshots are scaled so that one image pixel is
  one point, and they reach current Claude models (4.7 and later) unscaled when they fit (2,576 px, about 3.7 MP), so a pixel is
  still a point; larger ones are scaled and say by how much.
- **`ocr`** reads text with Apple's Vision from windows that have no elements (remote desktops, games, canvases), with
  each line's box in points; **`find --full`** prints whole values, such as a document's text.
- **Element IDs** like `w0/3/1~a3f9` are paths into the window's accessibility tree, plus a fingerprint of the
  element. An ID whose element has changed is refused instead of clicking whatever moved into its place.
- **One agent session at a time** can issue actions. The driver lease coordinates deskhand sessions. It does not monitor your input.
- **Chrome and Electron apps** (VS Code, Slack, Claude) expose their page content as elements too: deskhand asks them
  to build that tree when it addresses them by name.

## Unattended use

- **Popups**: `deskhand dialogs` lists every dialog on screen with its text and buttons, including system prompts owned
  by other processes; `see` and a timed-out `wait` mention them. The skill tells the agent which ones it may answer.
- **Keep the Mac awake and unlocked**: deskhand can't act on or unlock a locked screen (`deskhand permissions` reports
  it). `caffeinate -d` keeps the display awake; screen-lock settings are the owner's choice.
- **Password and Touch ID prompts** can't be answered by deskhand; someone has to be there.

## Compared with Peekaboo

[Peekaboo](https://github.com/openclaw/Peekaboo) does more: built-in AI agents, Spaces and video
capture. deskhand is the small alternative:
- a small Swift codebase with a single command table for the CLI and MCP
- no AI, no network, no runtime dependencies
- runs on macOS 13+ instead of 15+
- installs in one command into Claude Code and Gemini CLI

## Build from source

```sh
./build.sh            # bin/Deskhand.app (universal) and bin/deskhand; signs with your Developer ID if you have one
bin/deskhand selftest
```

Signing with a stable identity matters: the Screen Recording grant follows the signature, so an ad-hoc build asks for
it again after every rebuild. Releases come from `scripts/release.sh`, which signs, notarizes and packs both install
archives.

It started as the GUI test driver of [AirSCP](https://github.com/kleash/airscp).

## License

Apache-2.0
