defmodule Bex.Store do
  @moduledoc """
  Owns ETS tables for shared mutable client state (palette, FSET templates,
  /ON hooks, /ALIAS commands, /SET variables) so 50+ concurrent transports and
  script processes can read O(1) without bottlenecking a GenServer.
  """

  use GenServer

  @fset_table :bex_fset
  @palette_table :bex_palette
  @hooks_table :bex_hooks
  @aliases_table :bex_aliases
  @vars_table :bex_vars
  @nicks_table :bex_transport_nicks
  @pastes_table :bex_pastes

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    create_table(@fset_table, :set)
    create_table(@palette_table, :set)
    create_table(@hooks_table, :ordered_set)
    create_table(@aliases_table, :set)
    create_table(@vars_table, :set)
    create_table(@nicks_table, :set)
    create_table(@pastes_table, :set)
    :persistent_term.put({Bex, :stats}, :counters.new(2, [:write_concurrency]))

    load_defaults()
    load_theme("bx")

    {:ok, %{theme: "bx"}}
  end

  defp create_table(name, type) do
    if :ets.whereis(name) == :undefined do
      :ets.new(name, [type, :public, :named_table, read_concurrency: true, write_concurrency: true])
    end
  end

  # --- Kept pastes and clipboard images (Bex.Pastes) ---

  @doc """
  Keep `value` as the next paste of `kind` (`:text` or `:image`) and return
  its number, counted from 1 for the life of the VM, so a line recalled from
  history still finds what its marker names.
  """
  @spec keep_paste(:text | :image, term()) :: pos_integer()
  def keep_paste(kind, value) when kind in [:text, :image] do
    n = :ets.update_counter(@pastes_table, {:count, kind}, 1, {{:count, kind}, 0})
    :ets.insert(@pastes_table, {{kind, n}, value})
    n
  end

  @spec paste(:text | :image, pos_integer()) :: term() | nil
  def paste(kind, n) do
    case :ets.lookup(@pastes_table, {kind, n}) do
      [{_, value}] -> value
      [] -> nil
    end
  end

  # --- FSET & Palette ---

  @doc "Bump a stats counter: `:frames` (TUI renders) or `:lines` (lines appended to windows)."
  def bump(which) do
    case :persistent_term.get({Bex, :stats}, nil) do
      nil -> :ok
      ref -> :counters.add(ref, stat_idx(which), 1)
    end
  end

  def stats do
    case :persistent_term.get({Bex, :stats}, nil) do
      nil -> %{frames: 0, lines: 0}
      ref -> %{frames: :counters.get(ref, 1), lines: :counters.get(ref, 2)}
    end
  end

  defp stat_idx(:frames), do: 1
  defp stat_idx(:lines), do: 2

  @spec put_fset(String.t(), String.t()) :: :ok
  def put_fset(name, value) when is_binary(name) and is_binary(value) do
    key = String.upcase(String.trim(name))
    val = unquote_val(value)
    :ets.insert(@fset_table, {key, val})

    case key do
      "PALETTE_" <> slot_str ->
        with {slot, ""} <- Integer.parse(slot_str),
             {:ok, rgb} <- parse_hex(val) do
          :ets.insert(@palette_table, {slot, rgb})
        end

      _ ->
        :ok
    end

    :ok
  end

  @spec get_fset(String.t(), String.t()) :: String.t()
  def get_fset(name, default \\ "") do
    key = String.upcase(name)

    case :ets.lookup(@fset_table, key) do
      [{^key, val}] -> val
      [] -> default
    end
  end

  @spec list_fsets() :: [{String.t(), String.t()}]
  def list_fsets do
    @fset_table |> :ets.tab2list() |> Enum.sort_by(&elem(&1, 0))
  end

  @spec palette_rgb(integer()) :: {:rgb, 0..255, 0..255, 0..255} | nil
  def palette_rgb(slot) when is_integer(slot) do
    case :ets.lookup(@palette_table, slot) do
      [{^slot, rgb}] -> rgb
      [] -> nil
    end
  end

  @spec role_color(String.t()) :: {:rgb, 0..255, 0..255, 0..255} | nil
  def role_color(role_name) do
    val = get_fset(role_name, "") |> String.trim()

    cond do
      val == "" ->
        nil

      String.starts_with?(val, "#") ->
        case parse_hex(val) do
          {:ok, rgb} -> rgb
          :error -> nil
        end

      true ->
        case Integer.parse(val) do
          {slot, ""} -> palette_rgb(slot)
          _ -> nil
        end
    end
  end

  # --- Themes ---

  # User dirs first, so a user theme overrides a shipped one of the same name.
  defp theme_dirs do
    home = System.get_env("HOME", ".")
    [Path.join(home, ".config/bex/themes"), Path.join(home, ".js/themes"), Path.join(priv_dir(), "defaults/themes")]
  end

  @spec available_themes() :: [String.t()]
  def available_themes do
    theme_dirs()
    |> Enum.flat_map(fn dir ->
      case File.ls(dir) do
        {:ok, files} -> Enum.filter(files, &File.regular?(Path.join(dir, &1)))
        _ -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @spec load_defaults() :: :ok
  def load_defaults do
    path = Path.join(priv_dir(), "defaults/fset")
    load_fset_file(path)
  end

  @spec load_theme(String.t()) :: :ok | {:error, String.t()}
  def load_theme(name) do
    clean = name |> String.trim() |> String.downcase()
    path = theme_dirs() |> Enum.map(&Path.join(&1, clean)) |> Enum.find(&File.regular?/1)

    if path && not String.contains?(clean, "/") do
      load_defaults()
      load_fset_file(path)
      set_var("THEME", clean)
      if Process.whereis(Bex.Windows), do: Bex.Windows.invalidate_styles()
      Bex.Bus.notify_ui({:theme_changed, clean})
      :ok
    else
      {:error, "unknown theme #{inspect(clean)}; available: #{Enum.join(available_themes(), ", ")}"}
    end
  end

  @spec load_fset_file(String.t()) :: :ok | {:error, term()}
  def load_fset_file(path) do
    case File.read(path) do
      {:ok, content} ->
        content
        |> String.split("\n")
        |> Enum.each(fn line ->
          trimmed = String.trim(line)

          cond do
            trimmed == "" or String.starts_with?(trimmed, "#") ->
              :ok

            String.starts_with?(String.downcase(trimmed), "fset ") ->
              rest = String.trim_leading(String.slice(trimmed, 5..-1//1))

              case String.split(rest, ~r/\s+/, parts: 2) do
                [k, v] -> put_fset(k, v)
                [k] -> put_fset(k, "")
                _ -> :ok
              end

            true ->
              :ok
          end
        end)

        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # --- Variables (/SET) ---

  @spec set_var(String.t(), String.t()) :: :ok
  def set_var(key, val) do
    :ets.insert(@vars_table, {String.upcase(key), to_string(val)})
    :ok
  end

  @spec get_var(String.t(), String.t()) :: String.t()
  def get_var(key, default \\ "") do
    k = String.upcase(key)

    case :ets.lookup(@vars_table, k) do
      [{^k, val}] -> val
      [] -> default
    end
  end

  @spec list_vars() :: [{String.t(), String.t()}]
  def list_vars do
    @vars_table |> :ets.tab2list() |> Enum.sort_by(&elem(&1, 0))
  end

  # --- Own nick per transport (highlight matching) ---

  @spec put_transport_nick(String.t(), String.t()) :: :ok
  def put_transport_nick(transport_id, nick) do
    :ets.insert(@nicks_table, {transport_id, nick})
    :ok
  end

  @spec transport_nick(String.t()) :: String.t() | nil
  def transport_nick(transport_id) do
    case :ets.lookup(@nicks_table, transport_id) do
      [{_, nick}] -> nick
      [] -> nil
    end
  end

  # --- Aliases (/ALIAS) ---

  @spec put_alias(String.t(), String.t()) :: :ok
  def put_alias(name, body) do
    :ets.insert(@aliases_table, {String.downcase(name), body})
    :ok
  end

  @spec get_alias(String.t()) :: {:ok, String.t()} | :error
  def get_alias(name) do
    k = String.downcase(name)

    case :ets.lookup(@aliases_table, k) do
      [{^k, body}] -> {:ok, body}
      [] -> :error
    end
  end

  @spec list_aliases() :: [{String.t(), String.t()}]
  def list_aliases do
    @aliases_table |> :ets.tab2list() |> Enum.sort_by(&elem(&1, 0))
  end

  # --- Hooks (/ON) ---
  # Keyed {serial, id} in an ordered_set, so tab2list is run order: serial,
  # then creation. `body` is a command line; `fun` (Elixir callers) gets the
  # event and returns {:cont, ev} | {:halt, ev}.

  @spec put_hook(atom(), String.t() | nil, boolean(), String.t() | nil, keyword()) :: pos_integer()
  def put_hook(event_type, pattern, suppress?, body, opts \\ []) do
    id = System.unique_integer([:monotonic, :positive])
    serial = Keyword.get(opts, :serial, 0)
    pattern = if pattern in [nil, "", "*"], do: nil, else: pattern

    hook = %{
      id: id,
      type: event_type,
      serial: serial,
      pattern: pattern,
      suppress?: suppress?,
      body: body,
      fun: Keyword.get(opts, :fun)
    }

    :ets.insert(@hooks_table, {{serial, id}, hook})
    id
  end

  @spec delete_hook(integer()) :: :ok | {:error, :not_found}
  def delete_hook(id) do
    case :ets.select_delete(@hooks_table, [{{{:_, id}, :_}, [], [true]}]) do
      0 -> {:error, :not_found}
      _ -> :ok
    end
  end

  @spec delete_hooks(atom(), String.t() | :all) :: non_neg_integer()
  def delete_hooks(event_type, pattern) do
    keys =
      for {key, h} <- :ets.tab2list(@hooks_table),
          h.type == event_type and (pattern == :all or h.pattern == pattern),
          do: key

    Enum.each(keys, &:ets.delete(@hooks_table, &1))
    length(keys)
  end

  @spec list_hooks() :: [map()]
  def list_hooks do
    for {_, h} <- :ets.tab2list(@hooks_table), do: h
  end

  @spec hooks?() :: boolean()
  def hooks?, do: :ets.first(@hooks_table) != :"$end_of_table"

  @spec parse_hex(String.t()) :: {:ok, {:rgb, 0..255, 0..255, 0..255}} | :error
  def parse_hex("#" <> <<r::binary-size(2), g::binary-size(2), b::binary-size(2)>>) do
    with {ri, ""} <- Integer.parse(r, 16),
         {gi, ""} <- Integer.parse(g, 16),
         {bi, ""} <- Integer.parse(b, 16) do
      {:ok, {:rgb, ri, gi, bi}}
    else
      _ -> :error
    end
  end

  def parse_hex(_), do: :error

  defp unquote_val("\"\""), do: ""

  defp unquote_val(v) do
    if String.length(v) >= 2 and String.starts_with?(v, "\"") and String.ends_with?(v, "\"") do
      String.slice(v, 1..-2//1)
    else
      v
    end
  end

  defp priv_dir do
    case :code.priv_dir(:bex) do
      {:error, _} -> Path.expand("../../priv", __DIR__)
      dir -> List.to_string(dir)
    end
  end
end
