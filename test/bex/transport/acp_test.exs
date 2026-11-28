defmodule Bex.Transport.ACPTest do
  use ExUnit.Case

  alias Bex.Bus
  alias Bex.Event
  alias Bex.Transport
  alias Bex.Transport.ACP

  @fake Path.expand("../../fixtures/fake_acp.exs", __DIR__)

  test "split_lines keeps the unfinished tail" do
    assert ACP.split_lines("a\nb\nc") == {["a", "b"], "c"}
    assert ACP.split_lines("a\n") == {["a"], ""}
    assert ACP.split_lines("") == {[], ""}
  end

  test "a session as a channel: prompt, streamed lines, tool call, auto-allowed permission" do
    Bus.subscribe(:events)
    {:ok, pid} = Transport.start_transport(ACP, id: "fake", argv: ["elixir", @fake], nick: "me", cwd: System.tmp_dir!())
    ref = Process.monitor(pid)

    await(&match?(%Event{transport_id: "fake", type: :join, target: "#fake", meta: %{own?: true}}, &1))
    assert ACP.info(pid).channels == ["#fake"]

    :ok = Transport.dispatch("fake", :send_msg, ["#fake", "ls please"])
    await(&match?(%Event{transport_id: "fake", type: :privmsg, source: "fake", text: "chose allow"}, &1))

    seen = drain()
    said = for %Event{type: :privmsg, source: "fake", target: "#fake", text: t, meta: %{acp: :text}} <- seen, do: t
    assert said == ["hello", "world", "chose allow"]
    assert Enum.any?(seen, &match?(%Event{type: :privmsg, source: "me", text: "ls please", meta: %{own?: true}}, &1))
    assert Enum.any?(seen, &match?(%Event{type: :notice, text: "auto-allowed shell", meta: %{acp: :permission}}, &1))
    assert Enum.any?(seen, &match?(%Event{type: :notice, text: "pondering ls please"}, &1))
    assert Enum.any?(seen, &match?(%Event{type: :action, text: "runs shell" <> _}, &1))
    assert Enum.any?(seen, &match?(%Event{type: :notice, text: "shell completed: a.txt b.txt"}, &1))

    :ok = Transport.stop("fake", "stopped")
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
  end

  defp await(pred) do
    receive do
      {:bex_bus, :events, %Event{} = ev} ->
        Process.put(:seen, [ev | Process.get(:seen, [])])
        if pred.(ev), do: ev, else: await(pred)
    after
      15_000 -> flunk("no matching event; saw: #{inspect(Enum.map(Process.get(:seen, []), &{&1.type, &1.text}))}")
    end
  end

  defp drain do
    receive do
      {:bex_bus, :events, %Event{} = ev} ->
        Process.put(:seen, [ev | Process.get(:seen, [])])
        drain()
    after
      300 -> Enum.reverse(Process.get(:seen, []))
    end
  end
end
