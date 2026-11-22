defmodule Bex.FloodStressTest do
  use ExUnit.Case

  alias Bex.Bus
  alias Bex.Store
  alias Bex.TUI.App
  alias Bex.Windows
  alias ExRatatui.Event.Key
  alias ExRatatui.Runtime

  test "coalesces UI notifications and returns O(rows) snapshots under 40-agent flood past 5000-line cap while scrolled up" do
    ref = Windows.new_window(transport_id: "flood", target: "#flood", name: "#flood")
    # Drain dirty flag
    _ = Windows.snapshot(22, 100)

    Bus.subscribe(:ui)

    # Burst 100 appends without pulling snapshot => at most 1 :windows_changed
    for i <- 1..100 do
      Windows.append(ref, "%K09agent01%K burst line #{i}")
    end

    # Sync with Windows GenServer
    _ = Windows.list_windows()

    ui_notifs = drain_ui_notifications([])
    assert length(ui_notifs) == 1

    # Now fill past the 5,000 ring cap across 40 concurrent tasks while scrolled up
    {:ok, tui_pid} = App.start_link(name: nil, test_mode: {100, 30}, stop_vm?: false)

    Windows.scroll(200)

    tasks =
      for agent <- 1..40 do
        Task.async(fn ->
          for seq <- 1..150 do
            Windows.append(ref, "%K11agent#{agent}%K chunk ##{seq}: payload")
          end
        end)
      end

    # Inject user input mid-flood to prove TUI never wedges
    for ch <- String.graphemes("/echo still_alive") do
      Runtime.inject_event(tui_pid, %Key{code: ch, kind: "press"})
    end

    Runtime.inject_event(tui_pid, %Key{code: "enter", kind: "press"})

    Enum.each(tasks, &Task.await(&1, 10_000))
    Process.sleep(60)

    # Check mailbox depths on both Windows and TUI
    win_pid = Process.whereis(Bex.Windows)
    {:message_queue_len, win_q} = Process.info(win_pid, :message_queue_len)
    {:message_queue_len, tui_q} = Process.info(tui_pid, :message_queue_len)

    assert win_q < 20
    assert tui_q < 20

    # Verify viewport-sized O(rows) snapshot at deep scroll_offset on capped 5000-line buffer
    Windows.scroll(2_000)
    {us, snap} = :timer.tc(fn -> Windows.snapshot(22, 100) end)

    assert snap.active.line_count == 5_000
    assert snap.active.scroll_offset == 2_000
    assert length(snap.active.lines) <= 22
    assert us < 25_000

    # Verify lazy theme invalidation re-renders visible lines with new RGB palette
    Store.load_theme("bitchx")
    snap_bx = Windows.snapshot(22, 100)
    first_span_fg_bitchx = snap_bx.active.lines |> List.first() |> Map.fetch!(:spans) |> List.first() |> Map.fetch!(:style) |> Map.fetch!(:fg)
    assert first_span_fg_bitchx == {:rgb, 85, 255, 255}

    Store.load_theme("bx")
    snap_mod = Windows.snapshot(22, 100)
    first_span_fg_bx = snap_mod.active.lines |> List.first() |> Map.fetch!(:spans) |> List.first() |> Map.fetch!(:style) |> Map.fetch!(:fg)
    assert first_span_fg_bx == {:rgb, 6, 182, 212}

    GenServer.stop(tui_pid)
    Windows.kill_window(ref)
  end

  defp drain_ui_notifications(acc) do
    receive do
      {:bex_bus, :ui, :windows_changed} -> drain_ui_notifications([:windows_changed | acc])
    after
      20 -> Enum.reverse(acc)
    end
  end
end
