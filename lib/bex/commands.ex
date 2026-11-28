defmodule Bex.Commands do
  @moduledoc """
  ircII/BitchX slash-command router.

  Cleanly decoupled from the TUI: takes raw input lines, parses `/command args`
  (or sends plain text to the active window's transport target), expands aliases
  and `$` expandos, and dispatches through `Bex.Transport`, `Bex.Windows`, and
  `Bex.Store`.
  """

  alias Bex.Format
  alias Bex.Store
  alias Bex.Transport
  alias Bex.Transport.ACP
  alias Bex.Transport.IRC
  alias Bex.Transport.Loopback
  alias Bex.Windows

  @known_commands ~w(
    server acp cancel disconnect join part msg notice query me say nick topic names who raw quote
    window win wc lastlog clear fset theme on hooks off alias set echo load demo stats servers
    version help quit j leave w exit connect
  )

  # ircII/bxi short forms.
  @cmd_aliases %{"j" => "join", "leave" => "part", "w" => "window", "exit" => "quit", "connect" => "server"}

  def known_commands, do: @known_commands

  @spec execute_input(String.t()) :: :ok | :quit
  def execute_input(line) when is_binary(line) do
    trimmed = String.trim(line)

    cond do
      trimmed == "" ->
        :ok

      String.starts_with?(trimmed, "//") ->
        send_to_active(String.slice(trimmed, 1..-1//1))

      String.starts_with?(trimmed, "/") ->
        execute_slash(String.slice(trimmed, 1..-1//1))

      true ->
        send_to_active(trimmed)
    end
  end

  @spec execute_script_line(String.t()) :: :ok | :quit
  def execute_script_line(line) when is_binary(line) do
    trimmed = String.trim(line)

    cond do
      trimmed == "" or String.starts_with?(trimmed, "#") -> :ok
      String.starts_with?(trimmed, "/") -> execute_slash(String.slice(trimmed, 1..-1//1))
      true -> execute_slash(trimmed)
    end
  end

  defp send_to_active(text) do
    win = Windows.active_window()

    if win.target do
      case Transport.dispatch(win.transport_id, :send_msg, [win.target, text]) do
        :ok -> :ok
        {:error, reason} -> sys_err("Send failed on #{win.transport_id}: #{inspect(reason)}")
      end
    else
      sys_msg("No channel/target in window #{win.refnum}. Use /join #channel or switch windows (Alt+1..9, Ctrl+X).")
    end
  end

  defp execute_slash(raw) do
    {cmd, rest} =
      case String.split(raw, ~r/\s+/, parts: 2) do
        [c, r] -> {String.downcase(c), String.trim(r)}
        [c] -> {String.downcase(c), ""}
      end

    case Store.get_alias(cmd) do
      {:ok, body} ->
        args = if rest == "", do: [], else: String.split(rest, ~r/\s+/)
        expanded = Format.expand(body, args, active_ctx())

        expanded
        |> String.split(";", trim: true)
        |> Enum.each(&execute_script_line/1)

        :ok

      :error ->
        dispatch_cmd(Map.get(@cmd_aliases, cmd, cmd), rest)
    end
  end

  # --- Built-in Commands ---

  defp dispatch_cmd("quit", reason) do
    msg = if reason == "", do: "Bex #{version()} (Elixir/ExRatatui)", else: reason

    for {id, _mod, _pid} <- Transport.list() do
      Transport.stop(id, msg)
    end

    :quit
  end

  defp dispatch_cmd("help", _rest) do
    lines = [
      "%B%K11Bex #{version()}%K%B — Modular Elixir/OTP + ExRatatui BitchX Cockpit",
      "  %K09/server host [+port|port] [nick]%K Connect IRC (default +6697 TLS; /set SASL_USER SASL_PASS TLS_VERIFY)",
      "  %K09/acp [command...]%K            Start an ACP agent (default $BEX_ACP, else js --acp)",
      "  %K09/cancel%K                       Stop the agent's turn in this window",
      "  %K09/disconnect [id]%K              Disconnect active or named transport",
      "  %K09/servers%K                      List active transports",
      "  %K09/join #chan%K (/j) | %K09/part [msg]%K (/leave)  Join or leave channel",
      "  %K09/msg target text%K | %K09/notice target text%K | %K09/me text%K",
      "  %K09/query nick%K                   Open a window for nick",
      "  %K09/say text%K                     Send text to the window even if it starts with /",
      "  %K09/nick newnick%K | %K09/topic [t]%K  Change nick or topic",
      "  %K09/who%K | %K09/names%K | %K09/raw ...%K  Inspect members or send raw IRC (/quote; unknown /CMD goes raw on IRC)",
      "  %K09/window new|kill|split|unsplit|next|prev|clear|<n>%K (/w)  Manage windows; %K09/wc%K closes",
      "  %K09/lastlog [text]%K               Replay this window's lines containing text",
      "  %K09/clear%K                        Clear this window",
      "  %K09/theme [name]%K                 List or switch 24-bit theme",
      "  %K09/fset [NAME [value]]%K          View/edit FSET & PALETTE_00..98 (%K4*%K%K0*%K%K12*%K)",
      "  %K09/on [serial] [^]event \"glob\" { cmd }%K  Hook an event (^ hides default; public msg join ... any)",
      "  %K09/hooks%K | %K09/off id%K               List hooks | remove one",
      "  %K09/alias name { cmd }%K           Define slash alias with $0/$1-/$*",
      "  %K09/demo [n] [fast|insane] | stop%K  Flood the local bus with n BEAM agents",
      "  %K09/stats%K | %K09/version%K            Frames/lines/memory | versions",
      "  %K14Keys:%K Alt+1..0 jump win | Ctrl+N/P/X next/prev | PgUp/PgDn scroll | Tab complete (again cycles) | Ctrl+V paste image | Ctrl+C clear line, quit when empty",
      "  %K14Edit:%K Ctrl+A/E/B/F/D/K/U/W/Y | Alt+B/F/D/Backspace | Ctrl+Left/Right word"
    ]

    Enum.each(lines, &Windows.append_active/1)
    :ok
  end

  defp dispatch_cmd("echo", text) do
    expanded = Format.expand(text, [], active_ctx())
    Windows.append_active(expanded)
    :ok
  end

  defp dispatch_cmd("servers", _rest) do
    list = Transport.list()

    if list == [] do
      sys_msg("No active transports.")
    else
      for {id, mod, pid} <- list do
        info = mod.info(pid)
        sys_msg("[#{id}] #{info.protocol} #{info.host}:#{info.port} nick=#{info.nick} connected=#{info.connected?}")
      end
    end

    :ok
  end

  defp dispatch_cmd("server", "") do
    sys_msg("Usage: /server <host> [[+]port] [nick]  (default +6697 TLS; /set SASL_USER, SASL_PASS, TLS_VERIFY off)")
  end

  defp dispatch_cmd("server", rest) do
    parts = String.split(rest, ~r/\s+/, trim: true)
    host = Enum.at(parts, 0)
    port_arg = Enum.at(parts, 1)
    nick = Enum.at(parts, 2) || Store.get_var("NICK", "sERFR97")

    {port, tls?} =
      case port_arg do
        nil ->
          {6697, true}

        "+" <> p ->
          case Integer.parse(p) do
            {n, ""} -> {n, true}
            _ -> {6697, true}
          end

        p ->
          case Integer.parse(p) do
            {n, ""} -> {n, n == 6697}
            _ -> {6667, false}
          end
      end

    id = host

    case Transport.lookup(id) do
      {:ok, _} ->
        Transport.stop(id, "Reconnecting")

      :error ->
        :ok
    end

    sasl =
      case {Store.get_var("SASL_USER", ""), Store.get_var("SASL_PASS", "")} do
        {u, p} when u != "" and p != "" -> {u, p}
        _ -> nil
      end

    tls_verify = Store.get_var("TLS_VERIFY", "on") not in ["off", "0", "false"]

    case Transport.start_transport(IRC, id: id, host: host, port: port, tls?: tls?, nick: nick, sasl: sasl, tls_verify: tls_verify) do
      {:ok, _pid} ->
        ref = Windows.new_window(transport_id: id, target: nil, name: id)
        sys_msg("Opened window #{ref} for IRC transport #{id} (#{host}:#{port}#{if tls?, do: " TLS", else: ""})")

      {:error, reason} ->
        sys_err("Failed to start IRC transport #{id}: #{inspect(reason)}")
    end

    :ok
  end

  defp dispatch_cmd("acp", rest) do
    cmdline = if rest == "", do: System.get_env("BEX_ACP", "js --acp"), else: rest

    case OptionParser.split(cmdline) do
      [exe | _] = argv ->
        id = unique_transport_id(Path.basename(exe))

        case Transport.start_transport(ACP, id: id, argv: argv, nick: Store.get_var("NICK", System.get_env("USER", "you"))) do
          {:ok, _pid} -> :ok
          {:error, reason} -> sys_err("Failed to start ACP agent #{id}: #{inspect(reason)}")
        end

      [] ->
        sys_msg("Usage: /acp [command...]  (e.g. /acp js --acp)")
    end
  end

  defp dispatch_cmd("cancel", _rest) do
    win = Windows.active_window()

    case Transport.lookup(win.transport_id) do
      {:ok, {ACP, pid}} when is_binary(win.target) -> ACP.cancel(pid, win.target)
      _ -> sys_err("/cancel works in an ACP agent's channel window.")
    end
  end

  defp dispatch_cmd("disconnect", rest) do
    win = Windows.active_window()
    id = if rest == "", do: win.transport_id, else: rest

    case Transport.stop(id, "Disconnected by user") do
      :ok -> sys_msg("Disconnected transport #{id}")
      {:error, reason} -> sys_err("Disconnect failed: #{inspect(reason)}")
    end

    :ok
  end

  defp dispatch_cmd("join", "") do
    sys_msg("Usage: /join <#channel>")
  end

  defp dispatch_cmd("join", rest) do
    win = Windows.active_window()
    chan = rest |> String.split(~r/\s+/) |> List.first()
    chan = if String.starts_with?(chan, "#"), do: chan, else: "#" <> chan

    case Transport.dispatch(win.transport_id, :join, [chan]) do
      :ok ->
        Windows.ensure_target(win.transport_id, chan, focus?: true)
        :ok

      {:error, reason} ->
        sys_err("JOIN failed: #{inspect(reason)}")
    end
  end

  defp dispatch_cmd("part", rest) do
    win = Windows.active_window()

    {chan, reason} =
      cond do
        String.starts_with?(rest, "#") ->
          case String.split(rest, ~r/\s+/, parts: 2) do
            [c, r] -> {c, r}
            [c] -> {c, ""}
          end

        true ->
          {win.target, rest}
      end

    if chan do
      Transport.dispatch(win.transport_id, :part, [chan, reason])
      :ok
    else
      sys_msg("No channel to part.")
    end
  end

  defp dispatch_cmd("msg", rest) do
    case String.split(rest, ~r/\s+/, parts: 2) do
      [target, text] ->
        win = Windows.active_window()
        Transport.dispatch(win.transport_id, :send_msg, [target, text])
        :ok

      _ ->
        sys_msg("Usage: /msg <target> <text>")
    end
  end

  defp dispatch_cmd("me", "") do
    sys_msg("Usage: /me <action>")
  end

  defp dispatch_cmd("say", ""), do: sys_msg("Usage: /say <text>")
  defp dispatch_cmd("say", text), do: send_to_active(text)

  defp dispatch_cmd("notice", rest) do
    win = Windows.active_window()

    with [target, text] <- String.split(rest, ~r/\s+/, parts: 2),
         {:ok, {mod, _pid}} <- Transport.lookup(win.transport_id) do
      if function_exported?(mod, :send_notice, 3) do
        Transport.dispatch(win.transport_id, :send_notice, [target, text])
        :ok
      else
        sys_err("/notice needs an IRC window.")
      end
    else
      :error -> sys_err("No transport in this window.")
      _ -> sys_msg("Usage: /notice <target> <text>")
    end
  end

  defp dispatch_cmd("query", ""), do: sys_msg("Usage: /query <nick>")

  defp dispatch_cmd("query", rest) do
    win = Windows.active_window()
    nick = rest |> String.split(~r/\s+/) |> List.first()
    Windows.ensure_target(win.transport_id, nick, focus?: true)
    :ok
  end

  defp dispatch_cmd("wc", _rest), do: handle_window_cmd("kill")
  defp dispatch_cmd("clear", _rest), do: handle_window_cmd("clear")

  defp dispatch_cmd("lastlog", text) do
    hits = Windows.lastlog(text, 500)
    sys_msg("lastlog #{inspect(text)}: #{length(hits)} lines")
    Enum.each(hits, &Windows.append_active/1)
    :ok
  end

  defp dispatch_cmd("stats", _rest) do
    s = Store.stats()
    mem = div(:erlang.memory(:total), 1_048_576)

    agents =
      case Transport.lookup("bus") do
        {:ok, {mod, pid}} -> Map.get(mod.info(pid), :demo_agents, 0)
        :error -> 0
      end

    sys_msg(
      "frames #{s.frames}  lines #{s.lines}  windows #{length(Windows.list_windows())}  transports #{length(Transport.list())}  " <>
        "demo agents #{agents}  processes #{:erlang.system_info(:process_count)}  #{mem} MiB"
    )
  end

  defp dispatch_cmd("version", _rest) do
    sys_msg("bex #{version()} on Elixir #{System.version()} / OTP #{:erlang.system_info(:otp_release)}")
  end

  defp dispatch_cmd("me", text) do
    win = Windows.active_window()

    if win.target do
      Transport.dispatch(win.transport_id, :send_action, [win.target, text])
      :ok
    else
      sys_msg("No active channel/target for /me.")
    end
  end

  defp dispatch_cmd("nick", "") do
    win = Windows.active_window()

    case Transport.lookup(win.transport_id) do
      {:ok, {mod, pid}} -> sys_msg("Current nick on #{win.transport_id}: #{mod.info(pid).nick}")
      :error -> sys_msg("No transport.")
    end
  end

  defp dispatch_cmd("nick", new_nick) do
    win = Windows.active_window()
    Store.set_var("NICK", new_nick)
    Transport.dispatch(win.transport_id, :set_nick, [new_nick])
    :ok
  end

  defp dispatch_cmd("topic", rest) do
    win = Windows.active_window()

    if win.target do
      if rest == "" do
        sys_msg("Topic for #{win.target}: #{win.topic}")
      else
        Transport.dispatch(win.transport_id, :set_topic, [win.target, rest])
        :ok
      end
    else
      sys_msg("No active channel for /topic.")
    end
  end

  defp dispatch_cmd(cmd, _rest) when cmd in ["who", "names"] do
    win = Windows.active_window()

    if win.target do
      sys_msg("Users in #{win.target} (#{length(win.nicks)}): #{Enum.join(win.nicks, " ")}")
    else
      sys_msg("Window #{win.refnum} (#{win.name}) has no channel target.")
    end
  end

  defp dispatch_cmd(cmd, rest) when cmd in ["raw", "quote"] do
    if rest == "" do
      sys_msg("Usage: /raw <IRC command>")
    else
      win = Windows.active_window()
      Transport.dispatch(win.transport_id, :raw, [rest])
      :ok
    end
  end

  defp dispatch_cmd(cmd, rest) when cmd in ["window", "win"] do
    handle_window_cmd(rest)
  end

  defp dispatch_cmd("theme", "") do
    cur = Store.get_var("THEME", "bx")
    sys_msg("Active theme: %B%K11#{cur}%K%B — available: #{Enum.join(Store.available_themes(), ", ")}")
  end

  defp dispatch_cmd("theme", name) do
    case Store.load_theme(name) do
      :ok -> sys_msg("Switched theme to %B%K11#{String.downcase(name)}%K%B")
      {:error, msg} -> sys_err(msg)
    end
  end

  defp dispatch_cmd("fset", "") do
    Store.list_fsets()
    |> Enum.reject(fn {k, _} -> String.starts_with?(k, "PALETTE_") end)
    |> Enum.each(fn {k, v} ->
      Windows.append_active("%K11#{k}%K = #{v}")
    end)

    :ok
  end

  defp dispatch_cmd("fset", rest) do
    case String.split(rest, ~r/\s+/, parts: 2) do
      [name, val] ->
        Store.put_fset(name, val)
        if Process.whereis(Bex.Windows), do: Bex.Windows.invalidate_styles()
        Bex.Bus.notify_ui(:theme_changed)
        sys_msg("FSET %K11#{String.upcase(name)}%K => #{val}")

      [name] ->
        val = Store.get_fset(name, "(unset)")
        sys_msg("FSET %K11#{String.upcase(name)}%K = #{val}")
    end
  end

  defp dispatch_cmd("set", "") do
    for {k, v} <- Store.list_vars() do
      sys_msg("#{k} = #{v}")
    end

    :ok
  end

  defp dispatch_cmd("set", rest) do
    case String.split(rest, ~r/\s+/, parts: 2) do
      [k, v] ->
        Store.set_var(k, v)
        sys_msg("SET #{String.upcase(k)} = #{v}")

      [k] ->
        sys_msg("SET #{String.upcase(k)} = #{Store.get_var(k, "(unset)")}")
    end
  end

  defp dispatch_cmd("alias", "") do
    for {k, v} <- Store.list_aliases() do
      sys_msg("ALIAS /#{k} => #{v}")
    end

    :ok
  end

  defp dispatch_cmd("alias", rest) do
    case Regex.run(~r/^(\S+)\s+\{(.*)\}\s*$/s, rest) do
      [_, name, body] ->
        Store.put_alias(name, String.trim(body))
        sys_msg("Registered alias /#{String.downcase(name)}")

      _ ->
        case String.split(rest, ~r/\s+/, parts: 2) do
          [name, body] ->
            Store.put_alias(name, body)
            sys_msg("Registered alias /#{String.downcase(name)}")

          _ ->
            sys_msg("Usage: /alias <name> { <commands> }")
        end
    end
  end

  defp dispatch_cmd("on", ""), do: dispatch_cmd("hooks", "")

  defp dispatch_cmd("hooks", _rest) do
    hooks = Store.list_hooks()

    if hooks == [] do
      sys_msg("No /ON hooks registered. Example: /on ^public \"*ping*\" { echo %K09PONG!%K $* }")
    else
      for h <- hooks do
        prefix = if h.suppress?, do: "^", else: ""
        serial = if h.serial != 0, do: "#{h.serial} ", else: ""
        body = if h.fun, do: "<fun>", else: h.body
        sys_msg("##{h.id} ON #{serial}#{prefix}#{h.type} \"#{h.pattern || "*"}\" { #{Format.escape(body || "")} }")
      end
    end

    :ok
  end

  defp dispatch_cmd("off", rest) do
    case Integer.parse(String.trim_leading(rest, "#")) do
      {id, ""} ->
        case Store.delete_hook(id) do
          :ok -> sys_msg("Removed hook ##{id}")
          {:error, :not_found} -> sys_err("No hook ##{id} (/hooks lists them)")
        end

      _ ->
        sys_msg("Usage: /off <id>  (/hooks lists ids)")
    end
  end

  defp dispatch_cmd("on", rest) do
    cond do
      String.starts_with?(rest, "-") ->
        event_name = rest |> String.slice(1..-1//1) |> String.trim() |> String.downcase()
        count = Store.delete_hooks(normalize_event_type(event_name), :all)
        sys_msg("Removed #{count} hook(s) for #{event_name}")

      true ->
        # Body is `{ cmds }` or a bare `/command` (bxi style); empty body with ^ just hides the default.
        case Regex.run(~r/^(?:#?(-?\d+)\s+)?(\^?)([A-Za-z_]+)\s+"([^"]*)"\s*(.*)$/s, rest) do
          [_, serial, sup, ev_name, pat, body] ->
            body = body |> String.trim() |> then(&Regex.replace(~r/^\{(.*)\}$/s, &1, "\\1")) |> String.trim()

            case normalize_event_type(ev_name) do
              nil ->
                sys_err("Unknown event #{ev_name}. Events: #{Enum.join(Bex.Hooks.types(), " ")}")

              et ->
                serial = if serial == "", do: 0, else: String.to_integer(serial)
                id = Store.put_hook(et, pat, sup == "^", String.trim(body), serial: serial)
                sys_msg("Registered hook ##{id}: ON #{sup}#{et} \"#{pat}\"")
            end

          _ ->
            sys_msg("Usage: /on [serial] [^]event \"pattern\" [{ commands } | /command]  |  /on -event  |  /off id")
        end
    end
  end

  defp dispatch_cmd("load", "") do
    sys_msg("Usage: /load <path/to/script.bex>")
  end

  defp dispatch_cmd("load", path) do
    expanded_path = Path.expand(path)

    case File.read(expanded_path) do
      {:ok, content} ->
        content
        |> String.split("\n")
        |> Enum.each(&execute_script_line/1)

        sys_msg("Loaded #{expanded_path}")

      {:error, reason} ->
        sys_err("Could not load #{expanded_path}: #{inspect(reason)}")
    end
  end

  defp dispatch_cmd("demo", rest) do
    case Transport.lookup("bus") do
      {:ok, {Loopback, pid}} ->
        case String.split(rest, ~r/\s+/, trim: true) do
          ["stop"] ->
            Loopback.stop_demo(pid)
            :ok

          args ->
            # `/demo`, `/demo 50 fast`, and the older `/demo start [n]` all work.
            args = if List.first(args) == "start", do: tl(args), else: args

            case args do
              [] ->
                Loopback.start_demo(pid, 20, :normal)
                :ok

              [n_str | speed] ->
                case Integer.parse(n_str) do
                  {n, ""} when n in 1..500 ->
                    Loopback.start_demo(pid, n, demo_speed(speed))
                    :ok

                  _ ->
                    sys_msg("Usage: /demo [1-500] [fast|insane] | /demo stop")
                end
            end
        end

      _ ->
        sys_err("Local bus transport not running.")
    end
  end

  # Unknown command on an IRC window goes to the server raw, as in ircII.
  defp dispatch_cmd(unknown, rest) do
    win = Windows.active_window()

    case Transport.lookup(win.transport_id) do
      {:ok, {IRC, _pid}} ->
        Transport.dispatch(win.transport_id, :raw, [String.upcase(unknown) <> if(rest == "", do: "", else: " " <> rest)])
        :ok

      _ ->
        sys_err("Unknown command /#{unknown}. Type /help for commands.")
    end
  end

  defp demo_speed(["fast" | _]), do: :fast
  defp demo_speed(["insane" | _]), do: :insane
  defp demo_speed(_), do: :normal

  defp version, do: :bex |> Application.spec(:vsn) |> to_string()

  # --- Window Subcommands ---

  defp handle_window_cmd("") do
    for w <- Windows.list_windows() do
      act = if w.activity != :none, do: " [ACT]", else: ""
      sys_msg("Win #{w.refnum}: name=#{w.name} server=#{w.transport_id} target=#{w.target || "-"} lines=#{w.lines}#{act}")
    end

    :ok
  end

  defp handle_window_cmd(rest) do
    case String.split(rest, ~r/\s+/, parts: 2) do
      ["new"] ->
        ref = Windows.new_window()
        sys_msg("Created window #{ref}")

      ["new", name] ->
        ref = Windows.new_window(name: name)
        sys_msg("Created window #{ref} (#{name})")

      ["kill"] ->
        case Windows.kill_window() do
          :ok -> :ok
          {:error, r} -> sys_err("Window kill: #{inspect(r)}")
        end

      ["next"] ->
        Windows.next_window()
        :ok

      ["prev"] ->
        Windows.prev_window()
        :ok

      ["split"] ->
        case Windows.toggle_split() do
          {:ok, nil} -> sys_msg("Closed split pane")
          {:ok, ref} -> sys_msg("Split view with window #{ref}")
          {:error, r} -> sys_err("Split: #{inspect(r)}")
        end

      ["split", num_str] ->
        with {n, ""} <- Integer.parse(num_str),
             {:ok, ref} <- Windows.toggle_split(n) do
          sys_msg("Split view with window #{ref}")
        else
          _ -> sys_err("Invalid window refnum for split: #{num_str}")
        end

      ["unsplit"] ->
        Windows.unsplit()
        :ok

      ["clear"] ->
        Windows.clear_active()
        :ok

      ["name", name] ->
        Windows.rename_active(name)
        :ok

      ["refnum", num_str] ->
        switch_refnum_str(num_str)

      [num_str] ->
        switch_refnum_str(num_str)

      _ ->
        sys_msg("Usage: /window new|kill|next|prev|split [n]|unsplit|clear|name <n>|<refnum>")
    end
  end

  defp switch_refnum_str(str) do
    case Integer.parse(str) do
      {n, ""} ->
        case Windows.switch_to(n) do
          :ok -> :ok
          {:error, _} -> sys_err("No window #{n}")
        end

      _ ->
        sys_err("Unknown /window subcommand: #{str}")
    end
  end

  defp unique_transport_id(base) do
    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(fn
      1 -> base
      n -> "#{base}#{n}"
    end)
    |> Enum.find(&(Transport.lookup(&1) == :error))
  end

  defp normalize_event_type(name) do
    name = String.downcase(name)
    known = Enum.find(Bex.Hooks.types(), &(Atom.to_string(&1) == name))

    cond do
      name == "all" -> :any
      known -> known
      true -> nil
    end
  end

  defp active_ctx do
    win = Windows.active_window()

    nick =
      case Transport.lookup(win.transport_id) do
        {:ok, {mod, pid}} -> mod.info(pid).nick
        :error -> Store.get_var("NICK", "sERFR97")
      end

    %{
      "C" => win.target || "",
      "N" => nick,
      "S" => win.transport_id,
      "T" => win.target || "",
      "W" => Integer.to_string(win.refnum)
    }
  end

  defp sys_msg(text) do
    line = Format.expand(Store.get_fset("SYSTEM"), [text], active_ctx())
    Windows.append_active(line)
    :ok
  end

  defp sys_err(text) do
    line = Format.expand(Store.get_fset("ERROR"), [text], active_ctx())
    Windows.append_active(line)
    :ok
  end
end
