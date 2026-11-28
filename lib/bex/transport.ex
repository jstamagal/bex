defmodule Bex.Transport do
  @moduledoc """
  Protocol-agnostic transport behaviour & runtime registry.

  IRC (`Bex.Transport.IRC`) and ACP agents (`Bex.Transport.ACP`) implement
  this contract. Future transports (Discord/Telegram/WhatsApp bridges,
  or an embedded IRC agent bus) implement the same behaviour and publish
  `%Bex.Event{}` structs onto `Bex.Bus` without touching UI or window code.
  """

  @registry Bex.Transport.Registry
  @supervisor Bex.Transport.Supervisor

  @callback start_link(keyword()) :: GenServer.on_start()
  @callback send_msg(pid(), target :: String.t(), text :: String.t()) :: :ok | {:error, term()}
  @callback send_action(pid(), target :: String.t(), text :: String.t()) :: :ok | {:error, term()}
  @callback join(pid(), channel :: String.t()) :: :ok | {:error, term()}
  @callback part(pid(), channel :: String.t(), reason :: String.t()) :: :ok | {:error, term()}
  @callback set_nick(pid(), nick :: String.t()) :: :ok | {:error, term()}
  @callback set_topic(pid(), channel :: String.t(), topic :: String.t()) :: :ok | {:error, term()}
  @callback raw(pid(), line :: String.t()) :: :ok | {:error, term()}
  @callback info(pid()) :: map()
  @callback disconnect(pid(), reason :: String.t()) :: :ok

  def registry_spec do
    Registry.child_spec(keys: :unique, name: @registry)
  end

  def supervisor_spec do
    {DynamicSupervisor, strategy: :one_for_one, name: @supervisor}
  end

  def via(id) when is_binary(id), do: {:via, Registry, {@registry, id}}

  @spec start_transport(module(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start_transport(module, opts) when is_atom(module) and is_list(opts) do
    id = Keyword.fetch!(opts, :id)
    spec = %{id: {module, id}, start: {module, :start_link, [opts]}, restart: :temporary}
    DynamicSupervisor.start_child(@supervisor, spec)
  end

  @spec lookup(String.t()) :: {:ok, {module(), pid()}} | :error
  def lookup(id) when is_binary(id) do
    case Registry.lookup(@registry, id) do
      [{pid, module}] -> {:ok, {module, pid}}
      [] -> :error
    end
  end

  @spec list() :: [{String.t(), module(), pid()}]
  def list do
    Registry.select(@registry, [{{:"$1", :"$2", :"$3"}, [], [{{:"$1", :"$3", :"$2"}}]}])
    |> Enum.sort_by(&elem(&1, 0))
  end

  @doc """
  `GenServer.call/2` for transport API functions. While a hook runs, the
  event it handles (`:bex_cause` in the process dictionary) rides along, and
  the transport's `{:bex_cause, cause, msg}` clause puts it back with
  `with_cause/2`, so events the transport makes carry the causation chain.
  """
  def call(pid, msg) do
    case Process.get(:bex_cause) do
      nil -> GenServer.call(pid, msg)
      cause -> GenServer.call(pid, {:bex_cause, cause, msg})
    end
  end

  def with_cause(cause, fun) do
    Process.put(:bex_cause, cause)

    try do
      fun.()
    after
      Process.delete(:bex_cause)
    end
  end

  @doc "True for IRC channel names (`#`, `&`, `!`, `+` prefixes)."
  def channel?(<<c, _::binary>>) when c in [?#, ?&, ?!, ?+], do: true
  def channel?(_), do: false

  @spec dispatch(String.t(), atom(), list()) :: term()
  def dispatch(id, fun, args) do
    case lookup(id) do
      {:ok, {mod, pid}} -> apply(mod, fun, [pid | args])
      :error -> {:error, {:unknown_transport, id}}
    end
  end

  @spec stop(String.t(), String.t()) :: :ok | {:error, term()}
  def stop(id, reason \\ "Leaving") do
    case lookup(id) do
      {:ok, {mod, pid}} ->
        mod.disconnect(pid, reason)
        DynamicSupervisor.terminate_child(@supervisor, pid)
        :ok

      :error ->
        {:error, {:unknown_transport, id}}
    end
  end
end
