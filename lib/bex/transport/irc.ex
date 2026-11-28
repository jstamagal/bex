defmodule Bex.Transport.IRC do
  @moduledoc """
  Pluggable async RFC 1459/2812 IRC transport implementing `Bex.Transport`.

  Runs one isolated `GenServer` per IRC connection under `Bex.Transport.Supervisor`
  using `{:active, :once}` TCP/TLS sockets for backpressure and emitting
  normalized `%Bex.Event{}` onto `Bex.Bus`.
  """

  @behaviour Bex.Transport

  use GenServer

  alias Bex.Bus
  alias Bex.Event
  alias Bex.Transport.IRC.Parser
  alias Bex.Transport.IRC.Parser.Message

  defstruct [
    :id,
    :host,
    :port,
    :tls?,
    :nick,
    :user,
    :realname,
    :password,
    :socket,
    :sock_mod,
    buffer: "",
    connected?: false,
    registered?: false,
    channels: MapSet.new(),
    names_acc: %{}
  ]

  @impl Bex.Transport
  def start_link(opts) do
    id = Keyword.fetch!(opts, :id)
    GenServer.start_link(__MODULE__, opts, name: {:via, Registry, {Bex.Transport.Registry, id, __MODULE__}})
  end

  @impl Bex.Transport
  def send_msg(pid, target, text), do: GenServer.call(pid, {:send_msg, target, text})

  @impl Bex.Transport
  def send_action(pid, target, text), do: GenServer.call(pid, {:send_action, target, text})

  @impl Bex.Transport
  def join(pid, channel), do: GenServer.call(pid, {:join, channel})

  @impl Bex.Transport
  def part(pid, channel, reason \\ ""), do: GenServer.call(pid, {:part, channel, reason})

  @impl Bex.Transport
  def set_nick(pid, nick), do: GenServer.call(pid, {:set_nick, nick})

  @impl Bex.Transport
  def set_topic(pid, channel, topic), do: GenServer.call(pid, {:set_topic, channel, topic})

  @impl Bex.Transport
  def raw(pid, line), do: GenServer.call(pid, {:raw, line})

  @impl Bex.Transport
  def info(pid), do: GenServer.call(pid, :info)

  @impl Bex.Transport
  def disconnect(pid, reason \\ "Bex leaving") do
    GenServer.cast(pid, {:disconnect, reason})
  end

  # --- GenServer callbacks ---

  @impl true
  def init(opts) do
    state = %__MODULE__{
      id: Keyword.fetch!(opts, :id),
      host: Keyword.fetch!(opts, :host),
      port: Keyword.get(opts, :port, 6667),
      tls?: Keyword.get(opts, :tls?, false),
      nick: Keyword.get(opts, :nick, "bexuser"),
      user: Keyword.get(opts, :user, "bex"),
      realname: Keyword.get(opts, :realname, "Bex Elixir/ExRatatui Client"),
      password: Keyword.get(opts, :password)
    }

    send(self(), :connect)
    {:ok, state}
  end

  @impl true
  def handle_info(:connect, state) do
    emit(state, :system, nil, "Connecting to #{state.host}:#{state.port}#{if state.tls?, do: " (TLS)", else: ""} as #{state.nick}...")

    char_host = String.to_charlist(state.host)

    result =
      if state.tls? do
        ssl_opts = [
          :binary,
          active: :once,
          packet: :raw,
          verify: :verify_none,
          server_name_indication: char_host
        ]

        case :ssl.connect(char_host, state.port, ssl_opts, 10_000) do
          {:ok, sock} -> {:ok, :ssl, sock}
          err -> err
        end
      else
        tcp_opts = [:binary, active: :once, packet: :raw]

        case :gen_tcp.connect(char_host, state.port, tcp_opts, 10_000) do
          {:ok, sock} -> {:ok, :gen_tcp, sock}
          err -> err
        end
      end

    case result do
      {:ok, sock_mod, sock} ->
        state = %{state | socket: sock, sock_mod: sock_mod, connected?: true}
        if state.password, do: send_raw(state, "PASS #{state.password}")
        send_raw(state, "NICK #{state.nick}")
        send_raw(state, "USER #{state.user} 0 * :#{state.realname}")
        emit(state, :connected, nil, "Socket open to #{state.host}:#{state.port}")
        {:noreply, state}

      {:error, reason} ->
        emit(state, :error, nil, "Connect failed (#{state.host}:#{state.port}): #{inspect(reason)}")
        {:stop, :normal, state}
    end
  end

  def handle_info({tag, sock, data}, %{socket: sock} = state) when tag in [:tcp, :ssl] do
    state = process_bytes(state, data)
    arm_socket(state)
    {:noreply, state}
  end

  def handle_info({tag, sock}, %{socket: sock} = state) when tag in [:tcp_closed, :ssl_closed] do
    emit(state, :disconnected, nil, "Connection closed by #{state.host}:#{state.port}")
    {:stop, :normal, %{state | connected?: false, socket: nil}}
  end

  def handle_info({tag, sock, reason}, %{socket: sock} = state) when tag in [:tcp_error, :ssl_error] do
    emit(state, :error, nil, "Socket error on #{state.host}: #{inspect(reason)}")
    {:stop, :normal, %{state | connected?: false, socket: nil}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def handle_call(:info, _from, state) do
    reply = %{
      id: state.id,
      protocol: :irc,
      host: state.host,
      port: state.port,
      tls?: state.tls?,
      nick: state.nick,
      connected?: state.connected?,
      registered?: state.registered?,
      channels: MapSet.to_list(state.channels)
    }

    {:reply, reply, state}
  end

  # A multi-line (pasted) message goes out as one PRIVMSG per non-empty line.
  def handle_call({:send_msg, target, text}, _from, state) do
    lines = text |> Bex.Pastes.expand() |> String.split(["\r\n", "\n", "\r"]) |> Enum.reject(&(String.trim(&1) == ""))

    reply =
      Enum.reduce_while(lines, :ok, fn line, :ok ->
        case send_raw(state, "PRIVMSG #{target} :#{line}") do
          :ok ->
            Bus.emit_event(
              Event.new(
                transport_id: state.id,
                protocol: :irc,
                type: :privmsg,
                source: state.nick,
                target: target,
                text: line,
                meta: %{own?: true}
              )
            )

            {:cont, :ok}

          err ->
            {:halt, err}
        end
      end)

    {:reply, reply, state}
  end

  def handle_call({:send_action, target, text}, _from, state) do
    ctcp = Parser.format_ctcp("ACTION", text)

    with :ok <- send_raw(state, "PRIVMSG #{target} :#{ctcp}") do
      Bus.emit_event(
        Event.new(
          transport_id: state.id,
          protocol: :irc,
          type: :action,
          source: state.nick,
          target: target,
          text: text,
          meta: %{own?: true}
        )
      )

      {:reply, :ok, state}
    else
      err -> {:reply, err, state}
    end
  end

  def handle_call({:join, channel}, _from, state) do
    {:reply, send_raw(state, "JOIN #{channel}"), state}
  end

  def handle_call({:part, channel, ""}, _from, state) do
    {:reply, send_raw(state, "PART #{channel}"), state}
  end

  def handle_call({:part, channel, reason}, _from, state) do
    {:reply, send_raw(state, "PART #{channel} :#{reason}"), state}
  end

  def handle_call({:set_nick, nick}, _from, state) do
    {:reply, send_raw(state, "NICK #{nick}"), state}
  end

  def handle_call({:set_topic, channel, ""}, _from, state) do
    {:reply, send_raw(state, "TOPIC #{channel}"), state}
  end

  def handle_call({:set_topic, channel, topic}, _from, state) do
    {:reply, send_raw(state, "TOPIC #{channel} :#{topic}"), state}
  end

  def handle_call({:raw, line}, _from, state) do
    {:reply, send_raw(state, line), state}
  end

  @impl true
  def handle_cast({:disconnect, reason}, state) do
    if state.connected? and state.socket do
      send_raw(state, "QUIT :#{reason}")
      close_socket(state)
    end

    emit(state, :disconnected, nil, "Disconnected from #{state.host}: #{reason}")
    {:stop, :normal, %{state | connected?: false, socket: nil}}
  end

  @impl true
  def terminate(_reason, state) do
    if state.socket, do: close_socket(state)
    :ok
  end

  # --- Line framing & IRC dispatch ---

  defp process_bytes(state, chunk) do
    combined = state.buffer <> chunk
    lines = String.split(combined, "\n")
    {complete, [remainder]} = Enum.split(lines, -1)

    state =
      Enum.reduce(complete, %{state | buffer: remainder}, fn raw_line, acc ->
        case Parser.parse(raw_line) do
          {:ok, msg} -> handle_irc_message(acc, msg)
          {:error, :empty} -> acc
        end
      end)

    state
  end

  defp handle_irc_message(state, %Message{command: "PING", params: params}) do
    token = List.last(params) || ""
    send_raw(state, "PONG :#{token}")
    state
  end

  defp handle_irc_message(state, %Message{command: "001", params: [nick | rest]}) do
    text = Enum.join(rest, " ")
    state = %{state | nick: nick, registered?: true}
    emit(state, :connected, nil, text, %{nick: nick})
    state
  end

  defp handle_irc_message(state, %Message{command: "PRIVMSG", nick: src, prefix: pfx, params: [target, text]}) do
    effective_target = if String.downcase(target) == String.downcase(state.nick), do: src, else: target

    case Parser.parse_ctcp(text) do
      {:ctcp, "ACTION", action_text} ->
        Bus.emit_event(
          Event.new(
            transport_id: state.id,
            protocol: :irc,
            type: :action,
            source: src,
            hostmask: pfx,
            target: effective_target,
            text: action_text
          )
        )

      {:ctcp, "VERSION", _} ->
        send_raw(state, "NOTICE #{src} :#{Parser.format_ctcp("VERSION", "Bex 0.1.0 (Elixir/ExRatatui)")}")

      _ ->
        Bus.emit_event(
          Event.new(
            transport_id: state.id,
            protocol: :irc,
            type: :privmsg,
            source: src,
            hostmask: pfx,
            target: effective_target,
            text: text
          )
        )
    end

    state
  end

  defp handle_irc_message(state, %Message{command: "NOTICE", nick: src, prefix: pfx, params: [target, text]}) do
    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :irc,
        type: :notice,
        source: src || state.host,
        hostmask: pfx,
        target: target,
        text: text
      )
    )

    state
  end

  defp handle_irc_message(state, %Message{command: "JOIN", nick: src, prefix: pfx, params: [chan | _]}) do
    state =
      if src == state.nick do
        %{state | channels: MapSet.put(state.channels, chan)}
      else
        state
      end

    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :irc,
        type: :join,
        source: src,
        hostmask: pfx || src,
        target: chan,
        meta: %{own?: src == state.nick}
      )
    )

    state
  end

  defp handle_irc_message(state, %Message{command: "PART", nick: src, prefix: pfx, params: [chan | rest]}) do
    reason = Enum.join(rest, " ")

    state =
      if src == state.nick do
        %{state | channels: MapSet.delete(state.channels, chan)}
      else
        state
      end

    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :irc,
        type: :part,
        source: src,
        hostmask: pfx || src,
        target: chan,
        text: reason,
        meta: %{own?: src == state.nick}
      )
    )

    state
  end

  defp handle_irc_message(state, %Message{command: "QUIT", nick: src, prefix: pfx, params: params}) do
    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :irc,
        type: :quit,
        source: src,
        hostmask: pfx || src,
        target: nil,
        text: Enum.join(params, " ")
      )
    )

    state
  end

  defp handle_irc_message(state, %Message{command: "NICK", nick: old_nick, params: [new_nick | _]}) do
    state = if old_nick == state.nick, do: %{state | nick: new_nick}, else: state

    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :irc,
        type: :nick,
        source: old_nick,
        target: nil,
        text: new_nick
      )
    )

    state
  end

  defp handle_irc_message(state, %Message{command: cmd, params: params}) when cmd in ["TOPIC", "332"] do
    {chan, topic} =
      case {cmd, params} do
        {"TOPIC", [c, t | _]} -> {c, t}
        {"332", [_me, c, t | _]} -> {c, t}
        _ -> {nil, Enum.join(params, " ")}
      end

    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :irc,
        type: :topic,
        target: chan,
        text: topic
      )
    )

    state
  end

  defp handle_irc_message(state, %Message{command: "353", params: [_me, _sym, chan, names_str | _]}) do
    nicks = String.split(names_str, " ", trim: true)
    existing = Map.get(state.names_acc, chan, [])
    %{state | names_acc: Map.put(state.names_acc, chan, existing ++ nicks)}
  end

  defp handle_irc_message(state, %Message{command: "366", params: [_me, chan | _]}) do
    nicks = Map.get(state.names_acc, chan, [])

    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :irc,
        type: :names,
        target: chan,
        text: Enum.join(nicks, " "),
        meta: %{nicks: nicks}
      )
    )

    %{state | names_acc: Map.delete(state.names_acc, chan)}
  end

  defp handle_irc_message(state, %Message{command: cmd, params: params}) do
    if Regex.match?(~r/^\d{3}$/, cmd) do
      text = params |> Enum.drop(1) |> Enum.join(" ")

      Bus.emit_event(
        Event.new(
          transport_id: state.id,
          protocol: :irc,
          type: :numeric,
          source: state.host,
          text: "[#{cmd}] #{text}",
          meta: %{numeric: cmd, params: params}
        )
      )
    else
      Bus.emit_event(
        Event.new(
          transport_id: state.id,
          protocol: :irc,
          type: :raw,
          source: state.host,
          text: "#{cmd} #{Enum.join(params, " ")}"
        )
      )
    end

    state
  end

  defp emit(state, type, target, text, meta \\ %{}) do
    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :irc,
        type: type,
        source: state.host,
        target: target,
        text: text,
        meta: meta
      )
    )
  end

  defp send_raw(%{connected?: false}, _line), do: {:error, :not_connected}

  defp send_raw(%{sock_mod: mod, socket: sock}, line) do
    clean = String.replace(line, ["\r", "\n"], "")
    mod.send(sock, clean <> "\r\n")
  end

  defp arm_socket(%{sock_mod: :gen_tcp, socket: sock}), do: :inet.setopts(sock, active: :once)
  defp arm_socket(%{sock_mod: :ssl, socket: sock}), do: :ssl.setopts(sock, active: :once)

  defp close_socket(%{sock_mod: :gen_tcp, socket: sock}), do: :gen_tcp.close(sock)
  defp close_socket(%{sock_mod: :ssl, socket: sock}), do: :ssl.close(sock)
  defp close_socket(_), do: :ok
end
