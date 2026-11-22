defmodule Bex.WindowsTest do
  use ExUnit.Case

  alias Bex.Windows

  test "creates, switches, splits, tracks unread activity, and scrolls windows" do
    ref = Windows.new_window(transport_id: "wtest", target: "#alpha", name: "#alpha")
    assert ref >= 2

    assert {:ok, split_ref} = Windows.toggle_split(1)
    assert split_ref == 1

    snap = Windows.snapshot()
    assert snap.active.refnum == ref
    assert snap.split.refnum == 1

    assert :ok = Windows.unsplit()
    assert Windows.snapshot().split == nil

    # Switch back to status window 1, then send a message to #alpha => activity flag
    assert :ok = Windows.switch_to(1)
    Windows.append_target("wtest", "#alpha", "hello alpha")
    Process.sleep(20)
    assert ref in Windows.snapshot().activity_refs

    # Switching to #alpha clears activity
    assert :ok = Windows.switch_to(ref)
    refute ref in Windows.snapshot().activity_refs

    # Scrolling works and clamps
    Windows.append(ref, "line 2")
    Windows.append(ref, "line 3")
    Process.sleep(20)
    Windows.scroll(100)
    Process.sleep(20)
    assert Windows.snapshot().active.scroll_offset > 0
    Windows.scroll_bottom()
    Process.sleep(20)
    assert Windows.snapshot().active.scroll_offset == 0

    assert :ok = Windows.kill_window(ref)
    assert {:error, :cannot_kill_status} = Windows.kill_window(1)
  end
end
