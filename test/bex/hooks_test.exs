defmodule Bex.HooksTest do
  use ExUnit.Case

  alias Bex.Event
  alias Bex.Hooks
  alias Bex.Store
  alias Bex.Windows

  setup do
    Store.delete_hooks(:privmsg, :all)
    on_exit(fn -> Store.delete_hooks(:privmsg, :all) end)
    :ok
  end

  test "glob matching handles wildcards case-insensitively" do
    assert Hooks.glob_match?("*ping*", "alice #thedraw hello PING world")
    assert Hooks.glob_match?("alice #thedraw *", "alice #thedraw yo")
    refute Hooks.glob_match?("*secret*", "alice #thedraw public")
  end

  test "^ON hook suppresses default rendering and runs custom action asynchronously" do
    ref = Windows.ensure_target("hooktest", "#hookchan", focus?: true)
    Windows.clear_active()

    Store.put_hook(:privmsg, "*secret*", true, "echo INTERCEPTED:$0")

    Hooks.dispatch(
      Event.new(
        transport_id: "hooktest",
        protocol: :irc,
        type: :privmsg,
        source: "bob",
        target: "#hookchan",
        text: "top secret payload"
      )
    )

    Process.sleep(40)
    snap = Windows.snapshot()
    texts = Enum.map(snap.active.lines, fn l -> Enum.map_join(l.spans, & &1.content) end)

    assert snap.active.refnum == ref
    assert Enum.any?(texts, &String.contains?(&1, "INTERCEPTED:bob"))
    refute Enum.any?(texts, &String.contains?(&1, "top secret payload"))
  end
end
