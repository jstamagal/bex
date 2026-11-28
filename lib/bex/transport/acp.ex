defmodule Bex.Transport.ACP do
  @moduledoc """
  An ACP (Agent Client Protocol) agent as an IRC-shaped transport.

  Bex runs the agent as a child process (default `js --acp`) and speaks
  JSON-RPC 2.0 to it, one JSON object per line on its stdin and stdout. The
  agent's stderr goes to `~/.local/state/bex/acp-<id>.log`, never to the
  terminal.

  Each channel is one ACP session. Text sent to a channel is a
  `session/prompt`; while a turn runs, further lines queue and go out in
  order. The agent talks under its own nick: message chunks print one line per
  finished line of text, thoughts print as notices, tool calls as actions,
  tool results as notices. Permission requests are allowed automatically
  (allow_once) and print a notice. `cancel/2` sends `session/cancel`.

  Sessions start in `:cwd`, else `BEX_CWD` (set by `scripts/bex` to where bex
  was launched), else the current directory.
  """

  @behaviour Bex.Transport

  use GenServer

  alias Bex.Bus
  alias Bex.Event

  @max_line 4 * 1024 * 1024
  @preview 200

  @impl Bex.Transport
  def start_link(opts) do
    id = Keyword.fetch!(opts, :id)
    GenServer.start_link(__MODULE__, opts, name: {:via, Registry, {Bex.Transport.Registry, id, __MODULE__}})
  end

  @impl Bex.Transport
  def send_msg(pid, target, text), do: GenServer.call(pid, {:send_msg, target, text})

  @impl Bex.Transport
  def send_action(pid, _target, _text), do: GenServer.call(pid, {:unsupported, "/me"})

  @impl Bex.Transport
  def join(pid, channel), do: GenServer.call(pid, {:join, channel})

  @impl Bex.Transport
  def part(pid, channel, reason \\ ""), do: GenServer.call(pid, {:part, channel, reason})

  @impl Bex.Transport
  def set_nick(pid, _nick), do: GenServer.call(pid, {:unsupported, "/nick"})

  @impl Bex.Transport
  def set_topic(pid, _channel, _topic), do: GenServer.call(pid, {:unsupported, "/topic"})

  @impl Bex.Transport
  def raw(pid, _line), do: GenServer.call(pid, {:unsupported, "/raw"})

  @impl Bex.Transport
  def info(pid), do: GenServer.call(pid, :info)

  @impl Bex.Transport
  def disconnect(pid, reason \\ "stopped"), do: GenServer.cast(pid, {:disconnect, reason})

  @doc "Cancel the running turn in `channel` and drop its queue."
  def cancel(pid, channel), do: GenServer.call(pid, {:cancel, channel})

  # --- GenServer callbacks ---

  @impl true
  def init(opts) do
    id = Keyword.fetch!(opts, :id)

    st = %{
      id: id,
      argv: Keyword.fetch!(opts, :argv),
      cwd: opts[:cwd] || System.get_env("BEX_CWD") || File.cwd!(),
      nick: Keyword.get(opts, :nick, System.get_env("USER", "you")),
      agent: id,
      version: nil,
      images?: false,
      connected?: false,
      port: nil,
      buf: [],
      next_id: 1,
      calls: %{},
      sessions: %{},
      by_sid: %{}
    }

    {:ok, st, {:continue, :spawn}}
  end

  @impl true
  def handle_continue(:spawn, st) do
    log = log_path(st.id)
    sys(st, "Starting #{Enum.join(st.argv, " ")} in #{st.cwd} (stderr: #{log})")

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        :use_stdio,
        {:line, @max_line},
        {:cd, st.cwd},
        {:env, [{~c"BEX_ACP_LOG", String.to_charlist(log)}]},
        {:args, ["-c", ~s(exec "$@" 2>>"$BEX_ACP_LOG"), "sh" | st.argv]}
      ])

    st = %{st | port: port}

    params = %{
      protocolVersion: 1,
      clientCapabilities: %{fs: %{readTextFile: false, writeTextFile: false}, terminal: false},
      clientInfo: %{name: "bex", version: "0.1.0"}
    }

    {:noreply, request(st, "initialize", params, :initialize)}
  end

  @impl true
  def handle_call(:info, _from, st) do
    reply = %{
      id: st.id,
      protocol: :acp,
      host: Enum.join(st.argv, " "),
      port: 0,
      tls?: false,
      nick: st.nick,
      agent: st.agent,
      connected?: st.connected?,
      registered?: st.connected?,
      channels: Map.keys(st.sessions)
    }

    {:reply, reply, st}
  end

  def handle_call({:send_msg, chan, text}, _from, st) do
    st =
      case st.sessions[chan] do
        nil ->
          emit(st, :error, chan, "No ACP session in #{chan}. /join a channel on #{st.id} to start one.")
          st

        %{busy: true} = s ->
          own(st, chan, text)
          emit(st, :notice, chan, "queued (#{length(s.queue) + 1} waiting); /cancel stops the turn", source: st.id)
          put_session(st, chan, %{s | queue: s.queue ++ [text]})

        _ ->
          own(st, chan, text)
          prompt(st, chan, text)
      end

    {:reply, :ok, st}
  end

  def handle_call({:cancel, chan}, _from, st) do
    case st.sessions[chan] do
      %{busy: true, sid: sid} = s ->
        send_json(st, %{jsonrpc: "2.0", method: "session/cancel", params: %{sessionId: sid}})
        queued = if s.queue != [], do: " and #{length(s.queue)} queued", else: ""
        emit(st, :notice, chan, "cancelling the turn#{queued}", source: st.nick)
        {:reply, :ok, put_session(st, chan, %{s | queue: []})}

      _ ->
        emit(st, :error, chan, "No turn running in #{chan}.")
        {:reply, :ok, st}
    end
  end

  def handle_call({:join, chan}, _from, st) do
    chan = if String.starts_with?(chan, "#"), do: chan, else: "#" <> chan

    if st.sessions[chan] do
      {:reply, :ok, st}
    else
      {:reply, :ok, open_session(st, chan)}
    end
  end

  def handle_call({:part, chan, _reason}, _from, st) do
    case Map.pop(st.sessions, chan) do
      {nil, _} ->
        {:reply, :ok, st}

      {s, sessions} ->
        if s.busy, do: send_json(st, %{jsonrpc: "2.0", method: "session/cancel", params: %{sessionId: s.sid}})

        Bus.emit_event(
          Event.new(
            transport_id: st.id,
            protocol: :acp,
            type: :part,
            source: st.nick,
            hostmask: "#{st.nick}@#{st.id}",
            target: chan,
            text: "session #{short(s.sid)} closed",
            meta: %{own?: true}
          )
        )

        {:reply, :ok, %{st | sessions: sessions, by_sid: Map.delete(st.by_sid, s.sid)}}
    end
  end

  def handle_call({:unsupported, what}, _from, st) do
    emit(st, :error, nil, "An ACP agent has no #{what}.")
    {:reply, :ok, st}
  end

  @impl true
  def handle_cast({:disconnect, reason}, st) do
    if st.port, do: Port.close(st.port)
    emit(st, :disconnected, nil, "#{st.agent} #{reason}")
    {:stop, :normal, %{st | port: nil, connected?: false}}
  end

  @impl true
  def handle_info({port, {:data, {:noeol, part}}}, %{port: port} = st), do: {:noreply, %{st | buf: [st.buf, part]}}

  def handle_info({port, {:data, {:eol, part}}}, %{port: port} = st) do
    line = IO.iodata_to_binary([st.buf, part])
    st = %{st | buf: []}

    st =
      case JSON.decode(line) do
        {:ok, msg} when is_map(msg) ->
          incoming(msg, st)

        _ ->
          sys(st, "Agent printed a line that is not JSON-RPC: " <> preview(line))
          st
      end

    {:noreply, st}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = st) do
    emit(st, :disconnected, nil, "#{st.agent} exited with status #{code} (log: #{log_path(st.id)})")
    {:stop, :normal, %{st | port: nil, connected?: false}}
  end

  def handle_info(_other, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, st) do
    if st.port, do: Port.close(st.port)
    :ok
  rescue
    _ -> :ok
  end

  # --- agent → bex ---

  # Response to one of our requests.
  defp incoming(%{"id" => id} = msg, st) when not is_map_key(msg, "method") do
    {what, calls} = Map.pop(st.calls, id)
    st = %{st | calls: calls}

    case {what, msg} do
      {nil, _} -> st
      {what, %{"error" => err}} -> failed(what, err, st)
      {what, %{"result" => result}} -> answered(what, result, st)
      _ -> st
    end
  end

  # Request from the agent.
  defp incoming(%{"id" => id, "method" => "session/request_permission", "params" => p}, st) do
    case chan_of(st, p["sessionId"]) do
      nil ->
        reply(st, id, %{outcome: %{outcome: "cancelled"}})
        st

      chan ->
        st = flush(st, chan)
        title = get_in(p, ["toolCall", "title"]) || "a tool"
        options = p["options"] || []

        outcome =
          case Enum.find(options, &(&1["kind"] == "allow_once")) || Enum.find(options, &(&1["kind"] == "allow_always")) do
            nil -> %{outcome: "cancelled"}
            opt -> %{outcome: "selected", optionId: opt["optionId"]}
          end

        reply(st, id, %{outcome: outcome})
        # The tool call is already on screen; say so only when it was refused.
        if outcome.outcome == "cancelled", do: emit(st, :error, chan, "#{st.agent} asked to run #{title}; no allow option, refused")
        st
    end
  end

  defp incoming(%{"id" => id, "method" => method}, st) do
    sys(st, "Agent asked for #{method}, which bex does not offer.")
    send_json(st, %{jsonrpc: "2.0", id: id, error: %{code: -32601, message: "Method not found: #{method}"}})
    st
  end

  defp incoming(%{"method" => "session/update", "params" => %{"sessionId" => sid, "update" => u}}, st) do
    case chan_of(st, sid) do
      nil -> st
      chan -> update(u["sessionUpdate"], u, chan, st)
    end
  end

  defp incoming(_msg, st), do: st

  defp update("agent_message_chunk", %{"content" => %{"text" => t}}, chan, st) do
    st |> flush_kind(chan, :thought) |> stream(chan, :text, t)
  end

  defp update("agent_thought_chunk", %{"content" => %{"text" => t}}, chan, st), do: stream(st, chan, :thought, t)

  # One action per tool call: the tool's name in meta, a one-line summary of
  # its input as the text ("uname -a", a path, a URL).
  defp update("tool_call", u, chan, st) do
    st = flush(st, chan)
    title = u["title"] || "a tool"
    meta = %{acp: :tool_call, id: u["toolCallId"], tool: title}
    emit(st, :action, chan, input_summary(u["rawInput"]), source: st.agent, meta: meta)
    put_tool(st, chan, u["toolCallId"], title)
  end

  # One notice per finished tool call. Text is the output with transport
  # headers removed, newlines kept; meta carries the tool and status.
  defp update("tool_call_update", %{"status" => status} = u, chan, st) when status in ["completed", "failed"] do
    st = flush(st, chan)
    title = get_in(st.sessions, [chan, :tools, u["toolCallId"]]) || u["title"] || "tool"

    {out, exit_code} =
      u
      |> Map.get("content", [])
      |> List.wrap()
      |> Enum.map_join("\n", &(get_in(&1, ["content", "text"]) || ""))
      |> clean_output()

    status = if status == "completed" and exit_code not in [nil, 0], do: "failed", else: status
    meta = %{acp: :tool_result, id: u["toolCallId"], tool: title, status: status, exit: exit_code}
    emit(st, :notice, chan, out, source: st.agent, meta: meta)
    st
  end

  defp update(_kind, _u, _chan, st), do: st

  defp answered(:initialize, result, st) do
    agent = get_in(result, ["agentInfo", "name"]) || st.agent
    version = get_in(result, ["agentInfo", "version"])
    images? = get_in(result, ["agentCapabilities", "promptCapabilities", "image"]) == true
    st = %{st | agent: agent, version: version, images?: images?, connected?: true}
    emit(st, :connected, nil, "#{agent}#{if version, do: " " <> version, else: ""} speaks ACP v#{result["protocolVersion"]}")
    open_session(st, "#" <> agent)
  end

  defp answered({:new_session, chan}, %{"sessionId" => sid} = result, st) do
    model =
      result
      |> Map.get("configOptions", [])
      |> Enum.find_value(&if(&1["id"] == "model", do: &1["currentValue"]))

    st = %{st | sessions: Map.put(st.sessions, chan, new_session(sid)), by_sid: Map.put(st.by_sid, sid, chan)}

    join(st, chan, st.nick, "#{st.nick}@#{st.id}", true)
    join(st, chan, st.agent, "#{st.agent}@acp", false)
    topic = "ACP session #{short(sid)} in #{st.cwd}#{if model, do: " | model " <> model, else: ""}"
    emit(st, :topic, chan, topic)
    nicks = [st.nick, "@" <> st.agent]
    emit(st, :names, chan, Enum.join(nicks, " "), meta: %{nicks: nicks})
    st
  end

  defp answered({:prompt, chan}, result, st) do
    st = flush(st, chan)
    reason = result["stopReason"] || "end_turn"
    if reason != "end_turn", do: emit(st, :notice, chan, "turn ended: #{reason}", source: st.agent)
    turn_done(st, chan)
  end

  defp answered(_what, _result, st), do: st

  defp failed({:prompt, chan}, err, st) do
    st = flush(st, chan)
    emit(st, :error, chan, "#{st.agent}: #{err["message"] || inspect(err)}")
    turn_done(st, chan)
  end

  defp failed(what, err, st) do
    emit(st, :error, nil, "#{st.agent} #{label(what)}: #{err["message"] || inspect(err)}")
    st
  end

  # --- sessions and turns ---

  defp open_session(st, chan), do: request(st, "session/new", %{cwd: st.cwd, mcpServers: []}, {:new_session, chan})

  defp new_session(sid), do: %{sid: sid, busy: false, queue: [], text: "", thought: "", tools: %{}}

  # `text` is the line as typed: `[paste #N …]` markers expand to the kept
  # text, and each `[image #N]` it names goes along as an image block when
  # the agent said it takes images.
  defp prompt(st, chan, text) do
    s = st.sessions[chan]
    st = put_session(st, chan, %{s | busy: true})
    request(st, "session/prompt", %{sessionId: s.sid, prompt: prompt_blocks(st, chan, text)}, {:prompt, chan})
  end

  defp prompt_blocks(st, chan, text) do
    images = Bex.Pastes.images(text)

    if images != [] and not st.images? do
      emit(st, :error, chan, "#{st.agent} takes no images; sent #{Enum.map_join(images, " ", &elem(&1, 0))} as text only")
    end

    image_blocks =
      if st.images?,
        do: for({_marker, mime, bytes} <- images, do: %{type: "image", mimeType: mime, data: Base.encode64(bytes)}),
        else: []

    [%{type: "text", text: Bex.Pastes.expand(text)} | image_blocks]
  end

  defp turn_done(st, chan) do
    case st.sessions[chan] do
      nil -> st
      %{queue: [next | rest]} = s -> st |> put_session(chan, %{s | busy: false, queue: rest}) |> prompt(chan, next)
      s -> put_session(st, chan, %{s | busy: false})
    end
  end

  # Streamed text prints one event per finished line; the tail waits for more
  # text, a tool call, or the end of the turn.
  defp stream(st, chan, kind, chunk) do
    case st.sessions[chan] do
      nil ->
        st

      s ->
        {lines, rest} = split_lines(Map.fetch!(s, kind) <> chunk)
        Enum.each(lines, &say(st, chan, kind, &1))
        put_session(st, chan, Map.put(s, kind, rest))
    end
  end

  defp flush(st, chan), do: st |> flush_kind(chan, :thought) |> flush_kind(chan, :text)

  defp flush_kind(st, chan, kind) do
    case st.sessions[chan] do
      %{^kind => rest} = s when rest != "" ->
        say(st, chan, kind, rest)
        put_session(st, chan, Map.put(s, kind, ""))

      _ ->
        st
    end
  end

  @doc false
  def split_lines(text) do
    parts = String.split(text, "\n")
    {Enum.drop(parts, -1), List.last(parts)}
  end

  defp say(_st, _chan, _kind, line) when line in ["", "\r"], do: :ok

  defp say(st, chan, :text, line),
    do: emit(st, :privmsg, chan, String.trim_trailing(line, "\r"), source: st.agent, meta: %{acp: :text})

  defp say(st, chan, :thought, line),
    do: emit(st, :notice, chan, String.trim_trailing(line, "\r"), source: st.agent, meta: %{acp: :thought})

  defp put_session(st, chan, s), do: %{st | sessions: Map.put(st.sessions, chan, s)}

  defp put_tool(st, chan, id, title) do
    case st.sessions[chan] do
      nil -> st
      s -> put_session(st, chan, %{s | tools: Map.put(s.tools, id, title)})
    end
  end

  defp chan_of(st, sid), do: st.by_sid[sid]

  # --- wire ---

  defp request(st, method, params, what) do
    id = st.next_id
    send_json(st, %{jsonrpc: "2.0", id: id, method: method, params: params})
    %{st | next_id: id + 1, calls: Map.put(st.calls, id, what)}
  end

  defp reply(st, id, result), do: send_json(st, %{jsonrpc: "2.0", id: id, result: result})

  defp send_json(%{port: nil}, _map), do: :ok
  defp send_json(%{port: port}, map), do: Port.command(port, [JSON.encode!(map), "\n"])

  defp label(:initialize), do: "initialize"
  defp label({:new_session, chan}), do: "session/new for #{chan}"
  defp label(other), do: inspect(other)

  defp short(sid), do: String.slice(sid, 0, 8)

  # Input keys that say what a call does, most telling first.
  @summary_keys ~w(command cmd file_path path url query pattern target name code)

  @doc false
  def input_summary(nil), do: ""
  def input_summary(input) when is_binary(input), do: preview(input)

  def input_summary(input) when is_map(input) do
    case Enum.find_value(@summary_keys, &summary_value(input[&1])) do
      nil -> if map_size(input) == 0, do: "", else: preview(JSON.encode!(input))
      value -> preview(value)
    end
  end

  def input_summary(input), do: preview(JSON.encode!(input))

  defp summary_value(v) when is_binary(v) and v != "", do: v
  defp summary_value(v) when is_list(v) and v != [], do: Enum.map_join(v, " ", &to_string/1)
  defp summary_value(_), do: nil

  @doc false
  # Drops js's shell header (`shell=… exit=N note=…` and `--- stdout ---`
  # markers) and returns {output, exit code or nil}.
  def clean_output(text) do
    exit_code =
      case Regex.run(~r/^exit=(-?\d+)\s*$/m, text) do
        [_, n] -> String.to_integer(n)
        _ -> nil
      end

    out =
      text
      |> String.split("\n")
      |> Enum.reject(&Regex.match?(~r/^(?:shell|exit|note)=\S*.*$|^--- (?:stdout|stderr) ---\s*$/, &1))
      |> Enum.join("\n")
      |> String.trim()

    {out, exit_code}
  end

  defp preview(text) do
    text = String.replace(text, ~r/\s+/, " ")
    if String.length(text) > @preview, do: String.slice(text, 0, @preview) <> "…", else: text
  end

  defp log_path(id) do
    state = System.get_env("XDG_STATE_HOME") || Path.join(System.get_env("HOME", "."), ".local/state")
    dir = Path.join(state, "bex")
    File.mkdir_p!(dir)
    Path.join(dir, "acp-#{id}.log")
  end

  # --- events ---

  defp own(st, chan, text), do: emit(st, :privmsg, chan, text, source: st.nick, meta: %{own?: true})

  defp join(st, chan, nick, hostmask, own?) do
    Bus.emit_event(
      Event.new(
        transport_id: st.id,
        protocol: :acp,
        type: :join,
        source: nick,
        hostmask: hostmask,
        target: chan,
        meta: %{own?: own?}
      )
    )
  end

  defp sys(st, text), do: emit(st, :system, nil, text)

  defp emit(st, type, target, text, opts \\ []) do
    Bus.emit_event(
      Event.new(
        transport_id: st.id,
        protocol: :acp,
        type: type,
        source: Keyword.get(opts, :source, st.agent),
        target: target,
        text: text,
        meta: Keyword.get(opts, :meta, %{})
      )
    )
  end
end
