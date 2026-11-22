defmodule Bex.Windows do
  @moduledoc """
  ircII-style multi-window manager.

  Window `1` is always the Status/Console window. Joining a channel or opening
  a query binds a window `{transport_id, target}` with its own bounded
  scrollback ring buffer, scroll offset, topic, nicklist, and unread activity
  flag. Supports single-pane or horizontal split (`/window split`).
  """

  use GenServer

  alias Bex.Bus
  alias Bex.Format

  @max_scrollback 5_000

  defmodule Window do
    @type t :: %__MODULE__{
            refnum: pos_integer(),
            name: String.t(),
            transport_id: String.t(),
            target: String.t() | nil,
            topic: String.t(),
            nicks: [String.t()],
            lines: :queue.queue(String.t()),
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
      lines: :queue.new(),
      line_count: 0,
      scroll_offset: 0,
      activity: :none
    ]
  end

  defstruct windows: %{},
            active: 1,
            split: nil

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  # --- Public API ---

  def snapshot, do: GenServer.call(__MODULE__, :snapshot)
  def active_window, do: GenServer.call(__MODULE__, :active_window)
  def list_windows, do: GenServer.call(__MODULE__, :list_windows)

  def append(refnum, formatted_markup) when is_integer(refnum) do
    GenServer.cast(__MODULE__, {:append_ref, refnum, formatted_markup})
  end

  def append_target(transport_id, target, formatted_markup) do
    GenServer.cast(__MODULE__, {:append_target, transport_id, target, formatted_markup})
  end

  def append_active(formatted_markup) do
    GenServer.cast(__MODULE__, {:append_active, formatted_markup})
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

  # --- GenServer Callbacks ---

  @impl true
  def init(_opts) do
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
  def handle_call(:snapshot, _from, state) do
    active_win = Map.fetch!(state.windows, state.active)
    split_win = if state.split, do: Map.get(state.windows, state.split), else: nil

    activity_refs =
      state.windows
      |> Map.values()
      |> Enum.filter(fn w -> w.refnum != state.active and w.refnum != state.split and w.activity != :none end)
      |> Enum.map(& &1.refnum)
      |> Enum.sort()

    snap = %{
      active: to_view(active_win),
      split: if(split_win, do: to_view(split_win), else: nil),
      window_count: map_size(state.windows),
      refnums: state.windows |> Map.keys() |> Enum.sort(),
      activity_refs: activity_refs
    }

    {:reply, snap, state}
  end

  def handle_call(:active_window, _from, state) do
    {:reply, Map.fetch!(state.windows, state.active), state}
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
        Bus.notify_ui(:windows_changed)
        {:reply, ref, state}

      ref ->
        state = if focus?, do: activate(state, ref), else: state
        Bus.notify_ui(:windows_changed)
        {:reply, ref, state}
    end
  end

  def handle_call({:switch_to, refnum}, _from, state) do
    if Map.has_key?(state.windows, refnum) do
      state = activate(state, refnum)
      Bus.notify_ui(:windows_changed)
      {:reply, :ok, state}
    else
      {:reply, {:error, :no_such_window}, state}
    end
  end

  def handle_call(:next_window, _from, state) do
    refs = state.windows |> Map.keys() |> Enum.sort()
    idx = Enum.find_index(refs, &(&1 == state.active)) || 0
    next_ref = Enum.at(refs, rem(idx + 1, length(refs)))
    state = activate(state, next_ref)
    Bus.notify_ui(:windows_changed)
    {:reply, next_ref, state}
  end

  def handle_call(:prev_window, _from, state) do
    refs = state.windows |> Map.keys() |> Enum.sort()
    idx = Enum.find_index(refs, &(&1 == state.active)) || 0
    prev_ref = Enum.at(refs, rem(idx - 1 + length(refs), length(refs)))
    state = activate(state, prev_ref)
    Bus.notify_ui(:windows_changed)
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

    state = %{state | windows: Map.put(state.windows, ref, win)} |> activate(ref)
    Bus.notify_ui(:windows_changed)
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
        state = %{state | windows: windows, active: active, split: split}
        Bus.notify_ui(:windows_changed)
        {:reply, :ok, state}
    end
  end

  def handle_call({:toggle_split, ref_opt}, _from, state) do
    cond do
      is_integer(ref_opt) and Map.has_key?(state.windows, ref_opt) and ref_opt != state.active ->
        state = %{state | split: ref_opt}
        Bus.notify_ui(:windows_changed)
        {:reply, {:ok, ref_opt}, state}

      state.split != nil and ref_opt == nil ->
        state = %{state | split: nil}
        Bus.notify_ui(:windows_changed)
        {:reply, {:ok, nil}, state}

      true ->
        other =
          state.windows
          |> Map.keys()
          |> Enum.sort()
          |> Enum.find(&(&1 != state.active))

        if other do
          state = %{state | split: other}
          Bus.notify_ui(:windows_changed)
          {:reply, {:ok, other}, state}
        else
          {:reply, {:error, :need_two_windows}, state}
        end
    end
  end

  def handle_call(:unsplit, _from, state) do
    state = %{state | split: nil}
    Bus.notify_ui(:windows_changed)
    {:reply, :ok, state}
  end

  def handle_call(:clear_active, _from, state) do
    windows =
      Map.update!(state.windows, state.active, fn w ->
        %{w | lines: :queue.new(), line_count: 0, scroll_offset: 0}
      end)

    Bus.notify_ui(:windows_changed)
    {:reply, :ok, %{state | windows: windows}}
  end

  def handle_call({:rename_active, name}, _from, state) do
    windows = Map.update!(state.windows, state.active, fn w -> %{w | name: name} end)
    Bus.notify_ui(:windows_changed)
    {:reply, :ok, %{state | windows: windows}}
  end

  def handle_call({:bind_active, transport_id, target}, _from, state) do
    windows =
      Map.update!(state.windows, state.active, fn w ->
        %{w | transport_id: transport_id, target: target, name: target || w.name}
      end)

    Bus.notify_ui(:windows_changed)
    {:reply, :ok, %{state | windows: windows}}
  end

  @impl true
  def handle_cast({:append_ref, refnum, markup}, state) do
    target_ref = if Map.has_key?(state.windows, refnum), do: refnum, else: 1
    state = push_line(state, target_ref, markup)
    Bus.notify_ui(:windows_changed)
    {:noreply, state}
  end

  def handle_cast({:append_active, markup}, state) do
    state = push_line(state, state.active, markup)
    Bus.notify_ui(:windows_changed)
    {:noreply, state}
  end

  def handle_cast({:append_target, _transport_id, nil, markup}, state) do
    state = push_line(state, 1, markup)
    Bus.notify_ui(:windows_changed)
    {:noreply, state}
  end

  def handle_cast({:append_target, transport_id, target, markup}, state) do
    {ref, state} =
      case find_refnum(state.windows, transport_id, target) do
        nil ->
          r = next_free_refnum(state.windows)
          win = %Window{refnum: r, name: target, transport_id: transport_id, target: target}
          {r, %{state | windows: Map.put(state.windows, r, win)}}

        r ->
          {r, state}
      end

    state = push_line(state, ref, markup)
    Bus.notify_ui(:windows_changed)
    {:noreply, state}
  end

  def handle_cast({:set_topic, transport_id, target, topic}, state) do
    case find_refnum(state.windows, transport_id, target) do
      nil ->
        {:noreply, state}

      ref ->
        windows = Map.update!(state.windows, ref, fn w -> %{w | topic: topic} end)
        Bus.notify_ui(:windows_changed)
        {:noreply, %{state | windows: windows}}
    end
  end

  def handle_cast({:set_nicks, transport_id, target, nicks}, state) do
    case find_refnum(state.windows, transport_id, target) do
      nil ->
        {:noreply, state}

      ref ->
        windows = Map.update!(state.windows, ref, fn w -> %{w | nicks: Enum.uniq(nicks)} end)
        Bus.notify_ui(:windows_changed)
        {:noreply, %{state | windows: windows}}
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

        Bus.notify_ui(:windows_changed)
        {:noreply, %{state | windows: windows}}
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

        Bus.notify_ui(:windows_changed)
        {:noreply, %{state | windows: windows}}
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

    Bus.notify_ui(:windows_changed)
    {:noreply, %{state | windows: windows}}
  end

  def handle_cast(:scroll_bottom, state) do
    windows = Map.update!(state.windows, state.active, fn w -> %{w | scroll_offset: 0} end)
    Bus.notify_ui(:windows_changed)
    {:noreply, %{state | windows: windows}}
  end

  # --- Helpers ---

  defp push_line(state, ref, markup) do
    windows =
      Map.update!(state.windows, ref, fn w ->
        q = :queue.in(markup, w.lines)

        {q, count} =
          if w.line_count >= @max_scrollback do
            {_, q2} = :queue.out(q)
            {q2, @max_scrollback}
          else
            {q, w.line_count + 1}
          end

        scroll_offset = if w.scroll_offset > 0, do: min(w.scroll_offset + 1, count), else: 0

        activity =
          if ref == state.active or ref == state.split do
            :none
          else
            :activity
          end

        %{w | lines: q, line_count: count, scroll_offset: scroll_offset, activity: activity}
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

  defp to_view(%Window{} = w) do
    %{
      refnum: w.refnum,
      name: w.name,
      transport_id: w.transport_id,
      target: w.target,
      topic: w.topic,
      nicks: w.nicks,
      line_count: w.line_count,
      scroll_offset: w.scroll_offset,
      activity: w.activity,
      lines: w.lines |> :queue.to_list() |> Enum.map(&Format.to_line/1)
    }
  end
end
