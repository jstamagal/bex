defmodule Bex do
  @moduledoc """
  Bex — Modular Elixir/OTP + ExRatatui BitchX-style IRC & future ACP cockpit.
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
end
