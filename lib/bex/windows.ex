defmodule Bex.Windows do
  @moduledoc """
  ircII-style multi-window manager.

  Window `1` is always the Status/Console window. Joining a channel or opening
  a query binds a window `{transport_id, target}` with its own bounded
  5,000-line O(1)-indexed ring buffer, pre-formatted `ExRatatui.Text.Line`
  entries (lazily invalidated on theme/fset changes), scroll offset, topic,
  nicklist, and unread activity flag.

  Coalesces UI notifications via a `dirty?` flag and serves viewport-sized
  snapshots so render and cross-process copy cost is strictly O(terminal rows),
  independent of scrollback depth and concurrent agent count.
  """

  use GenServer

  alias Bex.Bus
  alias Bex.Format
  alias Bex.Store
  alias ExRatatui.Text.{Line, Span}

  @max_scrollback 5_000

  defmodule Window do
    @type entry :: {String.t(), Line.t(), non_neg_integer(), non_neg_integer()}

    @type t :: %__MODULE__{
            refnum: pos_integer(),
            name: String.t(),
            transport_id: String.t(),
            target: String.t() | nil,
            topic: String.t(),
            nicks: [String.t()],
            entries: %{optional(non_neg_integer()) => entry()},
            head: non_neg_integer(),
            tail: non_neg_integer(),
            line_count: non_neg_integer(),
            scroll_offset: non_neg_integer(),
            activity: :none | :activity | :highlight
          }

    defstruct [
      :refnum,
      :name,
      transport_id: "bus",
      target: nil,
      topic: "",
      nicks: [],
      entries: %{},
      head: 0,
      tail: 0,
      line_count: 0,
      scroll_offset: 0,
      activity: :none
    ]
  end

  defstruct windows: %{},
            active: 1,
            split: nil,
            dirty?: false,
            theme_version: 0

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  # --- Public API ---

  @spec snapshot(pos_integer(), pos_integer()) :: map()
  def snapshot(height \\ 40, width \\ 120) do
    GenServer.call(__MODULE__, {:snapshot, max(1, height), max(1, width)})
  end

  def active_window, do: GenServer.call(__MODULE__, :active_window)
  def list_windows, do: GenServer.call(__MODULE__, :list_windows)

  def append(refnum, formatted_markup) when is_integer(refnum) do
    GenServer.cast(__MODULE__, {:append_ref, refnum, formatted_markup})
  end

  @doc """
  Append to the window bound to `{transport_id, target}` (made if missing;
  `nil` target is status). `level` marks an unseen window: `nil` leaves its
  flag alone, `:activity` raises it, `:highlight` raises it to highlight.
  """
  def append_target(transport_id, target, formatted_markup, level \\ :activity) do
    GenServer.cast(__MODULE__, {:append_target, transport_id, target, formatted_markup, level})
  end

  def append_active(formatted_markup, level \\ nil) do
    GenServer.cast(__MODULE__, {:append_active, formatted_markup, level})
  end

  @doc "Append to the active window unless it is status (for lines already sent to status)."
  def append_active_not_status(formatted_markup) do
    GenServer.cast(__MODULE__, {:append_active_not_status, formatted_markup})
  end

  @doc """
  Quit/nick lines: append to every window of `transport_id` whose nicklist
  has `nick` (status when none does), then `:remove` the nick or
  `{:rename, new}` it there.
  """
  def member_line(transport_id, nick, formatted_markup, op) do
    GenServer.cast(__MODULE__, {:member_line, transport_id, nick, formatted_markup, op})
  end

  def ensure_target(transport_id, target, opts \\ []) do
    GenServer.call(__MODULE__, {:ensure_target, transport_id, target, opts})
  end

  def set_topic(transport_id, target, topic) do
    GenServer.cast(__MODULE__, {:set_topic, transport_id, target, topic})
  end

  def set_nicks(transport_id, target, nicks) do
    GenServer.cast(__MODULE__, {:set_nicks, transport_id, target, nicks})
  end

  def add_nick(transport_id, target, nick) do
    GenServer.cast(__MODULE__, {:add_nick, transport_id, target, nick})
  end

  def remove_nick(transport_id, target, nick) do
    GenServer.cast(__MODULE__, {:remove_nick, transport_id, target, nick})
  end

  def switch_to(refnum) when is_integer(refnum), do: GenServer.call(__MODULE__, {:switch_to, refnum})
  def next_window, do: GenServer.call(__MODULE__, :next_window)
  def prev_window, do: GenServer.call(__MODULE__, :prev_window)
  def new_window(opts \\ []), do: GenServer.call(__MODULE__, {:new_window, opts})
  def kill_window(refnum \\ nil), do: GenServer.call(__MODULE__, {:kill_window, refnum})
  def toggle_split(refnum \\ nil), do: GenServer.call(__MODULE__, {:toggle_split, refnum})
  def unsplit, do: GenServer.call(__MODULE__, :unsplit)
  def clear_active, do: GenServer.call(__MODULE__, :clear_active)
  def rename_active(name), do: GenServer.call(__MODULE__, {:rename_active, name})
  def bind_active(transport_id, target), do: GenServer.call(__MODULE__, {:bind_active, transport_id, target})
  def scroll(delta), do: GenServer.cast(__MODULE__, {:scroll, delta})
  def scroll_bottom, do: GenServer.cast(__MODULE__, :scroll_bottom)
  def invalidate_styles, do: GenServer.call(__MODULE__, :invalidate_styles)

  @doc "Markup of the active window's lines containing `text` (case-insensitive), oldest first, at most `limit`."
  def lastlog(text, limit \\ 500), do: GenServer.call(__MODULE__, {:lastlog, text, limit})

  # --- GenServer Callbacks ---

  @impl true
  def init(_opts) do
    Bus.subscribe(:ui)

    status_win = %Window{
      refnum: 1,
      name: "status",
      transport_id: "bus",
      target: nil,
      topic: "Bex 0.1.0 — Modular Elixir/OTP + ExRatatui IRC/ACP Cockpit | /help"
    }

    {:ok, %__MODULE__{windows: %{1 => status_win}, active: 1, split: nil}}
  end

  @impl true
  def handle_info({:bex_bus, :ui, :theme_changed}, state) do
    {:noreply, %{state | theme_version: state.theme_version + 1}}
  end

  def handle_info({:bex_bus, :ui, {:theme_changed, _name}}, state) do
    {:noreply, %{state | theme_version: state.theme_version + 1}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def handle_call({:snapshot, height, width}, _from, state) do
    active_win = Map.fetch!(state.windows, state.active)
    split_win = if state.split, do: Map.get(state.windows, state.split), else: nil

    {active_h, split_h} =
      if split_win do
        top_h = max(1, div(height * 45, 100))
        bot_h = max(1, height - top_h - 1)
        {bot_h, top_h}
      else
        {height, 0}
      end

    {active_view, updated_active} = to_view(active_win, active_h, width, state.theme_version)
    windows = Map.put(state.windows, state.active, updated_active)

    {split_view, windows} =
      if split_win do
        {sv, updated_split} = to_view(split_win, split_h, width, state.theme_version)
        {sv, Map.put(windows, state.split, updated_split)}
      else
        {nil, windows}
      end

    activity_refs =
      windows
      |> Map.values()
      |> Enum.filter(fn w -> w.refnum != state.active and w.refnum != state.split and w.activity != :none end)
      |> Enum.map(& &1.refnum)
      |> Enum.sort()

    snap = %{
      active: active_view,
      split: split_view,
      window_count: map_size(windows),
      refnums: windows |> Map.keys() |> Enum.sort(),
      activity_refs: activity_refs
    }

    {:reply, snap, %{state | windows: windows, dirty?: false}}
  end

  def handle_call(:active_window, _from, state) do
    {:reply, Map.fetch!(state.windows, state.active), state}
  end

  def handle_call({:lastlog, text, limit}, _from, state) do
    w = Map.fetch!(state.windows, state.active)
    needle = String.downcase(text)

    hits =
      (w.tail - 1)..w.head//-1
      |> Stream.flat_map(fn idx ->
        case Map.fetch(w.entries, idx) do
          {:ok, {markup, _line, _len, _ver}} ->
            if needle == "" or String.contains?(String.downcase(Format.strip_codes(markup)), needle), do: [markup], else: []

          :error ->
            []
        end
      end)
      |> Enum.take(limit)
      |> Enum.reverse()

    {:reply, hits, state}
  end

  def handle_call(:list_windows, _from, state) do
    list =
      state.windows
      |> Map.values()
      |> Enum.sort_by(& &1.refnum)
      |> Enum.map(fn w ->
        %{
          refnum: w.refnum,
          name: w.name,
          transport_id: w.transport_id,
          target: w.target,
          lines: w.line_count,
          activity: w.activity
        }
      end)

    {:reply, list, state}
  end

  def handle_call({:ensure_target, transport_id, target, opts}, _from, state) do
    focus? = Keyword.get(opts, :focus?, false)

    case find_refnum(state.windows, transport_id, target) do
      nil ->
        ref = next_free_refnum(state.windows)

        win = %Window{
          refnum: ref,
          name: target,
          transport_id: transport_id,
          target: target,
          topic: ""
        }

        state = %{state | windows: Map.put(state.windows, ref, win)}
        state = if focus?, do: activate(state, ref), else: state
        {:reply, ref, mark_dirty(state)}

      ref ->
        state = if focus?, do: activate(state, ref), else: state
        {:reply, ref, mark_dirty(state)}
    end
  end

  def handle_call({:switch_to, refnum}, _from, state) do
    if Map.has_key?(state.windows, refnum) do
      state = activate(state, refnum) |> mark_dirty()
      {:reply, :ok, state}
    else
      {:reply, {:error, :no_such_window}, state}
    end
  end

  def handle_call(:next_window, _from, state) do
    refs = state.windows |> Map.keys() |> Enum.sort()
    idx = Enum.find_index(refs, &(&1 == state.active)) || 0
    next_ref = Enum.at(refs, rem(idx + 1, length(refs)))
    state = activate(state, next_ref) |> mark_dirty()
    {:reply, next_ref, state}
  end

  def handle_call(:prev_window, _from, state) do
    refs = state.windows |> Map.keys() |> Enum.sort()
    idx = Enum.find_index(refs, &(&1 == state.active)) || 0
    prev_ref = Enum.at(refs, rem(idx - 1 + length(refs), length(refs)))
    state = activate(state, prev_ref) |> mark_dirty()
    {:reply, prev_ref, state}
  end

  def handle_call({:new_window, opts}, _from, state) do
    ref = next_free_refnum(state.windows)
    active = Map.fetch!(state.windows, state.active)
    transport_id = Keyword.get(opts, :transport_id, active.transport_id)
    target = Keyword.get(opts, :target, nil)
    name = Keyword.get(opts, :name, target || "win#{ref}")

    win = %Window{
      refnum: ref,
      name: name,
      transport_id: transport_id,
      target: target
    }

    state = %{state | windows: Map.put(state.windows, ref, win)} |> activate(ref) |> mark_dirty()
    {:reply, ref, state}
  end

  def handle_call({:kill_window, ref_opt}, _from, state) do
    ref = ref_opt || state.active

    cond do
      ref == 1 ->
        {:reply, {:error, :cannot_kill_status}, state}

      not Map.has_key?(state.windows, ref) ->
        {:reply, {:error, :no_such_window}, state}

      true ->
        windows = Map.delete(state.windows, ref)
        split = if state.split == ref, do: nil, else: state.split
        active = if state.active == ref, do: 1, else: state.active
        state = %{state | windows: windows, active: active, split: split} |> mark_dirty()
        {:reply, :ok, state}
    end
  end

  def handle_call({:toggle_split, ref_opt}, _from, state) do
    cond do
      is_integer(ref_opt) and Map.has_key?(state.windows, ref_opt) and ref_opt != state.active ->
        {:reply, {:ok, ref_opt}, mark_dirty(%{state | split: ref_opt})}

      state.split != nil and ref_opt == nil ->
        {:reply, {:ok, nil}, mark_dirty(%{state | split: nil})}

      true ->
        other =
          state.windows
          |> Map.keys()
          |> Enum.sort()
          |> Enum.find(&(&1 != state.active))

        if other do
          {:reply, {:ok, other}, mark_dirty(%{state | split: other})}
        else
          {:reply, {:error, :need_two_windows}, state}
        end
    end
  end

  def handle_call(:unsplit, _from, state) do
    {:reply, :ok, mark_dirty(%{state | split: nil})}
  end

  def handle_call(:invalidate_styles, _from, state) do
    {:reply, :ok, %{state | theme_version: state.theme_version + 1}}
  end

  def handle_call(:clear_active, _from, state) do
    windows =
      Map.update!(state.windows, state.active, fn w ->
        %{w | entries: %{}, head: 0, tail: 0, line_count: 0, scroll_offset: 0}
      end)

    {:reply, :ok, mark_dirty(%{state | windows: windows})}
  end

  def handle_call({:rename_active, name}, _from, state) do
    windows = Map.update!(state.windows, state.active, fn w -> %{w | name: name} end)
    {:reply, :ok, mark_dirty(%{state | windows: windows})}
  end

  def handle_call({:bind_active, transport_id, target}, _from, state) do
    windows =
      Map.update!(state.windows, state.active, fn w ->
        %{w | transport_id: transport_id, target: target, name: target || w.name}
      end)

    {:reply, :ok, mark_dirty(%{state | windows: windows})}
  end

  @impl true
  def handle_cast({:append_ref, refnum, markup}, state) do
    target_ref = if Map.has_key?(state.windows, refnum), do: refnum, else: 1
    {:noreply, state |> push_line(target_ref, markup) |> mark_dirty()}
  end

  def handle_cast({:append_active, markup, level}, state) do
    {:noreply, state |> push_line(state.active, markup, level) |> mark_dirty()}
  end

  def handle_cast({:append_active_not_status, markup}, state) do
    state = if state.active == 1, do: state, else: push_line(state, state.active, markup, nil)
    {:noreply, mark_dirty(state)}
  end

  def handle_cast({:member_line, transport_id, nick, markup, op}, state) do
    clean = nick |> strip_nick_prefix() |> String.downcase()

    refs =
      for {ref, w} <- state.windows,
          w.transport_id == transport_id,
          Enum.any?(w.nicks, &(String.downcase(strip_nick_prefix(&1)) == clean)),
          do: ref

    state =
      case refs do
        [] -> push_line(state, 1, markup, nil)
        refs -> Enum.reduce(refs, state, &push_line(&2, &1, markup, nil))
      end

    windows =
      Enum.reduce(refs, state.windows, fn ref, acc ->
        Map.update!(acc, ref, fn w ->
          nicks =
            Enum.flat_map(w.nicks, fn n ->
              if String.downcase(strip_nick_prefix(n)) == clean do
                case op do
                  :remove -> []
                  {:rename, new} -> [String.replace_suffix(n, strip_nick_prefix(n), "") <> new]
                end
              else
                [n]
              end
            end)

          %{w | nicks: nicks}
        end)
      end)

    {:noreply, mark_dirty(%{state | windows: windows})}
  end

  def handle_cast({:append_target, _transport_id, nil, markup, level}, state) do
    {:noreply, state |> push_line(1, markup, level) |> mark_dirty()}
  end

  def handle_cast({:append_target, transport_id, target, markup, level}, state) do
    {ref, state} =
      case find_refnum(state.windows, transport_id, target) do
        nil ->
          r = next_free_refnum(state.windows)
          win = %Window{refnum: r, name: target, transport_id: transport_id, target: target}
          {r, %{state | windows: Map.put(state.windows, r, win)}}

        r ->
          {r, state}
      end

    {:noreply, state |> push_line(ref, markup, level) |> mark_dirty()}
  end

  def handle_cast({:set_topic, transport_id, target, topic}, state) do
    case find_refnum(state.windows, transport_id, target) do
      nil ->
        {:noreply, state}

      ref ->
        windows = Map.update!(state.windows, ref, fn w -> %{w | topic: topic} end)
        {:noreply, mark_dirty(%{state | windows: windows})}
    end
  end

  def handle_cast({:set_nicks, transport_id, target, nicks}, state) do
    case find_refnum(state.windows, transport_id, target) do
      nil ->
        {:noreply, state}

      ref ->
        windows = Map.update!(state.windows, ref, fn w -> %{w | nicks: Enum.uniq(nicks)} end)
        {:noreply, mark_dirty(%{state | windows: windows})}
    end
  end

  def handle_cast({:add_nick, transport_id, target, nick}, state) do
    case find_refnum(state.windows, transport_id, target) do
      nil ->
        {:noreply, state}

      ref ->
        windows =
          Map.update!(state.windows, ref, fn w ->
            if nick in w.nicks, do: w, else: %{w | nicks: w.nicks ++ [nick]}
          end)

        {:noreply, mark_dirty(%{state | windows: windows})}
    end
  end

  def handle_cast({:remove_nick, transport_id, target, nick}, state) do
    case find_refnum(state.windows, transport_id, target) do
      nil ->
        {:noreply, state}

      ref ->
        clean = strip_nick_prefix(nick)

        windows =
          Map.update!(state.windows, ref, fn w ->
            %{w | nicks: Enum.reject(w.nicks, fn n -> strip_nick_prefix(n) == clean end)}
          end)

        {:noreply, mark_dirty(%{state | windows: windows})}
    end
  end

  def handle_cast({:scroll, delta}, state) do
    windows =
      Map.update!(state.windows, state.active, fn w ->
        max_off = max(0, w.line_count - 1)
        next_off = w.scroll_offset + delta
        clamped = max(0, min(next_off, max_off))
        %{w | scroll_offset: clamped}
      end)

    {:noreply, mark_dirty(%{state | windows: windows})}
  end

  def handle_cast(:scroll_bottom, state) do
    windows = Map.update!(state.windows, state.active, fn w -> %{w | scroll_offset: 0} end)
    {:noreply, mark_dirty(%{state | windows: windows})}
  end

  # --- Helpers ---

  defp mark_dirty(%{dirty?: true} = state), do: state

  defp mark_dirty(%{dirty?: false} = state) do
    Bus.notify_ui(:windows_changed)
    %{state | dirty?: true}
  end

  defp push_line(state, ref, markup, level \\ :activity) do
    Store.bump(:lines)
    line = Format.to_line(markup)
    char_len = line_char_len(line)
    entry = {markup, line, char_len, state.theme_version}

    windows =
      Map.update!(state.windows, ref, fn w ->
        entries = Map.put(w.entries, w.tail, entry)
        new_tail = w.tail + 1

        {entries, new_head, count, dropped?} =
          if w.line_count >= @max_scrollback do
            {Map.delete(entries, w.head), w.head + 1, @max_scrollback, true}
          else
            {entries, w.head, w.line_count + 1, false}
          end

        # When scrolled up, pin viewport to the same historical lines unless
        # the ring evicted the oldest entry (in which case cap at max_off).
        scroll_offset =
          cond do
            w.scroll_offset == 0 -> 0
            dropped? -> min(w.scroll_offset, max(0, count - 1))
            true -> min(w.scroll_offset + 1, max(0, count - 1))
          end

        activity =
          cond do
            ref == state.active or ref == state.split -> :none
            level == :highlight -> :highlight
            level == :activity and w.activity == :none -> :activity
            true -> w.activity
          end

        %{
          w
          | entries: entries,
            head: new_head,
            tail: new_tail,
            line_count: count,
            scroll_offset: scroll_offset,
            activity: activity
        }
      end)

    %{state | windows: windows}
  end

  defp activate(state, ref) do
    windows = Map.update!(state.windows, ref, fn w -> %{w | activity: :none} end)
    split = if state.split == ref, do: state.active, else: state.split
    %{state | active: ref, split: split, windows: windows}
  end

  defp find_refnum(windows, transport_id, target) do
    down = String.downcase(target)

    windows
    |> Map.values()
    |> Enum.find_value(fn w ->
      if w.transport_id == transport_id and is_binary(w.target) and String.downcase(w.target) == down do
        w.refnum
      end
    end)
  end

  defp next_free_refnum(windows) do
    Stream.iterate(1, &(&1 + 1))
    |> Enum.find(&(not Map.has_key?(windows, &1)))
  end

  defp strip_nick_prefix(nick), do: Regex.replace(~r/^[@+%&~]+/, nick, "")

  # O(terminal rows): extracts only the visible window slice at scroll_offset
  # directly by integer index, lazily re-formatting only if theme_version changed.
  defp to_view(%Window{} = w, height, width, theme_version) do
    {visible_lines, updated_entries} =
      if w.line_count == 0 do
        {[Line.new([Span.new("")])], w.entries}
      else
        end_idx = max(w.head, w.tail - 1 - w.scroll_offset)
        collect_visible(w.entries, w.head, end_idx, height, width, theme_version, [], 0)
      end

    view = %{
      refnum: w.refnum,
      name: w.name,
      transport_id: w.transport_id,
      target: w.target,
      topic: w.topic,
      nicks: w.nicks,
      line_count: w.line_count,
      scroll_offset: w.scroll_offset,
      activity: w.activity,
      lines: visible_lines
    }

    {view, %{w | entries: updated_entries}}
  end

  defp collect_visible(entries, head, idx, _height, _width, _ver, acc, _used) when idx < head do
    {if(acc == [], do: [Line.new([Span.new("")])], else: acc), entries}
  end

  defp collect_visible(entries, head, idx, height, width, theme_version, acc, used) do
    case Map.fetch(entries, idx) do
      {:ok, {markup, cached_line, cached_len, ver}} ->
        {line, char_len, entries} =
          if ver == theme_version do
            {cached_line, cached_len, entries}
          else
            fresh = Format.to_line(markup)
            fresh_len = line_char_len(fresh)
            {fresh, fresh_len, Map.put(entries, idx, {markup, fresh, fresh_len, theme_version})}
          end

        rows = max(1, div(max(0, char_len - 1), width) + 1)

        if used + rows > height and acc != [] do
          {acc, entries}
        else
          collect_visible(entries, head, idx - 1, height, width, theme_version, [line | acc], used + rows)
        end

      :error ->
        collect_visible(entries, head, idx - 1, height, width, theme_version, acc, used)
    end
  end

  defp line_char_len(%Line{spans: spans}) do
    Enum.reduce(spans, 0, fn %Span{content: c}, acc -> acc + String.length(c) end)
  end
end
