# Bex

Modular **Elixir/OTP + `ExRatatui`** BitchX-style terminal cockpit with pluggable transport modules (starting with RFC 1459/2812 IRC + a built-in concurrent local bus), an ETS-backed 99-colour 24-bit `%K`/`%C` theme & `FSET` format engine, and `/ON` / `^ON` event hooks.

Built from the ground floor with strict one-way module boundaries so future transports (**ACP**, an **IRC agent bus**, or Discord/Telegram/WhatsApp bridges) and a full scripting VM plug in without touching the TUI or window layer.

## Quick Start

```bash
bex
```

Inside `bex`:
- `/help` — command & keybind reference
- `/theme bx` | `/theme bitchx` | `/theme paper` | `/theme porcelain` | `/theme splash3` — live 24-bit theme switching
- `/fset BANNER %K4*%K%K0*%K%K12*%K` and `/echo $BANNER freedom` — live 99-colour 24-bit `FSET` formatting
- `/window split` / `/window unsplit` — ircII split panes (`Alt+1..9`, `Ctrl+X`, `Alt+Left/Right`)
- `/demo start 20` / `/demo stop` — spawns 20 concurrent BEAM processes flooding `#thedraw` to feel zero-lag typing under multi-agent load
- `/server irc.libera.chat +6697 yournick` and `/join #channel` — connect to any real IRC server or local IRC bus (`+port` enables TLS)
- `/on ^privmsg "*ping*" { echo %K09PONG!%K $* }` — intercept and override events with hooks

## Architecture

- `Bex.Bus` — lock-free OTP `Registry` PubSub (`:events`, `:ui`)
- `Bex.Store` — ETS tables (`:bex_palette`, `:bex_fset`, `:bex_hooks`, `:bex_aliases`, `:bex_vars`)
- `Bex.Format` — 99-colour 24-bit `%K`/`%C` + expando compiler straight to `ExRatatui.Text.Line` / `Span`
- `Bex.Transport` — protocol-agnostic `@behaviour` + `DynamicSupervisor` (`Bex.Transport.IRC`, `Bex.Transport.Loopback`)
- `Bex.Windows` — ircII multi-window manager (bounded ring scrollback, splits, unread activity flags)
- `Bex.Hooks` & `Bex.Commands` — event-driven hook dispatcher (isolated BEAM tasks) & slash-command router
- `Bex.TUI.App` & `Bex.TUI.Input` — `ExRatatui.App` on `:dirty_io` with custom grapheme-safe BitchX input bar

## Tests

```bash
mix test
```
