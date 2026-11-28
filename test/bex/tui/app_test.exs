defmodule Bex.TUI.AppTest do
  use ExUnit.Case

  alias ExRatatui.Event.Key
  alias ExRatatui.Runtime
  alias Bex.TUI.App

  test "mounts, renders BitchX chrome in headless ExRatatui test_mode, and handles slash input" do
    Bex.boot_local_bus()
    {:ok, pid} = App.start_link(name: nil, test_mode: {100, 30}, stop_vm?: false)

    # Inject typing `/echo %K4*%K%K0*%K%K12*%K` + enter
    for ch <- String.graphemes("/echo freedom") do
      Runtime.inject_event(pid, %Key{code: ch, kind: "press"})
    end

    Runtime.inject_event(pid, %Key{code: "enter", kind: "press"})
    Process.sleep(40)

    snap = Bex.Windows.snapshot()
    texts = Enum.map(snap.active.lines, fn l -> Enum.map_join(l.spans, & &1.content) end)
    assert Enum.any?(texts, &String.contains?(&1, "freedom"))

    # Switch theme via slash command and verify render does not crash
    for ch <- String.graphemes("/theme bitchx") do
      Runtime.inject_event(pid, %Key{code: ch, kind: "press"})
    end

    Runtime.inject_event(pid, %Key{code: "enter", kind: "press"})
    Process.sleep(40)

    assert Process.alive?(pid)

    # A bracketed paste lands in the input whole and is sent on Enter
    Runtime.inject_event(pid, %ExRatatui.Event.Paste{content: "/echo pasted\tok"})
    Runtime.inject_event(pid, %Key{code: "enter", kind: "press"})
    Process.sleep(40)

    texts = Enum.map(Bex.Windows.snapshot().active.lines, fn l -> Enum.map_join(l.spans, & &1.content) end)
    assert Enum.any?(texts, &String.contains?(&1, "pasted    ok"))

    GenServer.stop(pid)
  end
end
