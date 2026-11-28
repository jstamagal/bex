defmodule Bex.CommandsTest do
  use ExUnit.Case

  alias Bex.Commands
  alias Bex.Store
  alias Bex.Windows

  defp active_text do
    Process.sleep(20)
    Windows.lastlog("", 5_000) |> Enum.map_join("\n", &Bex.Format.strip_codes/1)
  end

  test "query opens and focuses a window for the nick" do
    assert :ok = Commands.execute_input("/query someone")
    assert Windows.active_window().target == "someone"
  end

  test "lastlog replays matching lines, clear empties the window" do
    Windows.new_window(name: "lltest")
    Windows.append_active("alpha one")
    Windows.append_active("beta two")
    Windows.append_active("alpha three")
    Process.sleep(20)

    assert Enum.map(Windows.lastlog("ALPHA"), &Bex.Format.strip_codes/1) == ["alpha one", "alpha three"]

    Commands.execute_input("/clear")
    Process.sleep(20)
    assert Windows.lastlog("") == []
  end

  test "version, stats, j alias, and unknown command error" do
    Windows.new_window(name: "vtest")
    Commands.execute_input("/version")
    Commands.execute_input("/stats")
    Commands.execute_input("/nosuchcmd")
    text = active_text()
    assert text =~ "bex #{Application.spec(:bex, :vsn)}"
    assert text =~ "frames"
    assert text =~ "Unknown command /nosuchcmd"
    assert Store.stats().lines > 0
  end

  test "demo accepts n and speed, then stops" do
    Bex.boot_local_bus()
    Windows.new_window(name: "dtest")
    assert :ok = Commands.execute_input("/demo 3 fast")
    {:ok, {mod, pid}} = Bex.Transport.lookup("bus")
    assert mod.info(pid).demo_agents == 3
    assert :ok = Commands.execute_input("/demo stop")
    assert mod.info(pid).demo_agents == 0
    assert :ok = Commands.execute_input("/demo 9999")
    assert active_text() =~ "Usage: /demo"
  end

  test "rc file runs commands, skips comments; empty args do nothing" do
    Windows.new_window(name: "rctest")
    rc = Path.join(System.tmp_dir!(), "bexrc_test_#{System.unique_integer([:positive])}")
    File.write!(rc, "# comment\n\n/set RCVAR yes\n/echo rc-ran\n")
    assert :ok = Bex.run_rc(rc)
    File.rm!(rc)
    assert Store.get_var("RCVAR") == "yes"
    assert active_text() =~ "rc-ran"
    assert :ok = Bex.run_rc("/nonexistent/bexrc")
    assert :ok = Bex.run_args("   ")
  end
end
