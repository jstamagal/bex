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

  test "input_summary names what a call does" do
    assert ACP.input_summary(%{"command" => "uname -a"}) == "uname -a"
    assert ACP.input_summary(%{"file_path" => "/etc/hostname", "start_line" => 3}) == "/etc/hostname"
    assert ACP.input_summary(%{"url" => "https://example.com"}) == "https://example.com"
    assert ACP.input_summary(%{"x" => 1}) == ~s({"x":1})
    assert ACP.input_summary(%{}) == ""
    assert ACP.input_summary(nil) == ""
  end

  test "clean_output drops the shell header and keeps the exit code" do
    text = "shell=/usr/bin/bash\nexit=2\nnote=the output is complete\n--- stdout ---\nLinux yoda\n--- stderr ---\noops\n"
    assert ACP.clean_output(text) == {"Linux yoda\noops", 2}
    assert ACP.clean_output("plain result") == {"plain result", nil}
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
    refute Enum.any?(seen, &match?(%Event{meta: %{acp: :permission}}, &1))
    assert Enum.any?(seen, &match?(%Event{type: :notice, text: "pondering ls please", meta: %{acp: :thought}}, &1))
    assert Enum.any?(seen, &match?(%Event{type: :action, text: "ls", meta: %{acp: :tool_call, tool: "shell"}}, &1))

    assert Enum.any?(
             seen,
             &match?(%Event{type: :notice, text: "a.txt\nb.txt", meta: %{acp: :tool_result, tool: "shell", status: "completed"}}, &1)
           )

    :ok = Transport.stop("fake", "stopped")
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
  end

  test "paste markers expand and image markers go as image blocks; the echo keeps the markers" do
    Bus.subscribe(:events)
    {:ok, _pid} = Transport.start_transport(ACP, id: "fakeimg", argv: ["elixir", @fake], nick: "me", cwd: System.tmp_dir!())
    await(&match?(%Event{transport_id: "fakeimg", type: :join, meta: %{own?: true}}, &1))

    big = String.duplicate("line\n", 30)
    marker = Bex.Pastes.for_input(big)
    image = "[image ##{Bex.Store.keep_paste(:image, {"image/png", <<0x89, "PNG", 0::size(64)>>})}]"
    line = "blocks #{marker} #{image}"

    :ok = Transport.dispatch("fakeimg", :send_msg, ["#fake", line])
    expected = "got #{byte_size("blocks " <> big <> " " <> image)} bytes [image:image/png:12]"
    await(&match?(%Event{transport_id: "fakeimg", type: :privmsg, source: "fake", text: ^expected}, &1))
    assert Enum.any?(Process.get(:seen), &match?(%Event{transport_id: "fakeimg", type: :privmsg, source: "me", text: ^line}, &1))

    :ok = Transport.stop("fakeimg", "stopped")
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
