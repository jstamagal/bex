defmodule Bex.TUI.App do
  @moduledoc """
  `ExRatatui.App` implementing the canonical BitchX / `bitchtea` chrome layout:

      Row 0:     Header bar (server/nick/theme/clock)
      Row 1:     Topic bar ([channel] [+nt] topic ... N users)
      Row 2:     Heavy separator (━)
      Middle:    Full-width chat viewport (or split pane via /window split)
      Status-1:  Light separator (─)
      Status:    BitchX status bar ([Win] [nick] [target] [server] [Act: ...])
      Status+1:  Light separator (─)
      Bottom:    Custom grapheme-safe BitchX input band (2 rows, grows with
                 the text up to a third of the screen, scrolls to the cursor)

  Coalesces background `:windows_changed` notifications onto a 33ms (~30fps)
  pull timer while keeping direct keyboard input immediate, and requests
  strictly viewport-sized snapshots from `Bex.Windows`.
  """

  use ExRatatui.App

  alias ExRatatui.Event
  alias ExRatatui.Layout
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias ExRatatui.Widgets.Paragraph

  alias Bex.Bus
  alias Bex.Commands
  alias Bex.Format
  alias Bex.Pastes
  alias Bex.Store
  alias Bex.Transport
  alias Bex.TUI.Input
  alias Bex.Windows

  # Rows above and between the panes, not counting the input band.
  @bar_rows 6
  @input_min_rows 2
  @input_max_rows 12
  @refresh_ms 33

  defstruct input: Input.new(),
            snapshot: nil,
            clock: "00:00:00",
            frame_w: 100,
            frame_h: 30,
            snap_h: 0,
            refresh_pending?: false,
            stop_vm?: false

  @impl true
  def mount(opts) do
    Bus.subscribe(:ui)
    Process.send_after(self(), :clock_tick, 1_000)

    {w, h} =
      case Keyword.get(opts, :test_mode) do
        {tw, th} -> {tw, th}
        _ -> {100, 30}
      end

    state = %__MODULE__{
      input: Input.new(),
      frame_w: w,
      frame_h: h,
      clock: now_clock(),
      stop_vm?: Keyword.get(opts, :stop_vm?, false)
    }

    {:ok, pull_snapshot(state)}
  end

  @impl true
  def handle_info({:bex_bus, :ui, :windows_changed}, %{refresh_pending?: true} = state) do
    {:noreply, state, render?: false}
  end

  def handle_info({:bex_bus, :ui, :windows_changed}, %{refresh_pending?: false} = state) do
    Process.send_after(self(), :refresh_snapshot, @refresh_ms)
    {:noreply, %{state | refresh_pending?: true}, render?: false}
  end

  def handle_info(:refresh_snapshot, state) do
    {:noreply, pull_snapshot(%{state | refresh_pending?: false})}
  end

  def handle_info({:bex_bus, :ui, :theme_changed}, state) do
    {:noreply, pull_snapshot(%{state | refresh_pending?: false})}
  end

  def handle_info({:bex_bus, :ui, {:theme_changed, _name}}, state) do
    {:noreply, pull_snapshot(%{state | refresh_pending?: false})}
  end

  def handle_info({:sync_frame_size, w, h}, state) do
    if state.frame_w == w and state.frame_h == h and state.snap_h == chat_height(state) do
      {:noreply, state, render?: false}
    else
      {:noreply, pull_snapshot(%{state | frame_w: w, frame_h: h})}
    end
  end

  def handle_info({:clipboard_image, {:ok, marker}}, state) do
    {:noreply, %{state | input: Input.insert(state.input, marker)}}
  end

  def handle_info({:clipboard_image, {:error, line}}, state) do
    Windows.append_active(Format.expand(Store.get_fset("ERROR"), [Format.escape(line)]))
    {:noreply, state, render?: false}
  end

  def handle_info(:clock_tick, state) do
    Process.send_after(self(), :clock_tick, 1_000)
    {:noreply, %{state | clock: now_clock()}}
  end

  def handle_info(_other, state), do: {:noreply, state, render?: false}

  @impl true
  def handle_event(%Event.Key{kind: kind}, state) when kind not in ["press", "repeat", nil] do
    {:noreply, state, render?: false}
  end

  # Any key but Tab ends a Tab-completion cycle.
  def handle_event(%Event.Key{code: code} = k, state) do
    state = if code == "tab", do: state, else: %{state | input: Input.reset_tab(state.input)}
    key(k, state)
  end

  # Bracketed paste: the whole paste arrives as one event. A large one becomes
  # a `[paste #N …]` marker (Bex.Pastes). An empty paste is what a terminal
  # sends when the clipboard holds an image, so it reads the image instead.
  def handle_event(%Event.Paste{content: ""}, state) do
    read_clipboard_image()
    {:noreply, state, render?: false}
  end

  def handle_event(%Event.Paste{content: text}, state) do
    {:noreply, %{state | input: Input.paste(state.input, Pastes.for_input(text))}}
  end

  def handle_event(%Event.Mouse{kind: "scroll_up"}, state) do
    Windows.scroll(3)
    {:noreply, pull_snapshot(state)}
  end

  def handle_event(%Event.Mouse{kind: "scroll_down"}, state) do
    Windows.scroll(-3)
    {:noreply, pull_snapshot(state)}
  end

  def handle_event(%Event.Resize{width: w, height: h}, state) do
    state = %{state | frame_w: max(1, w), frame_h: max(1, h)}
    {:noreply, pull_snapshot(state)}
  end

  def handle_event(_other, state) do
    {:noreply, state, render?: false}
  end

  # Ctrl+C: clear the line; on an empty line, quit.
  defp key(%Event.Key{code: "c", modifiers: mods}, state) when is_list(mods) do
    cond do
      "ctrl" not in mods ->
        {:noreply, %{state | input: Input.insert(state.input, "c")}}

      Input.text(state.input) != "" ->
        {:noreply, %{state | input: Input.set_text(state.input, "")}}

      true ->
        Commands.execute_input("/quit Ctrl+C")
        {:stop, state}
    end
  end

  # Window switching: Alt+1..9, Alt+0 = 10
  defp key(%Event.Key{code: digit, modifiers: mods}, state)
       when digit in ~w(0 1 2 3 4 5 6 7 8 9) and is_list(mods) do
    if "alt" in mods do
      Windows.switch_to(if digit == "0", do: 10, else: String.to_integer(digit))
      {:noreply, pull_snapshot(state)}
    else
      {:noreply, %{state | input: Input.insert(state.input, digit)}}
    end
  end

  # Ctrl+X / Ctrl+N => next window, Ctrl+P => prev (ircII/BitchX bindings)
  defp key(%Event.Key{code: c, modifiers: mods}, state) when c in ["x", "n", "p"] and is_list(mods) do
    cond do
      "ctrl" in mods and c == "p" ->
        Windows.prev_window()
        {:noreply, pull_snapshot(state)}

      "ctrl" in mods ->
        Windows.next_window()
        {:noreply, pull_snapshot(state)}

      true ->
        {:noreply, %{state | input: Input.insert(state.input, c)}}
    end
  end

  # Alt+Left / Alt+Right => prev / next window; Ctrl+Left / Ctrl+Right => word
  defp key(%Event.Key{code: "left", modifiers: mods}, state) do
    cond do
      "alt" in mods ->
        Windows.prev_window()
        {:noreply, pull_snapshot(state)}

      "ctrl" in mods ->
        {:noreply, %{state | input: Input.word_left(state.input)}}

      true ->
        {:noreply, %{state | input: Input.move_left(state.input)}}
    end
  end

  defp key(%Event.Key{code: "right", modifiers: mods}, state) do
    cond do
      "alt" in mods ->
        Windows.next_window()
        {:noreply, pull_snapshot(state)}

      "ctrl" in mods ->
        {:noreply, %{state | input: Input.word_right(state.input)}}

      true ->
        {:noreply, %{state | input: Input.move_right(state.input)}}
    end
  end

  # Scrollback
  defp key(%Event.Key{code: "page_up"}, state) do
    Windows.scroll(10)
    {:noreply, pull_snapshot(state)}
  end

  defp key(%Event.Key{code: "page_down"}, state) do
    Windows.scroll(-10)
    {:noreply, pull_snapshot(state)}
  end

  # Submit input
  defp key(%Event.Key{code: "enter"}, state) do
    {line, next_input} = Input.submit(state.input)
    Windows.scroll_bottom()

    case run_line(line) do
      :quit -> {:stop, %{state | input: next_input}}
      _ -> {:noreply, pull_snapshot(%{state | input: next_input})}
    end
  end

  # Tab completion: /commands, #channels, nicks; Tab again cycles
  defp key(%Event.Key{code: "tab"}, state) do
    nicks = if state.snapshot, do: state.snapshot.active.nicks, else: []
    chans = for w <- Windows.list_windows(), is_binary(w.target), Transport.channel?(w.target), do: w.target
    input = Input.tab_complete(state.input, Commands.known_commands(), nicks, chans)
    {:noreply, %{state | input: input}}
  end

  # History & basic navigation
  defp key(%Event.Key{code: "up"}, state), do: {:noreply, %{state | input: Input.history_prev(state.input)}}
  defp key(%Event.Key{code: "down"}, state), do: {:noreply, %{state | input: Input.history_next(state.input)}}
  defp key(%Event.Key{code: "home"}, state), do: {:noreply, %{state | input: Input.move_home(state.input)}}
  defp key(%Event.Key{code: "end"}, state), do: {:noreply, %{state | input: Input.move_end(state.input)}}

  defp key(%Event.Key{code: "backspace", modifiers: mods}, state) do
    if "alt" in mods,
      do: {:noreply, %{state | input: Input.kill_prev_word(state.input)}},
      else: {:noreply, %{state | input: Input.backspace(state.input)}}
  end

  defp key(%Event.Key{code: "delete"}, state), do: {:noreply, %{state | input: Input.delete(state.input)}}

  # Emacs bindings & printable chars
  defp key(%Event.Key{code: code, modifiers: mods}, state) when is_binary(code) do
    ctrl = "ctrl" in mods
    alt = "alt" in mods

    edit =
      cond do
        ctrl and code == "a" -> &Input.move_home/1
        ctrl and code == "e" -> &Input.move_end/1
        ctrl and code == "b" -> &Input.move_left/1
        ctrl and code == "f" -> &Input.move_right/1
        ctrl and code == "d" -> &Input.delete/1
        ctrl and code == "k" -> &Input.kill_to_end/1
        ctrl and code == "u" -> &Input.kill_to_start/1
        ctrl and code == "w" -> &Input.kill_prev_word/1
        ctrl and code == "y" -> &Input.yank/1
        alt and code == "b" -> &Input.word_left/1
        alt and code == "f" -> &Input.word_right/1
        alt and code == "d" -> &Input.kill_next_word/1
        true -> nil
      end

    cond do
      edit ->
        {:noreply, %{state | input: edit.(state.input)}}

      ctrl and code == "l" ->
        {:noreply, pull_snapshot(state)}

      ctrl and code == "v" ->
        read_clipboard_image()
        {:noreply, state, render?: false}

      ctrl or alt ->
        {:noreply, state, render?: false}

      String.length(code) == 1 ->
        {:noreply, %{state | input: Input.insert(state.input, code)}}

      true ->
        {:noreply, state, render?: false}
    end
  end

  defp key(_other, state), do: {:noreply, state, render?: false}

  # A command that raises prints an ERROR line instead of killing the TUI.
  defp run_line(line) do
    Commands.execute_input(line)
  rescue
    e ->
      Windows.append_active(Bex.Format.expand(Store.get_fset("ERROR"), ["#{line}: #{Exception.message(e)}"]))
      :ok
  catch
    :exit, why ->
      Windows.append_active(Bex.Format.expand(Store.get_fset("ERROR"), ["#{line}: #{inspect(why)}"]))
      :ok
  end

  @impl true
  def terminate(_reason, state) do
    if state.stop_vm? do
      System.stop(0)
    end

    :ok
  end

  # --- Rendering ---

  @impl true
  def render(state, frame) do
    Store.bump(:frames)
    w = max(1, frame.width)
    h = max(1, frame.height)
    chat_h = chat_height(%{state | frame_w: w, frame_h: h})

    snap =
      if state.snapshot != nil and state.frame_w == w and state.frame_h == h and state.snap_h == chat_h do
        state.snapshot
      else
        send(self(), {:sync_frame_size, w, h})
        Windows.snapshot(chat_h, w)
      end

    area = %Rect{x: 0, y: 0, width: w, height: h}

    bg = Store.role_color("COLOR_BACKGROUND") || {:rgb, 12, 15, 18}
    bar_bg = Store.role_color("COLOR_BAR_BG") || {:rgb, 26, 54, 93}
    bar_fg = Store.role_color("COLOR_BAR_TEXT") || {:rgb, 248, 250, 252}
    text_fg = Store.role_color("COLOR_TEXT") || {:rgb, 226, 232, 240}
    dim_fg = Store.role_color("COLOR_DIM") || {:rgb, 100, 116, 139}
    accent_fg = Store.role_color("COLOR_ACCENT") || {:rgb, 6, 182, 212}
    sep_fg = Store.role_color("COLOR_SEPARATOR") || {:rgb, 30, 41, 59}
    heavy_fg = Store.role_color("COLOR_HEAVY_SEP") || {:rgb, 51, 65, 85}
    topic_bg = Store.role_color("COLOR_TOPIC_BG") || bg
    input_bg = Store.role_color("COLOR_INPUT_BG") || bg

    [header_r, topic_r, heavy_r, chat_r, sep1_r, status_r, sep2_r, input_r] =
      Layout.split(area, :vertical, [
        {:length, 1},
        {:length, 1},
        {:length, 1},
        {:min, 1},
        {:length, 1},
        {:length, 1},
        {:length, 1},
        {:length, input_rows(state, w, h)}
      ])

    active = snap.active
    t_info = transport_info(active.transport_id)
    theme_name = Store.get_var("THEME", "bx")

    # 1. Header bar
    header_left =
      " bex — #{t_info.protocol}://#{t_info.host} · #{t_info.nick} [theme:#{theme_name}] [wins:#{snap.window_count}]"

    header_right = " #{state.clock} "
    header_text = pad_between(header_left, header_right, header_r.width)

    header_widget = %Paragraph{
      text: header_text,
      style: %Style{fg: bar_fg, bg: bar_bg, modifiers: [:bold]}
    }

    # 2. Topic bar
    chan_label = active.target || active.name
    tally = if active.target, do: " #{length(active.nicks)} users ", else: " #{t_info.nick} "
    topic_budget = max(4, topic_r.width - String.length(chan_label) - String.length(tally) - 10)
    topic_str = truncate(active.topic, topic_budget)
    pad_len = max(1, topic_r.width - String.length(chan_label) - String.length(topic_str) - String.length(tally) - 8)

    topic_line =
      Line.new([
        Span.new(" [#{chan_label}] ", style: %Style{fg: accent_fg, bg: topic_bg, modifiers: [:bold]}),
        Span.new("[+] ", style: %Style{fg: Store.palette_rgb(8) || accent_fg, bg: topic_bg, modifiers: [:bold]}),
        Span.new(topic_str, style: %Style{fg: dim_fg, bg: topic_bg}),
        Span.new(String.duplicate(" ", pad_len), style: %Style{bg: topic_bg}),
        Span.new(tally, style: %Style{fg: accent_fg, bg: topic_bg})
      ])

    topic_widget = %Paragraph{text: topic_line, style: %Style{bg: topic_bg}}

    # 3. Heavy separator
    heavy_widget = %Paragraph{
      text: String.duplicate("━", heavy_r.width),
      style: %Style{fg: heavy_fg, bg: bg}
    }

    # 4. Chat viewport(s) — lines are already viewport-sized from Bex.Windows.snapshot/2
    chat_widgets =
      case snap.split do
        nil ->
          [render_chat_pane(active, chat_r, text_fg, bg)]

        split_win ->
          [top_r, div_r, bot_r] =
            Layout.split(chat_r, :vertical, [{:percentage, 45}, {:length, 1}, {:min, 1}])

          div_label = " ── [Win #{split_win.refnum}: #{split_win.target || split_win.name}] "
          div_fill = String.duplicate("─", max(0, div_r.width - String.length(div_label)))

          divider = %Paragraph{
            text: div_label <> div_fill,
            style: %Style{fg: accent_fg, bg: bg, modifiers: [:bold]}
          }

          [
            render_chat_pane(split_win, top_r, text_fg, bg),
            {divider, div_r},
            render_chat_pane(active, bot_r, text_fg, bg)
          ]
      end

    # 5. Status bar & separators
    light_sep = fn rect ->
      {%Paragraph{
         text: String.duplicate("─", rect.width),
         style: %Style{fg: sep_fg, bg: bg}
       }, rect}
    end

    act_str =
      case snap.activity_refs do
        [] -> ""
        refs -> " [Act: #{Enum.join(refs, ",")}]"
      end

    more_str = if active.scroll_offset > 0, do: " [MORE:#{active.scroll_offset}]", else: ""

    demo_str =
      case Map.get(t_info, :demo_agents, 0) do
        n when n > 0 -> " [demo:#{n}]"
        _ -> ""
      end

    status_left =
      " [#{active.refnum}/#{snap.window_count}] [#{t_info.nick}] [#{chan_label}] [#{active.transport_id}]#{act_str}#{more_str}#{demo_str}"

    status_right = " Alt+1..9 | ^X | PgUp/Dn | /help "
    status_text = pad_between(status_left, status_right, status_r.width)

    status_widget = %Paragraph{
      text: status_text,
      style: %Style{fg: bar_fg, bg: bar_bg, modifiers: [:bold]}
    }

    # 6. Custom BitchX Input bar: wrapped here, scrolled to keep the cursor in view
    prompt_style = %Style{fg: accent_fg, bg: input_bg, modifiers: [:bold]}
    text_style = %Style{fg: text_fg, bg: input_bg}
    cursor_style = %Style{fg: input_bg, bg: accent_fg, modifiers: [:bold]}

    {input_lines, _total} =
      Input.layout(state.input, prompt(chan_label), input_r.width, input_r.height, prompt_style, text_style, cursor_style)

    input_widget = %Paragraph{
      text: input_lines,
      style: %Style{fg: text_fg, bg: input_bg}
    }

    [
      {header_widget, header_r},
      {topic_widget, topic_r},
      {heavy_widget, heavy_r}
    ] ++
      chat_widgets ++
      [
        light_sep.(sep1_r),
        {status_widget, status_r},
        light_sep.(sep2_r),
        {input_widget, input_r}
      ]
  end

  defp pull_snapshot(state) do
    chat_h = chat_height(state)
    %{state | snapshot: Windows.snapshot(chat_h, state.frame_w), snap_h: chat_h}
  end

  # The clipboard tool can take seconds; the answer comes back as a message.
  defp read_clipboard_image do
    app = self()
    Task.start(fn -> send(app, {:clipboard_image, Pastes.read_clipboard_image()}) end)
  end

  defp prompt(chan_label), do: " [#{chan_label}] ❯ "

  # Input band height: what the text needs, at least @input_min_rows, at most
  # a third of the screen (capped at @input_max_rows).
  defp input_rows(state, w, h) do
    cap = h |> div(3) |> min(@input_max_rows) |> max(@input_min_rows)
    label = if state.snapshot, do: state.snapshot.active.target || state.snapshot.active.name, else: "status"
    none = %Style{}
    {_, total} = Input.layout(state.input, prompt(label), w, cap, none, none, none)
    total |> max(@input_min_rows) |> min(cap)
  end

  defp chat_height(state) do
    max(1, state.frame_h - @bar_rows - input_rows(state, state.frame_w, state.frame_h))
  end

  defp render_chat_pane(win, %Rect{} = rect, text_fg, bg) do
    widget = %Paragraph{
      text: win.lines,
      style: %Style{fg: text_fg, bg: bg},
      wrap: true
    }

    {widget, rect}
  end

  defp transport_info(transport_id) do
    case Transport.lookup(transport_id) do
      {:ok, {mod, pid}} ->
        mod.info(pid)

      :error ->
        %{protocol: :none, host: "disconnected", nick: Store.get_var("NICK", "sERFR97"), demo_agents: 0}
    end
  end

  defp pad_between(left, right, width) do
    l_len = String.length(left)
    r_len = String.length(right)

    cond do
      l_len + r_len >= width ->
        String.slice(left, 0, max(0, width - r_len)) <> right

      true ->
        left <> String.duplicate(" ", width - l_len - r_len) <> right
    end
  end

  defp truncate(str, max_len) when byte_size(str) <= max_len, do: str

  defp truncate(str, max_len) do
    if String.length(str) <= max_len do
      str
    else
      String.slice(str, 0, max(1, max_len - 1)) <> "…"
    end
  end

  defp now_clock do
    Bex.Format.clock(nil)
  end
end
