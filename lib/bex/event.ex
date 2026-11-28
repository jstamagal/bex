defmodule Bex.Event do
  @moduledoc """
  Protocol-agnostic normalized event struct flowing over `Bex.Bus`.

  Every transport (`Bex.Transport.IRC`, `Bex.Transport.ACP`,
  `Bex.Transport.Loopback`, future Discord/Telegram bridges, etc.) translates its wire
  protocol into `%Bex.Event{}` and publishes it onto `Bex.Bus`.

  Protocol detail rides in `tags` (IRCv3 message tags) and `meta`.
  `causation_id` and `hops` name the event a hook was handling when this one
  was made: such an event gets `causation_id: cause.id, hops: cause.hops + 1,
  origin: :hook`. `Bex.Hooks` drops events past its hop limit, so hooks
  cannot loop forever.

  The cause comes from the `:cause` attribute, else from the `:bex_cause`
  key in the calling process's dictionary (set by `Bex.Hooks` while a hook
  runs, and carried into transports by `Bex.Transport.dispatch/3`).
  """

  @type event_type ::
          :privmsg
          | :notice
          | :action
          | :join
          | :part
          | :quit
          | :nick
          | :kick
          | :topic
          | :names
          | :mode
          | :server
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
          tags: map(),
          origin: :remote | :local | :hook,
          causation_id: integer() | nil,
          hops: non_neg_integer(),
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
    tags: %{},
    origin: :remote,
    causation_id: nil,
    hops: 0,
    timestamp: nil
  ]

  @spec new(keyword()) :: t()
  def new(attrs) when is_list(attrs) do
    {cause, attrs} = Keyword.pop(attrs, :cause, Process.get(:bex_cause))

    attrs =
      case cause do
        %__MODULE__{id: id, hops: h} ->
          attrs |> Keyword.put(:causation_id, id) |> Keyword.put(:hops, h + 1) |> Keyword.put(:origin, :hook)

        _ ->
          attrs
      end

    attrs =
      attrs
      |> Keyword.put_new(:id, System.unique_integer([:monotonic, :positive]))
      |> Keyword.put_new(:timestamp, DateTime.utc_now())
      |> Keyword.put_new(:protocol, :system)
      |> Keyword.put_new(:transport_id, "local")

    attrs = if attrs[:timestamp] == nil, do: Keyword.put(attrs, :timestamp, DateTime.utc_now()), else: attrs

    struct!(__MODULE__, attrs)
  end
end
