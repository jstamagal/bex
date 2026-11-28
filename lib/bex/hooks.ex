defmodule Bex.Hooks do
  @moduledoc """
  Event-driven `/ON` hook dispatcher.

  Subscribes to `Bex.Bus` `:events`. Every incoming `%Bex.Event{}` is matched
  against ETS hooks registered via `/ON` (or `/ON ^event` to suppress default
  rendering). Matching hook bodies execute in isolated supervised BEAM tasks so
  runaway scripts never freeze TUI input or other transports.
  """

  use GenServer

  alias Bex.Bus
  alias Bex.Commands
  alias Bex.Event
  alias Bex.Format
  alias Bex.Store
  alias Bex.Windows

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    Bus.subscribe(:events)
    {:ok, %{}}
  end

  @impl true
  def handle_info({:bex_bus, :events, %Event{} = event}, state) do
    dispatch(event)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @spec dispatch(Event.t()) :: :ok
  def dispatch(%Event{} = event) do
    args = event_args(event)
    match_text = Enum.join(args, " ")
    hooks = Store.hooks_for(event.type) ++ Store.hooks_for(:all)

    {matched, suppressed?} =
      Enum.reduce(hooks, {[], false}, fn hook, {acc, sup} ->
        if glob_match?(hook.pattern, match_text) do
          {[hook | acc], sup or hook.suppress?}
        else
          {acc, sup}
        end
      end)

    ctx = %{
      "C" => event.target || "",
      "N" => event.source || "",
      "S" => event.transport_id || "",
      "T" => event.target || ""
    }

    for hook <- Enum.reverse(matched) do
      Task.Supervisor.start_child(Bex.TaskSupervisor, fn ->
        expanded = Format.expand(hook.body, args, ctx)

        expanded
        |> String.split(";", trim: true)
        |> Enum.each(fn stmt ->
          trimmed = String.trim(stmt)
          if trimmed != "", do: Commands.execute_script_line(trimmed)
        end)
      end)
    end

    unless suppressed? do
      default_handle(event)
    end

    :ok
  end

  @spec glob_match?(String.t(), String.t()) :: boolean()
  def glob_match?("*", _text), do: true

  def glob_match?(pattern, text) do
    regex_str =
      pattern
      |> Regex.escape()
      |> String.replace("\\*", ".*")
      |> String.replace("\\?", ".")

    case Regex.compile("^" <> regex_str <> "$", "is") do
      {:ok, re} -> Regex.match?(re, text)
      _ -> false
    end
  end

  # --- Default Event Rendering (overridable via `/on ^event ...`) ---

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
      ev.text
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
    Windows.append_target(ev.transport_id, ev.target, show("THOUGHT", [ev.source || "?", ev.text], ev))
  end

  # A multi-line message (a paste sent to an agent) prints one row per line.
  defp default_handle(%Event{type: :privmsg, meta: %{own?: true}} = ev) do
    for text <- split_rows(ev.text) do
      Windows.append_target(ev.transport_id, ev.target, show("PUBLIC_OWN", [ev.source || "me", text], ev))
    end
  end

  defp default_handle(%Event{type: :privmsg} = ev) do
    for text <- split_rows(ev.text) do
      Windows.append_target(ev.transport_id, ev.target, show("PUBLIC", [ev.source || "?", text], ev))
    end
  end

  defp default_handle(%Event{type: :action} = ev) do
    line = show("ACTION", [ev.source || "?", ev.text], ev)
    Windows.append_target(ev.transport_id, ev.target, line)
  end

  defp default_handle(%Event{type: :notice} = ev) do
    line = show("NOTICE", [ev.source || "?", ev.text], ev)
    Windows.append_target(ev.transport_id, ev.target, line)
  end

  defp default_handle(%Event{type: :join} = ev) do
    own? = Map.get(ev.meta, :own?, false)
    Windows.ensure_target(ev.transport_id, ev.target, focus?: own?)
    if ev.source, do: Windows.add_nick(ev.transport_id, ev.target, ev.source)
    line = show("JOIN", [ev.source || "?", ev.hostmask || "", ev.target || ""], ev)
    Windows.append_target(ev.transport_id, ev.target, line)
  end

  defp default_handle(%Event{type: :part} = ev) do
    if ev.source, do: Windows.remove_nick(ev.transport_id, ev.target, ev.source)
    line = show("PART", [ev.source || "?", ev.hostmask || "", ev.target || "", ev.text], ev)
    Windows.append_target(ev.transport_id, ev.target, line)
  end

  defp default_handle(%Event{type: :quit} = ev) do
    line = show("QUIT", [ev.source || "?", ev.hostmask || "", ev.text], ev)
    Windows.append(1, line)
  end

  defp default_handle(%Event{type: :nick} = ev) do
    line = show("NICK", [ev.source || "?", ev.text], ev)
    Windows.append_active(line)
  end

  defp default_handle(%Event{type: :topic} = ev) do
    if ev.target, do: Windows.set_topic(ev.transport_id, ev.target, ev.text)
    line = show("TOPIC", [ev.target || "", ev.text], ev)
    Windows.append_target(ev.transport_id, ev.target, line)
  end

  defp default_handle(%Event{type: :names} = ev) do
    nicks = Map.get(ev.meta, :nicks, [])
    if ev.target, do: Windows.set_nicks(ev.transport_id, ev.target, nicks)
    line = show("SYSTEM", ["Users on #{ev.target} (#{length(nicks)}): #{ev.text}"], ev)
    Windows.append_target(ev.transport_id, ev.target, line)
  end

  defp default_handle(%Event{type: :error} = ev) do
    line = show("ERROR", [ev.text], ev)
    Windows.append_target(ev.transport_id, ev.target, line)
  end

  defp default_handle(%Event{type: :raw} = ev) do
    line = show("RAW", [ev.text], ev)
    Windows.append(1, line)
  end

  defp default_handle(%Event{} = ev) do
    line = show("SYSTEM", [ev.text], ev)
    Windows.append_target(ev.transport_id, ev.target, line)
  end

  defp event_args(%Event{type: t, source: src, target: tgt, text: text}) when t in [:privmsg, :action, :notice] do
    [src || "", tgt || "", text]
  end

  defp event_args(%Event{type: :join, source: src, hostmask: hm, target: tgt}) do
    [src || "", hm || "", tgt || ""]
  end

  defp event_args(%Event{source: src, target: tgt, text: text}) do
    Enum.reject([src, tgt, text], &is_nil/1)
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
      "T" => ev.target || ""
    }
  end
end
