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
  "bypass the system private window picker": answer **Allow**. Screenshots are taken by the small `Deskhand.app` that ships with
  the binary, so your terminal never needs Screen Recording.

## Commands

`deskhand help` lists them all and `deskhand help CMD` shows one command's parameters. The MCP tools have the same
names and parameters.

| | |
|---|---|
| Look | `see`, `shot`, `find`, `tree`, `displays`, `window list`, `app list`, `menu --list`, `menubar list`, `dock list` |
| Act on elements | `press`, `click --on/--query`, `set-value`, `action`, `menu`, `menubar click`, `dock click` |
| Input | `click X Y`, `drag`, `scroll`, `move`, `key`, `type`, `paste`, `clipboard` |
| Apps and windows | `app launch/quit/activate/hide`, `window focus/move/resize/maximize/minimize/close` |
| Wait | `wait APP QUERY [--gone] [--timeout S]` |

How it behaves:
- **Coordinates** are global screen points with a top-left origin. Screenshots are scaled so that one image pixel is
  one point.
- **Element IDs** like `w0/3/1~a3f9` are paths into the window's accessibility tree, plus a fingerprint of the
  element. An ID whose element has changed is refused instead of clicking whatever moved into its place.
- **Only one driver at a time**, because it uses the real screen, mouse and keyboard.

## Compared with Peekaboo

[Peekaboo](https://github.com/openclaw/Peekaboo) does more: built-in AI agents, background input, Spaces and video
capture. deskhand is the small alternative:
- about 1,400 lines of Swift you can read in an afternoon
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
