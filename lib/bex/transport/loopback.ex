defmodule Bex.Transport.Loopback do
  @moduledoc """
  Built-in zero-network local bus transport implementing `Bex.Transport`.

  Lets you launch `bex` and immediately feel the BitchX/ExRatatui UI, split
  windows, 99-colour `%K` themes, `/FSET`, and `/ON` hooks — plus `/demo start 20`
  spawns 20 independent concurrent BEAM processes flooding channels so you can
  verify typing stays silky responsive under heavy multi-agent load.
  """

  @behaviour Bex.Transport

  use GenServer

  alias Bex.Bus
  alias Bex.Event

  defstruct [
    :id,
    nick: "sERFR97",
    channels: %{"#thedraw" => %{topic: "486DX2-66 Slackware IRC/ACP Bus — /help | /theme bx|bitchx|paper|splash3 | /demo start 20 | /server irc.libera.chat +6697", nicks: ["@sERFR97", "+agent01", "+agent02", "bexbot"]}},
    demo_pids: []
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
  def disconnect(pid, reason \\ "Leaving"), do: GenServer.cast(pid, {:disconnect, reason})

  def start_demo(pid, count \\ 20, speed \\ :normal), do: GenServer.call(pid, {:start_demo, count, speed})
  def stop_demo(pid), do: GenServer.call(pid, :stop_demo)

  @impl true
  def init(opts) do
    # Demo agents are linked; /demo stop kills them, and that must not kill the bus.
    Process.flag(:trap_exit, true)

    state = %__MODULE__{
      id: Keyword.fetch!(opts, :id),
      nick: Keyword.get(opts, :nick, "sERFR97")
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:info, _from, state) do
    {:reply,
     %{
       id: state.id,
       protocol: :loopback,
       host: "local.bus",
       port: 0,
       tls?: false,
       nick: state.nick,
       connected?: true,
       registered?: true,
       channels: Map.keys(state.channels),
       demo_agents: length(state.demo_pids)
     }, state}
  end

  def handle_call({:send_msg, target, text}, _from, state) do
    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :loopback,
        type: :privmsg,
        source: state.nick,
        target: target,
        text: text,
        meta: %{own?: true}
      )
    )

    {:reply, :ok, state}
  end

  def handle_call({:send_action, target, text}, _from, state) do
    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :loopback,
        type: :action,
        source: state.nick,
        target: target,
        text: text,
        meta: %{own?: true}
      )
    )

    {:reply, :ok, state}
  end

  def handle_call({:join, channel}, _from, state) do
    chan = if String.starts_with?(channel, "#"), do: channel, else: "#" <> channel

    {info, channels} =
      case Map.fetch(state.channels, chan) do
        {:ok, existing} ->
          {existing, state.channels}

        :error ->
          fresh = %{topic: "Local bus channel #{chan}", nicks: ["@" <> state.nick, "bexbot"]}
          {fresh, Map.put(state.channels, chan, fresh)}
      end

    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :loopback,
        type: :join,
        source: state.nick,
        hostmask: "#{state.nick}@local.bus",
        target: chan,
        meta: %{own?: true}
      )
    )

    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :loopback,
        type: :topic,
        target: chan,
        text: info.topic
      )
    )

    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :loopback,
        type: :names,
        target: chan,
        text: Enum.join(info.nicks, " "),
        meta: %{nicks: info.nicks}
      )
    )

    {:reply, :ok, %{state | channels: channels}}
  end

  def handle_call({:part, channel, reason}, _from, state) do
    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :loopback,
        type: :part,
        source: state.nick,
        hostmask: "#{state.nick}@local.bus",
        target: channel,
        text: reason,
        meta: %{own?: true}
      )
    )

    {:reply, :ok, %{state | channels: Map.delete(state.channels, channel)}}
  end

  def handle_call({:set_nick, new_nick}, _from, state) do
    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :loopback,
        type: :nick,
        source: state.nick,
        text: new_nick
      )
    )

    {:reply, :ok, %{state | nick: new_nick}}
  end

  def handle_call({:set_topic, channel, topic}, _from, state) do
    channels =
      Map.update(state.channels, channel, %{topic: topic, nicks: ["@" <> state.nick]}, fn c ->
        %{c | topic: topic}
      end)

    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :loopback,
        type: :topic,
        target: channel,
        text: topic
      )
    )

    {:reply, :ok, %{state | channels: channels}}
  end

  def handle_call({:raw, line}, _from, state) do
    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :loopback,
        type: :raw,
        source: "local.bus",
        text: line
      )
    )

    {:reply, :ok, state}
  end

  def handle_call({:start_demo, count}, from, state), do: handle_call({:start_demo, count, :normal}, from, state)

  def handle_call({:start_demo, count, speed}, _from, state) do
    Enum.each(state.demo_pids, &Process.exit(&1, :kill))
    n = max(1, min(count, 500))
    id = state.id

    pids =
      for i <- 1..n do
        nick = "agent#{String.pad_leading(Integer.to_string(i), 2, "0")}"
        spawn_link(fn -> demo_agent_loop(id, nick, "#thedraw", 1, speed) end)
      end

    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :loopback,
        type: :system,
        target: "#thedraw",
        text: "Spawned #{n} concurrent BEAM demo agents (#{speed}) on #thedraw — type freely! (/demo stop to halt)"
      )
    )

    {:reply, {:ok, n}, %{state | demo_pids: pids}}
  end

  def handle_call(:stop_demo, _from, state) do
    count = length(state.demo_pids)
    Enum.each(state.demo_pids, &Process.exit(&1, :kill))

    Bus.emit_event(
      Event.new(
        transport_id: state.id,
        protocol: :loopback,
        type: :system,
        target: "#thedraw",
        text: "Stopped #{count} demo agents."
      )
    )

    {:reply, :ok, %{state | demo_pids: []}}
  end

  @impl true
  def handle_cast({:disconnect, _reason}, state) do
    Enum.each(state.demo_pids, &Process.exit(&1, :kill))
    {:stop, :normal, %{state | demo_pids: []}}
  end

  @impl true
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.demo_pids, &Process.exit(&1, :kill))
    :ok
  end

  defp demo_agent_loop(transport_id, nick, channel, seq, speed) do
    case speed do
      :insane -> Process.sleep(Enum.random(0..5))
      :fast -> Process.sleep(Enum.random(5..60))
      _ -> Process.sleep(Enum.random(120..550))
    end

    verbs = [
      "tool_call fs/read_text_file lib/bex/format.ex",
      "streaming chunk ##{seq}: BEAM preemptive scheduler feels zero lag",
      "checking ACP JSON-RPC framing on bus",
      "running mix test (all green) [turn #{seq}]",
      "patching %K09diff%K +%K0314%K -%K043%K lines in supervisor.ex",
      "syncing agent state across IRC bus ##{seq}"
    ]

    Bus.emit_event(
      Event.new(
        transport_id: transport_id,
        protocol: :loopback,
        type: :privmsg,
        source: nick,
        target: channel,
        text: Enum.random(verbs)
      )
    )

    demo_agent_loop(transport_id, nick, channel, seq + 1, speed)
  end
end
