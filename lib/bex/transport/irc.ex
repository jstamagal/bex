defmodule Bex.Transport.IRC do
  @moduledoc """
  IRC over TCP or TLS, implementing `Bex.Transport`.

  IRCv3 from the first line: `CAP LS 302`, `CAP REQ` for the caps in `@want`
  that the server offers, SASL PLAIN when given `sasl: {user, pass}`, message
  tags in `Event.tags`, `server-time` as the event timestamp. TLS verifies the
  server certificate against the system CA store unless `tls_verify: false`.
  Joins asked for before registration wait until 001. Long messages are split
  to fit the 512-byte line. `{active, :once}` sockets, so a slow consumer
  slows the socket, not the VM.
  """

  @behaviour Bex.Transport

  use GenServer

  alias Bex.Bus
  alias Bex.Event
  alias Bex.Store
  alias Bex.Transport
  alias Bex.Transport.IRC.Parser
  alias Bex.Transport.IRC.Parser.Message

  @want ~w(message-tags server-time multi-prefix away-notify account-notify extended-join cap-notify chghost invite-notify setname)

  defstruct [
    :id,
    :host,
    :port,
    :tls?,
    :nick,
    :user,
    :realname,
    :password,
    :sasl,
    :socket,
    :sock_mod,
    tls_verify: true,
    connected?: false,
    registered?: false,
    cap_done?: false,
    ls: [],
    caps: MapSet.new(),
    pending: [],
    channels: MapSet.new(),
    names_acc: %{}
  ]

  @impl Bex.Transport
  def start_link(opts) do
    id = Keyword.fetch!(opts, :id)
    GenServer.start_link(__MODULE__, opts, name: {:via, Registry, {Bex.Transport.Registry, id, __MODULE__}})
  end

  @impl Bex.Transport
  def send_msg(pid, target, text), do: Transport.call(pid, {:send_msg, target, text})

  @impl Bex.Transport
  def send_action(pid, target, text), do: Transport.call(pid, {:send_action, target, text})

  def send_notice(pid, target, text), do: Transport.call(pid, {:send_notice, target, text})

  @impl Bex.Transport
  def join(pid, channel), do: Transport.call(pid, {:join, channel})

  @impl Bex.Transport
  def part(pid, channel, reason \\ ""), do: Transport.call(pid, {:part, channel, reason})

  @impl Bex.Transport
  def set_nick(pid, nick), do: Transport.call(pid, {:set_nick, nick})

  @impl Bex.Transport
  def set_topic(pid, channel, topic), do: Transport.call(pid, {:set_topic, channel, topic})

  @impl Bex.Transport
  def raw(pid, line), do: Transport.call(pid, {:raw, line})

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
      port: Keyword.get(opts, :port, 6697),
      tls?: Keyword.get(opts, :tls?, true),
      tls_verify: Keyword.get(opts, :tls_verify, true),
      nick: Keyword.get(opts, :nick, "bexuser"),
      user: Keyword.get(opts, :user, "bex"),
      realname: Keyword.get(opts, :realname, "Bex Elixir/ExRatatui Client"),
      password: Keyword.get(opts, :password),
      sasl: Keyword.get(opts, :sasl)
    }

    Store.put_transport_nick(state.id, state.nick)
    send(self(), :connect)
    {:ok, state}
  end

  @impl true
  def handle_info(:connect, state) do
    sys(state, "Connecting to #{state.host}:#{state.port}#{if state.tls?, do: " (TLS)", else: ""} as #{state.nick}...")

    char_host = String.to_charlist(state.host)
    base = [:binary, packet: :line, active: :once, keepalive: true, buffer: 65_536, send_timeout: 10_000]

    result =
      if state.tls? do
        :ssl.connect(char_host, state.port, base ++ tls_opts(state, char_host), 15_000)
      else
        :gen_tcp.connect(char_host, state.port, base, 15_000)
      end

    case result do
      {:ok, sock} ->
        state = %{state | socket: sock, sock_mod: if(state.tls?, do: :ssl, else: :gen_tcp), connected?: true}
        send_raw(state, "CAP LS 302")
        if state.password, do: send_raw(state, "PASS #{state.password}")
        send_raw(state, "NICK #{state.nick}")
        send_raw(state, "USER #{state.user} 0 * :#{state.realname}")
        {:noreply, state}

      {:error, reason} ->
        emit(state, :error, text: "Connect failed (#{state.host}:#{state.port}): #{format_err(reason)}")
        {:stop, :normal, state}
    end
  end

  def handle_info({tag, sock, data}, %{socket: sock} = state) when tag in [:tcp, :ssl] do
    line = data |> String.trim_trailing("\n") |> String.trim_trailing("\r") |> safe_utf8()

    state =
      case Parser.parse(line) do
        {:ok, msg} -> handle_irc_message(state, msg)
        {:error, :empty} -> state
      end

    arm_socket(state)
    {:noreply, state}
  end

  def handle_info({tag, sock}, %{socket: sock} = state) when tag in [:tcp_closed, :ssl_closed] do
    emit(state, :disconnected, text: "Connection closed by #{state.host}:#{state.port}")
    {:stop, :normal, %{state | connected?: false, socket: nil}}
  end

  def handle_info({tag, sock, reason}, %{socket: sock} = state) when tag in [:tcp_error, :ssl_error] do
    emit(state, :disconnected, text: "Socket error on #{state.host}: #{format_err(reason)}")
    {:stop, :normal, %{state | connected?: false, socket: nil}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def handle_call({:bex_cause, cause, msg}, from, state) do
    Transport.with_cause(cause, fn -> handle_call(msg, from, state) end)
  end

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
      caps: Enum.sort(state.caps),
      channels: MapSet.to_list(state.channels)
    }

    {:reply, reply, state}
  end

  # A multi-line (pasted) message goes out as one PRIVMSG per non-empty line.
  def handle_call({:send_msg, target, text}, _from, state) do
    {:reply, send_lines(state, "PRIVMSG", :privmsg, target, text), state}
  end

  def handle_call({:send_notice, target, text}, _from, state) do
    {:reply, send_lines(state, "NOTICE", :notice, target, text), state}
  end

  def handle_call({:send_action, target, text}, _from, state) do
    with :ok <- send_raw(state, "PRIVMSG #{target} :#{Parser.format_ctcp("ACTION", text)}") do
      own(state, :action, target, text)
      {:reply, :ok, state}
    else
      err -> {:reply, err, state}
    end
  end

  def handle_call({:join, channel}, _from, %{registered?: false, connected?: true} = state) do
    {:reply, :ok, %{state | pending: state.pending ++ [channel]}}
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
    reply = send_raw(state, "NICK #{nick}")
    # Before 001 the server never echoes NICK back; take the new one now.
    state = if state.registered?, do: state, else: put_nick(state, nick)
    {:reply, reply, state}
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

    emit(state, :disconnected, text: "Disconnected from #{state.host}: #{reason}")
    {:stop, :normal, %{state | connected?: false, socket: nil}}
  end

  @impl true
  def terminate(_reason, state) do
    if state.socket, do: close_socket(state)
    :ok
  end

  # --- Lines from the server ---

  defp handle_irc_message(state, %Message{command: "PING", params: params}) do
    send_raw(state, "PONG :#{List.last(params) || ""}")
    state
  end

  defp handle_irc_message(state, %Message{command: "CAP", params: [_, sub | rest]}) do
    cap(String.upcase(sub), rest, state)
  end

  defp handle_irc_message(%{sasl: {u, p}} = state, %Message{command: "AUTHENTICATE", params: ["+"]}) do
    send_raw(state, "AUTHENTICATE " <> Base.encode64("#{u}\0#{u}\0#{p}"))
    state
  end

  defp handle_irc_message(state, %Message{command: "903"}) do
    sys(state, "SASL authentication succeeded")
    cap_end(state)
  end

  defp handle_irc_message(state, %Message{command: c, params: p}) when c in ~w(902 904 905 906 907) do
    emit(state, :error, text: "SASL: " <> (List.last(p) || c))
    cap_end(state)
  end

  defp handle_irc_message(state, %Message{command: "001", params: [nick | rest]} = m) do
    state = %{put_nick(state, nick) | registered?: true, cap_done?: true}
    caps = state.caps |> Enum.sort() |> Enum.join(" ")
    emit(state, :connected, m, text: "Connected to #{m.prefix || state.host} as #{nick}#{if caps != "", do: "; caps: " <> caps, else: ""}", meta: %{nick: nick})
    emit(state, :server, m, source: m.prefix || state.host, text: Enum.join(rest, " "))
    Enum.each(state.pending, &send_raw(state, "JOIN #{&1}"))
    %{state | pending: []}
  end

  defp handle_irc_message(%{registered?: false} = state, %Message{command: "433"} = m) do
    nick = state.nick <> "_"
    sys(state, "#{state.nick} is in use, trying #{nick}")
    send_raw(state, "NICK #{nick}")
    emit(state, :server, m, source: m.prefix || state.host, text: List.last(m.params) || "")
    put_nick(state, nick)
  end

  # Servers without CAP answer CAP LS with 421; registration goes on anyway.
  defp handle_irc_message(state, %Message{command: "421", params: [_, "CAP" | _]}), do: %{state | cap_done?: true}

  defp handle_irc_message(state, %Message{command: c, params: [target, text]} = m) when c in ["PRIVMSG", "NOTICE"] do
    private? = String.downcase(target) == String.downcase(state.nick)
    window = if private?, do: m.nick || m.prefix, else: target
    server? = m.user == nil and m.host == nil
    base = [source: m.nick || m.prefix, hostmask: m.prefix, target: window]

    case {c, Parser.parse_ctcp(text)} do
      {"PRIVMSG", {:ctcp, "ACTION", arg}} ->
        emit(state, :action, m, base ++ [text: arg])

      {"PRIVMSG", {:ctcp, req, arg}} ->
        reply = ctcp_reply(req, arg)
        if reply && m.nick, do: send_raw(state, "NOTICE #{m.nick} :#{Parser.format_ctcp(req, reply)}")
        emit(state, :system, m, text: "CTCP #{req} #{arg} from #{m.nick}")

      {"NOTICE", {:ctcp, req, arg}} ->
        emit(state, :notice, m, base ++ [text: "CTCP #{req} reply: #{arg}"])

      {"PRIVMSG", :not_ctcp} ->
        emit(state, :privmsg, m, base ++ [text: text])

      {"NOTICE", :not_ctcp} ->
        emit(state, :notice, m, base ++ [target: target, text: text, meta: %{server: server? or not state.registered?}])
    end

    state
  end

  defp handle_irc_message(state, %Message{command: "JOIN", nick: src, params: [chan | extra]} = m) do
    own? = me?(state, src)
    state = if own?, do: %{state | channels: MapSet.put(state.channels, chan)}, else: state
    emit(state, :join, m, source: src, hostmask: m.prefix || src, target: chan, meta: %{own?: own?, account: List.first(extra)})
    state
  end

  defp handle_irc_message(state, %Message{command: "PART", nick: src, params: [chan | rest]} = m) do
    own? = me?(state, src)
    state = if own?, do: %{state | channels: MapSet.delete(state.channels, chan)}, else: state
    emit(state, :part, m, source: src, hostmask: m.prefix || src, target: chan, text: List.first(rest) || "", meta: %{own?: own?})
    state
  end

  defp handle_irc_message(state, %Message{command: "QUIT", nick: src, params: params} = m) do
    emit(state, :quit, m, source: src, hostmask: m.prefix || src, text: List.first(params) || "")
    state
  end

  defp handle_irc_message(state, %Message{command: "NICK", nick: old, params: [new | _]} = m) do
    own? = me?(state, old)
    state = if own?, do: put_nick(state, new), else: state
    emit(state, :nick, m, source: old, text: new, meta: %{own?: own?})
    state
  end

  defp handle_irc_message(state, %Message{command: "KICK", nick: src, params: [chan, victim | rest]} = m) do
    state = if me?(state, victim), do: %{state | channels: MapSet.delete(state.channels, chan)}, else: state
    emit(state, :kick, m, source: src, target: chan, text: List.first(rest) || "", meta: %{victim: victim, own?: me?(state, victim)})
    state
  end

  defp handle_irc_message(state, %Message{command: "TOPIC", nick: src, params: [chan, topic | _]} = m) do
    emit(state, :topic, m, source: src, target: chan, text: topic)
    state
  end

  defp handle_irc_message(state, %Message{command: "332", params: [_me, chan, topic | _]} = m) do
    emit(state, :topic, m, target: chan, text: topic, meta: %{numeric: true})
    state
  end

  defp handle_irc_message(state, %Message{command: "333"}), do: state

  defp handle_irc_message(state, %Message{command: "353", params: [_me, _sym, chan, names_str | _]}) do
    nicks = for n <- String.split(names_str, " ", trim: true), do: n |> String.split("!") |> hd()
    key = String.downcase(chan)
    %{state | names_acc: Map.update(state.names_acc, key, nicks, &(&1 ++ nicks))}
  end

  defp handle_irc_message(state, %Message{command: "366", params: [_me, chan | _]} = m) do
    {nicks, acc} = Map.pop(state.names_acc, String.downcase(chan), [])
    emit(state, :names, m, target: chan, text: Enum.join(nicks, " "), meta: %{nicks: nicks})
    %{state | names_acc: acc}
  end

  defp handle_irc_message(state, %Message{command: "MODE", params: [target | modes]} = m) do
    emit(state, :mode, m, source: m.nick || m.prefix, target: target, text: Enum.join(modes, " "))
    state
  end

  defp handle_irc_message(state, %Message{command: "ERROR", params: p}) do
    emit(state, :error, text: "server: " <> Enum.join(p, " "))
    state
  end

  defp handle_irc_message(state, %Message{command: c}) when c in ~w(AWAY ACCOUNT CHGHOST SETNAME BATCH), do: state

  defp handle_irc_message(state, %Message{command: <<a, b, c>> = cmd, params: [_ | rest]} = m)
       when a in ?4..?5 and b in ?0..?9 and c in ?0..?9 do
    emit(state, :error, m, text: "#{cmd} " <> Enum.join(rest, " "), meta: %{numeric: cmd})
    state
  end

  defp handle_irc_message(state, %Message{command: <<a, b, c>> = cmd, params: params} = m)
       when a in ?0..?9 and b in ?0..?9 and c in ?0..?9 do
    emit(state, :numeric, m, source: m.prefix || state.host, text: params |> Enum.drop(1) |> Enum.join(" "), meta: %{numeric: cmd, params: params})
    state
  end

  defp handle_irc_message(state, %Message{} = m) do
    emit(state, :raw, m, source: m.prefix || state.host, text: m.raw)
    state
  end

  # --- CAP negotiation ---

  defp cap("LS", ["*", caps], state), do: %{state | ls: state.ls ++ String.split(caps)}

  defp cap("LS", [caps | _], state) do
    offered = (state.ls ++ String.split(caps)) |> Enum.map(&(&1 |> String.split("=", parts: 2) |> hd()))
    want = Enum.filter(@want, &(&1 in offered)) ++ if(state.sasl && "sasl" in offered, do: ["sasl"], else: [])
    if state.sasl && "sasl" not in offered, do: emit(state, :error, text: "Server does not offer SASL; continuing without it")
    state = %{state | ls: []}

    if want == [] do
      cap_end(state)
    else
      sys(state, "Requesting caps: #{Enum.join(want, " ")}")
      send_raw(state, "CAP REQ :" <> Enum.join(want, " "))
      state
    end
  end

  defp cap("ACK", [caps | _], state) do
    acked = String.split(caps)
    state = %{state | caps: MapSet.union(state.caps, MapSet.new(acked))}

    if "sasl" in acked and state.sasl do
      send_raw(state, "AUTHENTICATE PLAIN")
      state
    else
      cap_end(state)
    end
  end

  defp cap("NAK", [caps | _], state) do
    emit(state, :error, text: "Server refused caps: #{caps}")
    cap_end(state)
  end

  defp cap("NEW", [caps | _], state) do
    want = Enum.filter(String.split(caps), &(&1 in @want))
    if want != [], do: send_raw(state, "CAP REQ :" <> Enum.join(want, " "))
    state
  end

  defp cap("DEL", [caps | _], state) do
    %{state | caps: MapSet.difference(state.caps, MapSet.new(String.split(caps)))}
  end

  defp cap(_, _, state), do: state

  defp cap_end(%{cap_done?: true} = state), do: state

  defp cap_end(state) do
    send_raw(state, "CAP END")
    %{state | cap_done?: true}
  end

  # --- Helpers ---

  defp tls_opts(%{tls_verify: false}, char_host), do: [verify: :verify_none, server_name_indication: char_host]

  defp tls_opts(_state, char_host) do
    [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      server_name_indication: char_host,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]
  end

  defp put_nick(state, nick) do
    Store.put_transport_nick(state.id, nick)
    %{state | nick: nick}
  end

  defp own(state, type, target, text) do
    Bus.emit_event(
      Event.new(transport_id: state.id, protocol: :irc, type: type, source: state.nick, target: target, text: text, origin: :local, meta: %{own?: true})
    )
  end

  defp emit(state, type, fields), do: Bus.emit_event(Event.new([transport_id: state.id, protocol: :irc, type: type, source: state.host] ++ fields))

  defp emit(state, type, %Message{tags: tags}, fields) do
    ts =
      with t when is_binary(t) <- tags["time"],
           {:ok, dt, _} <- DateTime.from_iso8601(t) do
        dt
      else
        _ -> nil
      end

    emit(state, type, [tags: tags, timestamp: ts] ++ fields)
  end

  defp sys(state, text), do: emit(state, :system, text: text)

  defp me?(state, nick), do: is_binary(nick) and String.downcase(nick) == String.downcase(state.nick || "")

  # Pastes expand, each non-empty line goes out (chunked to fit 512 bytes) and
  # echoes as its own row.
  defp send_lines(state, cmd, type, target, text) do
    text
    |> Bex.Pastes.expand()
    |> String.split(["\r\n", "\n", "\r"])
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.reduce_while(:ok, fn line, :ok ->
      case send_chunks(state, cmd, target, line) do
        :ok ->
          own(state, type, target, line)
          {:cont, :ok}

        err ->
          {:halt, err}
      end
    end)
  end

  defp send_chunks(state, cmd, target, text) do
    text
    |> chunks(target)
    |> Enum.reduce_while(:ok, fn chunk, :ok ->
      case send_raw(state, "#{cmd} #{target} :#{chunk}") do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  # Room for ":nick!user@host PRIVMSG target :" inside 512 bytes.
  defp chunks(text, target) do
    max = max(400 - byte_size(target), 100)

    text
    |> String.graphemes()
    |> Enum.chunk_while(
      {[], 0},
      fn g, {acc, n} ->
        s = byte_size(g)
        if n + s > max, do: {:cont, IO.iodata_to_binary(Enum.reverse(acc)), {[g], s}}, else: {:cont, {[g | acc], n + s}}
      end,
      fn
        {[], _} -> {:cont, {[], 0}}
        {acc, _} -> {:cont, IO.iodata_to_binary(Enum.reverse(acc)), {[], 0}}
      end
    )
    |> case do
      [] -> [""]
      list -> list
    end
  end

  defp ctcp_reply("VERSION", _), do: "Bex 0.1.0 (Elixir #{System.version()})"
  defp ctcp_reply("PING", arg), do: arg
  defp ctcp_reply("TIME", _), do: DateTime.utc_now() |> DateTime.to_string()
  defp ctcp_reply(_, _), do: nil

  defp safe_utf8(bin) do
    if String.valid?(bin), do: bin, else: :unicode.characters_to_binary(bin, :latin1)
  end

  defp format_err({:tls_alert, {_, d}}), do: "TLS: #{d}"
  defp format_err(:nxdomain), do: "no such host"
  defp format_err(:econnrefused), do: "connection refused"
  defp format_err(:timeout), do: "timed out"
  defp format_err(why), do: inspect(why)

  defp send_raw(%{connected?: false}, _line), do: {:error, :not_connected}

  defp send_raw(%{sock_mod: mod, socket: sock}, line) do
    mod.send(sock, String.replace(line, ["\r", "\n"], " ") <> "\r\n")
  end

  defp arm_socket(%{sock_mod: :gen_tcp, socket: sock}), do: :inet.setopts(sock, active: :once)
  defp arm_socket(%{sock_mod: :ssl, socket: sock}), do: :ssl.setopts(sock, active: :once)
  defp arm_socket(_), do: :ok

  defp close_socket(%{sock_mod: :gen_tcp, socket: sock}), do: :gen_tcp.close(sock)
  defp close_socket(%{sock_mod: :ssl, socket: sock}), do: :ssl.close(sock)
  defp close_socket(_), do: :ok
end
