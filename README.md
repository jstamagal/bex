# Bex

Modular **Elixir/OTP + `ExRatatui`** BitchX-style terminal cockpit with pluggable transport modules (RFC 1459/2812 IRC, ACP agents, and a built-in concurrent local bus), an ETS-backed 99-colour 24-bit `%K`/`%C` theme & `FSET` format engine, and `/ON` / `^ON` event hooks.

Built from the ground floor with strict one-way module boundaries so future transports (an **IRC agent bus**, or Discord/Telegram/WhatsApp bridges) and a full scripting VM plug in without touching the TUI or window layer.

## Quick Start

```bash
bex                               # local bus
bex irc.libera.chat +6697 mynick  # args become /server
```

`~/.config/bex/bexrc` runs at startup: one command per line, `#` comments. Themes load from `~/.config/bex/themes`, `~/.js/themes`, then the shipped set.

Inside `bex`:
- `/help` — command & keybind reference
- `/theme` — list; `/theme bx|bitchx|paper|porcelain|splash3|claude|crush|github` — live 24-bit theme switching
- `/query nick`, `/notice`, `/say`, `/lastlog word`, `/clear`, `/wc`, `/stats`, `/version`, `/hooks`, `/off n`; unknown `/CMD` goes raw to IRC
- Keys: `Ctrl+N/P` and `Alt+0..9` windows, `Alt+B/F` word moves, `Ctrl+W/K/U` kill + `Ctrl+Y` yank, `Tab` completes nicks and `#chan`, `Ctrl+C` clears the line (quits when empty)
- `/fset BANNER %K4*%K%K0*%K%K12*%K` and `/echo $BANNER freedom` — live 99-colour 24-bit `FSET` formatting
- `/window split` / `/window unsplit` — ircII split panes (`Alt+1..9`, `Ctrl+X`, `Alt+Left/Right`)
- `/demo start 20` / `/demo 40 fast|insane` / `/demo stop` — spawns 20 concurrent BEAM processes flooding `#thedraw` to feel zero-lag typing under multi-agent load
- `/server irc.libera.chat +6697 yournick` and `/join #channel` — connect to any real IRC server or local IRC bus (`+port` enables TLS)
- `/on ^privmsg "*ping*" { echo %K09PONG!%K $* }` — intercept and override events with hooks

## Agents over ACP

`/acp` starts an ACP agent as a child process (default `$BEX_ACP`, else
`js --acp`) and opens a channel named after it, `#js`. That channel is one
ACP session, started in the directory you ran `bex` from.

- Type in the channel to prompt. While a turn runs, more lines queue.
- The agent answers under its own nick, one line at a time. Thoughts print
  dimmed and italic (`┊`). A tool call is one row, `▸ shell uname -a`, and
  its result sits under it, `⎣ Linux yoda …`, at most three rows plus a
  `… N more lines` count; a failed call or nonzero exit shows `⎣ ✗` in red.
  The row formats are the `TOOL_CALL`, `TOOL_OK`, `TOOL_FAIL`, `TOOL_MORE`
  and `THOUGHT` fsets.
- Tool permission requests are allowed automatically and print nothing; an
  agent that offers no allow option is refused with an error line.
- The input bar grows with what you type, up to a third of the screen, and
  scrolls so the cursor line is always visible.
- Paste works like js. A small paste goes in as text (line breaks show as
  `↵`). A paste over `PASTE_COLLAPSE_LINES` lines (10) or
  `PASTE_COLLAPSE_CHARS` characters (1000) shows as `[paste #1 +40 lines]`;
  the agent gets the full text, your own echo keeps the marker. `/set` either
  to 0 for no limit.
- `Ctrl+V`, or pasting while the clipboard holds a picture, reads the
  clipboard image (`wl-paste`, else `xclip`, or `/set PASTE_IMAGE_COMMAND`)
  and inserts `[image #1]`; the agent gets the image itself. Backspace after
  a marker deletes the whole marker. On IRC a paste goes out one message per
  line, markers expanded; images stay as their marker text.
- `/cancel` stops the turn and drops the queue. `/join #other` on the agent's
  window opens a second session, `/part` closes one, `/disconnect` stops the
  agent.
- `/acp some-agent --flag` runs any other ACP agent the same way. Its stderr
  goes to `~/.local/state/bex/acp-<id>.log`.

## Architecture

- `Bex.Bus` — lock-free OTP `Registry` PubSub (`:events`, `:ui`)
- `Bex.Store` — ETS tables (`:bex_palette`, `:bex_fset`, `:bex_hooks`, `:bex_aliases`, `:bex_vars`)
- `Bex.Format` — 99-colour 24-bit `%K`/`%C` + expando compiler straight to `ExRatatui.Text.Line` / `Span`
- `Bex.Transport` — protocol-agnostic `@behaviour` + `DynamicSupervisor` (`Bex.Transport.IRC`, `Bex.Transport.ACP`, `Bex.Transport.Loopback`)
- `Bex.Windows` — ircII multi-window manager (bounded ring scrollback, splits, unread activity flags)
- `Bex.Hooks` & `Bex.Commands` — event-driven hook dispatcher (isolated BEAM tasks) & slash-command router
- `Bex.TUI.App` & `Bex.TUI.Input` — `ExRatatui.App` on `:dirty_io` with custom grapheme-safe BitchX input bar

## Tests

```bash
mix test
```
