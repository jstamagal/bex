defmodule Bex.Bus do
  @moduledoc """
  Lock-free OTP `Registry`-backed event bus.

  Topics:
    * `:events` — all `%Bex.Event{}` emitted by transports and core
    * `:ui` — UI invalidation / redraw notifications (`:windows_changed`, `:theme_changed`, etc.)
  """

  @registry Bex.Bus.Registry

  def child_spec(_opts) do
    Registry.child_spec(keys: :duplicate, name: @registry)
  end

  @spec subscribe(term()) :: {:ok, pid()} | {:error, {:already_registered, pid()}}
  def subscribe(topic) do
    Registry.register(@registry, topic, [])
  end

  @spec publish(term(), term()) :: :ok
  def publish(topic, payload) do
    Registry.dispatch(@registry, topic, fn entries ->
      for {pid, _} <- entries do
        send(pid, {:bex_bus, topic, payload})
      end
    end)

    :ok
  end

  @spec emit_event(Bex.Event.t()) :: :ok
  def emit_event(%Bex.Event{} = event), do: publish(:events, event)

  @spec notify_ui(term()) :: :ok
  def notify_ui(msg), do: publish(:ui, msg)
end
