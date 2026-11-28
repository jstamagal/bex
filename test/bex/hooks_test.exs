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

  test "/on takes { cmds }, bare /command (bxi style), #serial, and empty ^ suppress" do
    Store.delete_hooks(:public, :all)
    on_exit(fn -> Store.delete_hooks(:public, :all) end)

    Bex.Commands.execute_input(~s(/on ^public "*zzz*" /echo HOOKED $*))
    Bex.Commands.execute_input(~s(/on #5 public "*yyy*" { echo BRACED }))
    Bex.Commands.execute_input(~s(/on ^public "*xxx*"))

    hooks = Store.list_hooks() |> Enum.filter(&(&1.type == :public)) |> Enum.sort_by(& &1.id)

    assert [%{body: "/echo HOOKED $*", suppress?: true}, %{body: "echo BRACED", serial: 5}, %{body: "", suppress?: true}] =
             Enum.map(hooks, &Map.take(&1, [:body, :suppress?, :serial]))
  end

  test "ACP tool call and result render as a call row and capped result rows, text kept as written" do
    Store.load_defaults()
    Windows.ensure_target("acptest", "#js", focus?: true)
    Windows.clear_active()

    ev = fn type, text, meta ->
      Hooks.dispatch(Event.new(transport_id: "acptest", protocol: :acp, type: type, source: "js", target: "#js", text: text, meta: meta))
    end

    ev.(:action, "echo $HOME 100%K4", %{acp: :tool_call, tool: "shell"})
    ev.(:notice, "l1\nl2\nl3\nl4\nl5", %{acp: :tool_result, tool: "shell", status: "completed", exit: 0})
    ev.(:notice, "boom", %{acp: :tool_result, tool: "shell", status: "failed", exit: 2})

    Process.sleep(40)
    texts = Enum.map(Windows.snapshot(40, 200).active.lines, fn l -> Enum.map_join(l.spans, & &1.content) end)

    assert Enum.any?(texts, &String.contains?(&1, "▸ shell echo $HOME 100%K4"))
    assert Enum.any?(texts, &String.contains?(&1, "⎣ l1"))
    assert Enum.any?(texts, &String.contains?(&1, "l3"))
    refute Enum.any?(texts, &String.contains?(&1, "l4"))
    assert Enum.any?(texts, &String.contains?(&1, "… 2 more lines"))
    assert Enum.any?(texts, &String.contains?(&1, "⎣ ✗ exit 2"))
    assert Enum.any?(texts, &String.contains?(&1, "boom"))
  end
end
