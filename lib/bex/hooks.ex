defmodule Bex.Hooks do
  @moduledoc """
  ircII-style `/on` hooks, then default rendering.

  Subscribes to `Bex.Bus` `:events`. Each event runs, in this process and in
  order, through every matching hook (ordered by serial, then creation), then
  through the default render unless a hook stopped it. A silent hook
  (`/on ^public ...`) always stops the default. Elixir callers can hook with
  `Bex.Store.put_hook(type, pattern, false, nil, fun: f)`, where `f` returns
  `{:cont, ev}` (possibly rewritten) or `{:halt, ev}`.

  While a hook's commands run, `:bex_cause` holds the event, so events they
  make carry `causation_id`/`hops`. Events past `@max_hops` are dropped: a
  hook that answers itself cannot loop forever. A hook that raises is
  removed and reported once.
  """

  use GenServer

  alias Bex.Bus
  alias Bex.Commands
  alias Bex.Event
  alias Bex.Format
  alias Bex.Store
  alias Bex.Transport
  alias Bex.Windows

  @max_hops 8
  @types ~w(any public msg privmsg action notice join part quit nick kick topic names mode server numeric raw system error connected disconnected)a

  def types, do: @types

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Events handled since start, and the last second's rate."
  def stats, do: GenServer.call(__MODULE__, :stats)

  @impl true
  def init(_opts) do
    Bus.subscribe(:events)
    Process.send_after(self(), :tick, 1_000)
    {:ok, %{count: 0, last: 0, rate: 0, loop_warned: MapSet.new()}}
  end

  @impl true
  def handle_info({:bex_bus, :events, %Event{} = event}, state) do
    state = %{state | count: state.count + 1}

    if event.hops > @max_hops do
      {:noreply, warn_loop(event, state)}
    else
      dispatch(event)
      {:noreply, state}
    end
  end

  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, 1_000)
    {:noreply, %{state | rate: state.count - state.last, last: state.count}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def handle_call(:stats, _from, state), do: {:reply, Map.take(state, [:count, :rate]), state}

  @doc "Run hooks, then the default render unless halted. Returns the final event."
  @spec dispatch(Event.t()) :: {:cont | :halt, Event.t()}
  def dispatch(%Event{} = event) do
    result = run(event)

    case result do
      {:cont, ev} -> render(ev)
      {:halt, _} -> :ok
    end

    result
  end

  @spec run(Event.t()) :: {:cont | :halt, Event.t()}
  def run(%Event{} = event) do
    if Store.hooks?() do
      Enum.reduce_while(Store.list_hooks(), {:cont, event}, fn hook, {:cont, ev} -> step(hook, ev) end)
    else
      {:cont, event}
    end
  end

  defp step(hook, ev) do
    if matches?(hook, ev) do
      result =
        try do
          act(hook, ev)
        rescue
          e -> broken(hook, Exception.message(e), ev)
        catch
          kind, why -> broken(hook, "#{kind} #{inspect(why)}", ev)
        end

      case result do
        {:halt, ev} -> {:halt, {:halt, ev}}
        {:cont, ev} when hook.suppress? -> {:halt, {:halt, ev}}
        {:cont, ev} -> {:cont, {:cont, ev}}
      end
    else
      {:cont, {:cont, ev}}
    end
  end

  defp act(%{fun: f}, ev) when is_function(f, 1) do
    case f.(ev) do
      {:halt, %Event{} = e} -> {:halt, e}
      {:cont, %Event{} = e} -> {:cont, e}
      _ -> {:cont, ev}
    end
  end

  defp act(%{body: body}, ev) when is_binary(body) and body != "" do
    Transport.with_cause(ev, fn ->
      body
      |> Format.expand(fields(ev), event_ctx(ev))
      |> String.split(";", trim: true)
      |> Enum.each(&Commands.execute_script_line/1)
    end)

    {:cont, ev}
  end

  defp act(_hook, ev), do: {:cont, ev}

  defp broken(hook, why, ev) do
    Store.delete_hook(hook.id)
    Windows.append(1, line("ERROR", ["hook ##{hook.id} (#{hook.type}) failed and was removed: #{why}"], ev))
    {:cont, ev}
  end

  defp warn_loop(ev, state) do
    root = ev.causation_id

    if MapSet.member?(state.loop_warned, root) do
      state
    else
      Windows.append(1, line("ERROR", ["hook loop: dropped #{ev.type} after #{@max_hops} hops (/hooks, /off id)"], ev))
      %{state | loop_warned: MapSet.put(state.loop_warned, root)}
    end
  end

  @spec matches?(map(), Event.t()) :: boolean()
  def matches?(hook, ev) do
    type_match?(hook.type, ev) and (hook.pattern == nil or glob_match?(hook.pattern, match_text(ev)))
  end

  defp type_match?(:any, _), do: true
  defp type_match?(:all, _), do: true
  defp type_match?(:public, %Event{type: :privmsg, target: t}), do: Transport.channel?(t || "")
  defp type_match?(:msg, %Event{type: :privmsg, target: t}), do: not Transport.channel?(t || "")
  defp type_match?(t, %Event{type: t}), do: true
  defp type_match?(_, _), do: false

  @doc "Hook fields: `$0` source, `$1` target, `$2-` text."
  def fields(%Event{source: s, target: t, text: x}), do: [s || "", t || "", x || ""]
  def match_text(ev), do: Enum.join(fields(ev), " ")

  @spec glob_match?(String.t(), String.t()) :: boolean()
  def glob_match?("*", _text), do: true

  def glob_match?(pattern, text) do
    body =
      pattern
      |> String.graphemes()
      |> Enum.map_join(fn
        "*" -> ".*"
        "?" -> "."
        c -> Regex.escape(c)
      end)

    Regex.match?(Regex.compile!("^" <> body <> "$", "is"), text)
  end

  # --- Default rendering (skipped when a hook halts) ---

  defp render(ev) do
    default_handle(ev)
  rescue
    e -> Windows.append(1, line("ERROR", ["render #{ev.type}: #{Exception.message(e)}"], ev))
  end

  # ACP agents: a tool call is one row, its result is up to @result_rows rows
  # under it, thoughts are dimmed so they don't read as the agent talking.
  @result_rows 3
  @result_cols 240

  defp default_handle(%Event{type: :action, meta: %{acp: :tool_call, tool: tool}} = ev) do
    Windows.append_target(ev.transport_id, ev.target, show("TOOL_CALL", [tool, ev.text], ev))
  end

  defp default_handle(%Event{type: :notice, meta: %{acp: :tool_result} = meta} = ev) do
    fset = if meta[:status] == "failed", do: "TOOL_FAIL", else: "TOOL_OK"
    exit_note = if meta[:exit] not in [nil, 0], do: "exit #{meta[:exit]}", else: nil

    lines =
      (ev.text || "")
      |> String.split("\n")
      |> Enum.map(&String.trim_trailing/1)
      |> Enum.reject(&(&1 == ""))

    {shown, hidden} = Enum.split(lines, @result_rows)
    more = if hidden != [], do: ["… #{length(hidden)} more lines"], else: []

    rows =
      case [exit_note | shown] |> Enum.reject(&is_nil/1) do
        [] -> ["done"]
        rows -> rows
      end ++ more

    [first | rest] = Enum.map(rows, &clip(&1, @result_cols))
    Windows.append_target(ev.transport_id, ev.target, show(fset, [first], ev))
    Enum.each(rest, &Windows.append_target(ev.transport_id, ev.target, show("TOOL_MORE", [&1], ev)))
  end

  defp default_handle(%Event{type: :notice, meta: %{acp: :thought}} = ev) do
    Windows.append_target(ev.transport_id, ev.target, show("THOUGHT", [ev.source || "?", ev.text || ""], ev))
  end

  defp default_handle(%Event{type: t} = ev) when t in [:privmsg, :action] do
    own? = own?(ev)
    private? = not Transport.channel?(ev.target || "")
    hl? = not own? and highlight?(ev)

    name =
      cond do
        t == :action -> "ACTION"
        private? and own? -> "MSG_OWN"
        private? -> "MSG"
        own? -> "PUBLIC_OWN"
        hl? -> "PUBLIC_HL"
        true -> "PUBLIC"
      end

    level =
      cond do
        own? -> nil
        private? or hl? -> :highlight
        true -> :activity
      end

    # A private message lives in a window named for the other party.
    window = if private? and not own?, do: ev.source, else: ev.target

    # A multi-line message (a paste sent to an agent) prints one row per line.
    for row <- split_rows(ev.text || "") do
      l = line(name, [ev.source || "?", ev.target || "", Format.irc_to_markup(row)], ev)
      Windows.append_target(ev.transport_id, window, l, level)
    end
  end

  defp default_handle(%Event{type: :notice} = ev) do
    own? = own?(ev)
    l = line(if(own?, do: "NOTICE_OWN", else: "NOTICE"), [ev.source || "?", ev.target || "", txt(ev)], ev)

    cond do
      ev.meta[:server] -> Windows.append_target(ev.transport_id, nil, l, nil)
      Transport.channel?(ev.target || "") -> Windows.append_target(ev.transport_id, ev.target, l, :activity)
      own? -> Windows.append_active(l)
      true -> Windows.append_active(l, :highlight)
    end
  end

  defp default_handle(%Event{type: :join} = ev) do
    own? = own?(ev)
    Windows.ensure_target(ev.transport_id, ev.target, focus?: own? and not Map.get(ev.meta, :quiet, false))
    if ev.source && not own?, do: Windows.add_nick(ev.transport_id, ev.target, ev.source)
    l = line("JOIN", [ev.source || "?", ev.hostmask || "", ev.target || ""], ev)
    Windows.append_target(ev.transport_id, ev.target, l, nil)
  end

  defp default_handle(%Event{type: :part} = ev) do
    l = line("PART", [ev.source || "?", ev.hostmask || "", ev.target || "", txt(ev)], ev)
    Windows.append_target(ev.transport_id, ev.target, l, nil)

    if own?(ev),
      do: Windows.set_nicks(ev.transport_id, ev.target, []),
      else: Windows.remove_nick(ev.transport_id, ev.target, ev.source || "")
  end

  defp default_handle(%Event{type: :kick} = ev) do
    victim = ev.meta[:victim] || "?"
    l = line("KICK", [ev.source || "?", ev.target || "", victim, txt(ev)], ev)
    Windows.append_target(ev.transport_id, ev.target, l, :highlight)
    Windows.remove_nick(ev.transport_id, ev.target, victim)
  end

  defp default_handle(%Event{type: :quit} = ev) do
    l = line("QUIT", [ev.source || "?", ev.hostmask || "", txt(ev)], ev)
    Windows.member_line(ev.transport_id, ev.source || "", l, :remove)
  end

  defp default_handle(%Event{type: :nick} = ev) do
    l = line("NICK", [ev.source || "?", ev.text], ev)
    Windows.member_line(ev.transport_id, ev.source || "", l, {:rename, ev.text})
    if own?(ev), do: Windows.append_target(ev.transport_id, nil, l, nil)
  end

  defp default_handle(%Event{type: :topic} = ev) do
    if ev.target, do: Windows.set_topic(ev.transport_id, ev.target, ev.text)

    l =
      if ev.meta[:numeric],
        do: line("TOPIC", [ev.target || "", txt(ev)], ev),
        else: line("TOPIC_SET", [ev.source || "?", ev.target || "", txt(ev)], ev)

    Windows.append_target(ev.transport_id, ev.target, l, nil)
  end

  defp default_handle(%Event{type: :names} = ev) do
    nicks = Map.get(ev.meta, :nicks, [])
    if ev.target, do: Windows.set_nicks(ev.transport_id, ev.target, nicks)
    l = line("NAMES", [ev.target || "", length(nicks)], ev)
    Windows.append_target(ev.transport_id, ev.target, l, nil)
  end

  defp default_handle(%Event{type: :mode} = ev) do
    l = line("MODE", [ev.source || "?", ev.target || "", txt(ev)], ev)
    target = if Transport.channel?(ev.target || ""), do: ev.target, else: nil
    Windows.append_target(ev.transport_id, target, l, nil)
  end

  defp default_handle(%Event{type: t} = ev) when t in [:server, :numeric, :raw] do
    name = if t == :raw, do: "RAW", else: "SERVER"
    Windows.append_target(ev.transport_id, nil, line(name, [ev.source || ev.transport_id, txt(ev)], ev), nil)
  end

  defp default_handle(%Event{type: :error} = ev) do
    l = line("ERROR", [txt(ev)], ev)

    if ev.target do
      Windows.append_target(ev.transport_id, ev.target, l, :highlight)
    else
      Windows.append_target(ev.transport_id, nil, l, :highlight)
      Windows.append_active_not_status(l)
    end
  end

  defp default_handle(%Event{type: :disconnected} = ev) do
    l = line("SYSTEM", [txt(ev)], ev)
    Windows.append_target(ev.transport_id, nil, l, nil)
    Windows.append_active_not_status(l)
  end

  defp default_handle(%Event{} = ev) do
    Windows.append_target(ev.transport_id, ev.target, line("SYSTEM", [txt(ev)], ev), nil)
  end

  defp own?(%Event{meta: meta}), do: Map.get(meta, :own?, false)

  defp highlight?(%Event{transport_id: tid, text: text}) do
    case Store.transport_nick(tid) do
      nick when is_binary(nick) and nick != "" -> String.contains?(String.downcase(text || ""), String.downcase(nick))
      _ -> false
    end
  end

  # Network text: % escaped, mIRC codes mapped, other control bytes dropped.
  defp txt(%Event{text: text}), do: Format.irc_to_markup(text || "")

  defp line(fset, args, ev) do
    Format.expand(Store.get_fset(fset, "$*"), Enum.map(args, &to_string/1), event_ctx(ev))
  end

  # Arguments are escaped so `%` in a message prints as written.
  defp show(fset, args, ev), do: Format.expand(Store.get_fset(fset), Enum.map(args, &Format.escape/1), event_ctx(ev))

  defp split_rows(text) do
    case text |> String.split(["\r\n", "\n", "\r"]) |> Enum.drop_while(&(&1 == "")) do
      [] -> [""]
      rows -> rows
    end
  end

  defp clip(text, cols) do
    if String.length(text) > cols, do: String.slice(text, 0, cols - 1) <> "…", else: text
  end

  defp event_ctx(%Event{} = ev) do
    %{
      "C" => ev.target || "",
      "N" => ev.source || "",
      "S" => ev.transport_id || "",
      "T" => ev.target || "",
      "Z" => Format.clock(ev.timestamp)
    }
  end
end
