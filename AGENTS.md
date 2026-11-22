# AGENTS.md

- Keep strict one-way module boundaries: transports (`Bex.Transport.*`) emit `%Bex.Event{}` onto `Bex.Bus` and never call `Bex.TUI.*` or `Bex.Windows`.
- Keep shared mutable tables (`palette`, `fset`, `hooks`, `aliases`, `vars`) in ETS via `Bex.Store`.
- Never use `ExRatatui.TextInput`; keep all input editing in `Bex.TUI.Input`.
- Run `mix compile --warnings-as-errors && mix test` before committing.
- Git author: `John Stamagal <jstamagal@gmail.com>`.
