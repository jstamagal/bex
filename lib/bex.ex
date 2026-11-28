defmodule Bex do
  @moduledoc """
  Bex — Modular Elixir/OTP + ExRatatui BitchX-style IRC & ACP cockpit.
  """

  alias Bex.Commands
  alias Bex.Transport
  alias Bex.Transport.Loopback
  alias Bex.Windows

  @doc """
  Boots the default local loopback bus transport (`#thedraw`) and starts the
  supervised `ExRatatui` TUI attached to the local TTY. Blocks until the user
  exits via `/quit` or `Ctrl+C`.
  """
  def run(opts \\ []) do
    boot_local_bus()
    run_rc()
    run_args(System.get_env("BEX_ARGS", ""))

    tui_opts =
      opts
      |> Keyword.put_new(:stop_vm?, true)
      |> Keyword.put_new(:poll_interval, 16)

    {:ok, pid} = Bex.TUI.App.start_link(tui_opts)
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end
  end

  @doc """
  Starts the built-in local bus transport and joins `#thedraw` with a welcome
  banner so the UI is immediately alive on launch.
  """
  def boot_local_bus do
    case Transport.lookup("bus") do
      {:ok, _} ->
        :ok

      :error ->
        {:ok, pid} = Transport.start_transport(Loopback, id: "bus", nick: "sERFR97")
        Loopback.join(pid, "#thedraw")

        Commands.execute_input(
          "/echo $BANNER %B%K11Welcome to Bex 0.1.0%K%B — Elixir/OTP + ExRatatui modular cockpit"
        )

        Commands.execute_input(
          "/echo $BANNER Try %K09/theme bitchx%K | %K09/theme bx%K | %K09/theme splash3%K | %K09/window split%K | %K09/demo start 20%K | %K09/server irc.libera.chat +6697%K"
        )

        Windows.switch_to(2)
        :ok
    end
  end

  @doc "Runs `~/.config/bex/bexrc`: one command per line, `#` comments."
  def run_rc(path \\ Path.expand("~/.config/bex/bexrc")) do
    if File.regular?(path) do
      path
      |> File.read!()
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
      |> Enum.each(&Commands.execute_input/1)
    end

    :ok
  end

  @doc "Launcher arguments become a `/server` command: `bex irc.libera.chat +6697 mynick`."
  def run_args(args) do
    case String.trim(args) do
      "" -> :ok
      a -> Commands.execute_input("/server " <> a)
    end
  end
end
