<p align="center"><img src="docs/icon.png" width="128" alt="Kinesin Terminal icon"></p>

<h1 align="center">Kinesin Terminal</h1>

<p align="center">A tiny macOS terminal for people who run many Claude Code sessions at once.<br>
Every conversation comes back after a quit, a crash or a shutdown.</p>

---

## Why

If you keep ten or fifteen Claude Code conversations open, a restart is painful: the tabs come back empty and you
have to find and resume each conversation by hand. Kinesin Terminal remembers which conversation runs in which tab
and brings them all back by itself, in the same folders, with the same names and colours.

It is also small: **about 4 MB**, a few hundred lines of Swift plus one web page, and it **builds in about five
seconds**.

## Features

- **Every conversation comes back.** Quit, crash or shut down: on the next launch each tab reopens in its folder and
  runs `claude --resume <its conversation>`.
- **Never opened twice.** If a conversation is still running anywhere on the Mac (another terminal, another tab),
  it is not resumed again; the tab waits with a **Continue Here** button instead.
- **Shutdown-safe.** It stops recording the moment macOS announces a shutdown, restart or log out, so programs being
  stopped are never mistaken for "you closed them".
- **↺ Revive All** (`⌥⌘R`): continues every saved conversation that is sitting at a shell prompt. Safe to press any
  number of times: tabs that are running, starting, or open elsewhere are skipped.
- **💾 Save Now** (`⌘S`): writes everything at once, with a green confirmation. It also saves by itself on every change.
- **Answers "Trust this folder?"** for your home folder after a resume (Claude asks it every session there), and only
  once the screen shows the arrow on "Yes".
- **Tabs that wrap onto rows** instead of shrinking, `⌘1`–`⌘9`, `⌘⇧←/→`, `⌃Tab`, drag to reorder, double-click to
  rename, right-click for 12 colours.
- **Notes beside every tab** (`⌘⇧N`): text, **pictures** (paste with `⌘V` or drop them) and **voice notes**
  (🎙 Record). Removed items are moved aside, never deleted.
- **Find** (`⌘F`), bigger/smaller text (`⌘+` / `⌘-`), Nerd Font icons for fancy prompts and status lines.

## How it works

```
┌──────────── Kinesin Terminal.app ─────────────┐
│  Swift (app/main.swift)                      │   starts shells (pseudo-terminals), reads and writes them,
│    │  WKWebView message bridge               │   saves state, records voice notes
│    ▼                                         │
│  web/index.html + app.js                     │   tabs, notes, colours; the terminal itself is xterm.js,
│    xterm.js (WebGL on the visible tab only)  │   the same terminal used inside VS Code
└──────────────────────────────────────────────┘
          ▲ reads ~/.claude/tab-sessions.json, written by a Claude Code SessionStart hook
```

- **No local server.** A server that starts shells could be reached by any web page open in your browser. The page
  talks to Swift through WKWebView's message bridge, which only this window can use.
- **Only the visible tab draws.** Hidden tabs just collect their output, so 15 tabs cost little.
- **Saving:** one JSON file, always written as a whole new copy with the previous copy kept next to it.

## Requirements

- macOS 14 or newer
- Xcode Command Line Tools (`xcode-select --install`) for `swiftc`
- [Claude Code](https://claude.com/claude-code)
- Optional: `librsvg` (`brew install librsvg`) to build the app icon

## Install

```sh
git clone https://github.com/mahmutsalman/KinesinTerminal.git
cd KinesinTerminal
./build_app.sh            # builds and installs ~/Applications/Kinesin Terminal.app
```

Then add the session hook, so the app knows which conversation runs in which tab. Copy the script and register it
in `~/.claude/settings.json`:

```sh
mkdir -p ~/.claude/hooks
cp hooks/record-tab-session.sh ~/.claude/hooks/
```

```json
{
  "hooks": {
    "SessionStart": [
      { "hooks": [ { "type": "command", "command": "$HOME/.claude/hooks/record-tab-session.sh" } ] }
    ]
  }
}
```

(If you already have hooks, add the entry to your existing `SessionStart` list.)

### Signing (optional)

By default the app is ad-hoc signed. That works, but macOS may ask for microphone or screen permissions again after
each rebuild. To sign with your own Developer ID, create `build.local.env` (it is git-ignored):

```sh
BUNDLE_ID=com.yourname.kinesinterminal
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)"
```

## Where your data lives

`~/Library/Application Support/Kinesin Terminal/`

| File | What |
|---|---|
| `state.json` (+ `.previous`) | tabs, folders, names, colours, notes, which conversation each tab holds |
| `media/<tab>/` | pictures and voice notes; removed ones go to `media/.removed/` |
| `kinesin-terminal.log` | what it did and why (restores, freezes, revive counts) |

Your conversations themselves stay where Claude Code keeps them (`~/.claude/projects`). The terminal only remembers
which one belongs to which tab.

## Development

- Edit `web/` or `app/main.swift`, run `./build_app.sh`, quit and reopen the app. The old app is moved aside, never
  overwritten while it runs.
- **Test copy** that never touches your real tabs:
  ```sh
  ./build_app.sh --to /tmp/kt
  KINESIN_TERMINAL_DATA=/tmp/kt-data "/tmp/kt/Kinesin Terminal.app/Contents/MacOS/KinesinTerminal"
  ```
  🔴 Give a test copy no real conversations: it resumes whatever its saved state holds.
- Test hooks: `KINESIN_TERMINAL_TEST_IMAGE=<png>` feeds a picture through the paste path;
  `KINESIN_TERMINAL_TEST_REVIVE=<n>` presses Revive All *n* times three seconds after launch.

## Credits

- [xterm.js](https://xtermjs.org) (MIT), bundled in `web/vendor/`
- [Symbols Nerd Font](https://www.nerdfonts.com) (MIT), bundled in `web/vendor/fonts/`

## License

MIT, see [LICENSE](LICENSE).
