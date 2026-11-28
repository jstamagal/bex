defmodule Bex.Event do
  @moduledoc """
  Protocol-agnostic normalized event struct flowing over `Bex.Bus`.

  Every transport (`Bex.Transport.IRC`, `Bex.Transport.ACP`,
  `Bex.Transport.Loopback`, future Discord/Telegram bridges, etc.) translates its wire
  protocol into `%Bex.Event{}` and publishes it onto `Bex.Bus`.
  """

  @type event_type ::
          :privmsg
          | :notice
          | :action
          | :join
          | :part
          | :quit
          | :nick
          | :topic
          | :names
          | :numeric
          | :connected
          | :disconnected
          | :system
          | :error
          | :raw

  @type t :: %__MODULE__{
          id: integer(),
          transport_id: String.t(),
          protocol: atom(),
          type: event_type(),
          source: String.t() | nil,
          hostmask: String.t() | nil,
          target: String.t() | nil,
          text: String.t(),
          meta: map(),
          timestamp: DateTime.t()
        }

  defstruct [
    :id,
    :transport_id,
    :protocol,
    :type,
    :source,
    :hostmask,
    :target,
    text: "",
    meta: %{},
    timestamp: nil
  ]

  @spec new(keyword()) :: t()
  def new(attrs) when is_list(attrs) do
    attrs =
      attrs
      |> Keyword.put_new(:id, System.unique_integer([:monotonic, :positive]))
      |> Keyword.put_new(:timestamp, DateTime.utc_now())
      |> Keyword.put_new(:protocol, :system)
      |> Keyword.put_new(:transport_id, "local")

    struct!(__MODULE__, attrs)
  end
end
