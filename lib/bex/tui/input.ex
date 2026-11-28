defmodule Bex.TUI.Input do
  @moduledoc """
  Grapheme-safe BitchX input line buffer (avoids `ExRatatui.TextInput`'s
  double-width cursor drift). Supports Emacs line editing, command history,
  and Tab completion for slash commands and channel nicks.
  """

  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}

  @max_history 200

  @type t :: %__MODULE__{
          graphemes: [String.t()],
          cursor: non_neg_integer(),
          history: [String.t()],
          history_idx: non_neg_integer() | nil,
          draft: String.t(),
          kill: String.t(),
          tab: nil | %{cands: [String.t()], idx: non_neg_integer(), start: non_neg_integer(), suffix: String.t()}
        }

  defstruct graphemes: [],
            cursor: 0,
            history: [],
            history_idx: nil,
            draft: "",
            kill: "",
            tab: nil

  def new, do: %__MODULE__{}

  @doc "Forget the Tab cycle; the next Tab starts a fresh completion."
  def reset_tab(%__MODULE__{} = input), do: %{input | tab: nil}

  @spec text(t()) :: String.t()
  def text(%__MODULE__{graphemes: g}), do: Enum.join(g)

  @spec set_text(t(), String.t()) :: t()
  def set_text(%__MODULE__{} = input, str) when is_binary(str) do
    g = String.graphemes(str)
    %{input | graphemes: g, cursor: length(g)}
  end

  @spec insert(t(), String.t()) :: t()
  def insert(%__MODULE__{graphemes: g, cursor: c} = input, str) when is_binary(str) do
    clean = str |> String.replace(["\r\n", "\r", "\n"], " ") |> String.replace(~r/[\x00-\x1f\x7f]/u, "")
    added = String.graphemes(clean)
    {left, right} = Enum.split(g, c)
    %{input | graphemes: left ++ added ++ right, cursor: c + length(added), history_idx: nil}
  end

  @doc """
  Inserts pasted text at the cursor. Line breaks are kept as `"\n"` (CRLF and
  CR become LF), tabs become four spaces, other control characters are dropped.
  """
  @spec paste(t(), String.t()) :: t()
  def paste(%__MODULE__{graphemes: g, cursor: c} = input, str) when is_binary(str) do
    added =
      str
      |> String.replace(["\r\n", "\r"], "\n")
      |> String.replace("\t", "    ")
      |> String.graphemes()
      |> Enum.reject(&control?/1)

    {left, right} = Enum.split(g, c)
    %{input | graphemes: left ++ added ++ right, cursor: c + length(added), history_idx: nil}
  end

  defp control?("\n"), do: false
  defp control?(<<cp::utf8, _::binary>>), do: cp < 0x20 or cp == 0x7F
  defp control?(_), do: false

  @spec backspace(t()) :: t()
  def backspace(%__MODULE__{cursor: 0} = input), do: input

  # A paste or image marker right before the cursor goes as one piece, so a
  # half-deleted marker never sends its literal text.
  def backspace(%__MODULE__{graphemes: g, cursor: c} = input) do
    {left, right} = Enum.split(g, c)
    n = max(1, Bex.Pastes.trailing_marker_length(Enum.join(left)))
    %{input | graphemes: Enum.drop(left, -n) ++ right, cursor: c - n, history_idx: nil}
  end

  @spec delete(t()) :: t()
  def delete(%__MODULE__{graphemes: g, cursor: c} = input) when c >= length(g), do: input

  def delete(%__MODULE__{graphemes: g, cursor: c} = input) do
    {left, [_ | right]} = Enum.split(g, c)
    %{input | graphemes: left ++ right, history_idx: nil}
  end

  @spec move_left(t()) :: t()
  def move_left(%__MODULE__{cursor: c} = input), do: %{input | cursor: max(0, c - 1)}

  @spec move_right(t()) :: t()
  def move_right(%__MODULE__{graphemes: g, cursor: c} = input), do: %{input | cursor: min(length(g), c + 1)}

  @spec move_home(t()) :: t()
  def move_home(%__MODULE__{} = input), do: %{input | cursor: 0}

  @spec move_end(t()) :: t()
  def move_end(%__MODULE__{graphemes: g} = input), do: %{input | cursor: length(g)}

  @spec kill_to_end(t()) :: t()
  def kill_to_end(%__MODULE__{graphemes: g, cursor: c} = input) do
    %{input | graphemes: Enum.take(g, c), kill: g |> Enum.drop(c) |> Enum.join(), history_idx: nil}
  end

  @spec kill_to_start(t()) :: t()
  def kill_to_start(%__MODULE__{graphemes: g, cursor: c} = input) do
    %{input | graphemes: Enum.drop(g, c), kill: g |> Enum.take(c) |> Enum.join(), cursor: 0, history_idx: nil}
  end

  @spec kill_prev_word(t()) :: t()
  def kill_prev_word(%__MODULE__{cursor: 0} = input), do: input

  def kill_prev_word(%__MODULE__{graphemes: g, cursor: c} = input) do
    s = word_start(g, c)
    %{input | graphemes: Enum.take(g, s) ++ Enum.drop(g, c), kill: g |> Enum.slice(s, c - s) |> Enum.join(), cursor: s, history_idx: nil}
  end

  @doc "Alt+D: kill the word after the cursor."
  def kill_next_word(%__MODULE__{graphemes: g, cursor: c} = input) do
    e = word_end(g, c)
    %{input | graphemes: Enum.take(g, c) ++ Enum.drop(g, e), kill: g |> Enum.slice(c, e - c) |> Enum.join(), history_idx: nil}
  end

  @doc "Ctrl+Y: insert the last killed text."
  def yank(%__MODULE__{kill: ""} = input), do: input
  def yank(%__MODULE__{kill: k} = input), do: insert(input, k)

  def word_left(%__MODULE__{graphemes: g, cursor: c} = input), do: %{input | cursor: word_start(g, c)}
  def word_right(%__MODULE__{graphemes: g, cursor: c} = input), do: %{input | cursor: word_end(g, c)}

  defp word_start(g, c) do
    rev = g |> Enum.take(c) |> Enum.reverse()
    trail = rev |> Enum.take_while(&(&1 == " ")) |> length()
    word = rev |> Enum.drop(trail) |> Enum.take_while(&(&1 != " ")) |> length()
    c - trail - word
  end

  defp word_end(g, c) do
    fwd = Enum.drop(g, c)
    lead = fwd |> Enum.take_while(&(&1 == " ")) |> length()
    word = fwd |> Enum.drop(lead) |> Enum.take_while(&(&1 != " ")) |> length()
    c + lead + word
  end

  @spec submit(t()) :: {String.t(), t()}
  def submit(%__MODULE__{history: hist} = input) do
    line = text(input)

    new_hist =
      case String.trim(line) do
        "" -> hist
        non_empty -> [non_empty | List.delete(hist, non_empty)] |> Enum.take(@max_history)
      end

    {line, %__MODULE__{history: new_hist, kill: input.kill}}
  end

  @spec history_prev(t()) :: t()
  def history_prev(%__MODULE__{history: []} = input), do: input

  def history_prev(%__MODULE__{history: hist, history_idx: nil} = input) do
    entry = Enum.at(hist, 0)
    g = String.graphemes(entry)
    %{input | draft: text(input), graphemes: g, cursor: length(g), history_idx: 0}
  end

  def history_prev(%__MODULE__{history: hist, history_idx: idx} = input) do
    next = min(idx + 1, length(hist) - 1)
    entry = Enum.at(hist, next)
    g = String.graphemes(entry)
    %{input | graphemes: g, cursor: length(g), history_idx: next}
  end

  @spec history_next(t()) :: t()
  def history_next(%__MODULE__{history_idx: nil} = input), do: input

  def history_next(%__MODULE__{history_idx: 0, draft: draft} = input) do
    g = String.graphemes(draft)
    %{input | graphemes: g, cursor: length(g), history_idx: nil}
  end

  def history_next(%__MODULE__{history: hist, history_idx: idx} = input) do
    next = idx - 1
    entry = Enum.at(hist, next)
    g = String.graphemes(entry)
    %{input | graphemes: g, cursor: length(g), history_idx: next}
  end

  @doc """
  Tab: `/commands` at line start, `#channels` (from `channels`), else nicks.
  Tab again cycles through the candidates until any other key resets it.
  """
  @spec tab_complete(t(), [String.t()], [String.t()], [String.t()]) :: t()
  def tab_complete(input, commands, nicks, channels \\ [])

  def tab_complete(%__MODULE__{tab: %{cands: cands, idx: i, start: s, suffix: suf} = tab} = input, _commands, _nicks, _chans) do
    i = rem(i + 1, length(cands))
    put_completion(input, s, Enum.at(cands, i) <> suf, %{tab | idx: i})
  end

  def tab_complete(%__MODULE__{graphemes: g, cursor: c} = input, commands, nicks, channels) do
    s = word_start(g, c)
    word = g |> Enum.slice(s, c - s) |> Enum.join()
    down = String.downcase(word)

    {cands, suf} =
      cond do
        word == "" ->
          {[], ""}

        s == 0 and String.starts_with?(word, "/") ->
          prefix = String.slice(down, 1..-1//1)
          {commands |> Enum.filter(&String.starts_with?(&1, prefix)) |> Enum.uniq() |> Enum.map(&("/" <> &1)), " "}

        String.starts_with?(word, "#") ->
          {channels |> Enum.filter(&String.starts_with?(String.downcase(&1), down)) |> Enum.uniq(), " "}

        true ->
          {nicks
           |> Enum.map(&Regex.replace(~r/^[@+%&~]+/, &1, ""))
           |> Enum.filter(&String.starts_with?(String.downcase(&1), down))
           |> Enum.uniq(), if(s == 0, do: ": ", else: " ")}
      end

    case cands do
      [] -> input
      [first | _] -> put_completion(input, s, first <> suf, %{cands: cands, idx: 0, start: s, suffix: suf})
    end
  end

  defp put_completion(%__MODULE__{graphemes: g, cursor: c} = input, s, repl, tab) do
    r = String.graphemes(repl)
    %{input | graphemes: Enum.take(g, s) ++ r ++ Enum.drop(g, c), cursor: s + length(r), tab: tab}
  end

  @doc """
  Lays the prompt and text out in rows of `width` terminal columns and keeps
  the cursor in view: at most `max_rows` rows come back, scrolled so the row
  holding the cursor is always one of them. Returns `{lines, total_rows}`,
  where `total_rows` is how many rows the whole text needs.
  """
  @spec layout(t(), String.t(), pos_integer(), pos_integer(), Style.t(), Style.t(), Style.t()) ::
          {[Line.t()], pos_integer()}
  def layout(%__MODULE__{graphemes: g, cursor: c}, prompt, width, max_rows, prompt_style, text_style, cursor_style) do
    width = max(2, width)
    max_rows = max(1, max_rows)
    {left, right} = Enum.split(g, c)

    {cursor_g, tail} =
      case right do
        [] -> {" ", []}
        [ch | rest] -> {ch, rest}
      end

    cells =
      Enum.map(String.graphemes(prompt), &{&1, prompt_style, false}) ++
        Enum.map(left, &{&1, text_style, false}) ++
        [{cursor_g, cursor_style, true}] ++
        Enum.map(tail, &{&1, text_style, false})

    rows = wrap_cells(cells, width)
    total = length(rows)
    cursor_row = Enum.find_index(rows, fn row -> Enum.any?(row, &elem(&1, 2)) end) || 0
    shown = min(total, max_rows)
    start = cursor_row |> Kernel.-(shown - 1) |> max(0) |> min(total - shown)

    lines =
      rows
      |> Enum.slice(start, shown)
      |> Enum.map(&row_line/1)

    {lines, total}
  end

  @doc "Terminal columns a grapheme takes: 2 for wide CJK and emoji, else 1."
  @spec grapheme_width(String.t()) :: 1 | 2
  def grapheme_width(g) do
    cp = g |> String.to_charlist() |> hd()

    if (String.contains?(g, "\u{FE0F}") or wide?(cp)), do: 2, else: 1
  end

  defp wide?(cp) do
    cp in 0x1100..0x115F or cp in 0x2E80..0x303E or cp in 0x3041..0x33FF or cp in 0x3400..0x4DBF or
      cp in 0x4E00..0x9FFF or cp in 0xA000..0xA4CF or cp in 0xAC00..0xD7A3 or cp in 0xF900..0xFAFF or
      cp in 0xFE30..0xFE4F or cp in 0xFF00..0xFF60 or cp in 0xFFE0..0xFFE6 or cp in 0x1F300..0x1F64F or
      cp in 0x1F900..0x1F9FF or cp in 0x1F680..0x1F6FF or cp in 0x1FA70..0x1FAFF or cp in 0x20000..0x3FFFD or
      cp in [0x231A, 0x231B, 0x23F0, 0x23F3, 0x2614, 0x2615, 0x26A1, 0x26AA, 0x26AB, 0x26BD, 0x26BE, 0x26C4,
             0x26C5, 0x26D4, 0x26EA, 0x26F2, 0x26F3, 0x26F5, 0x26FA, 0x26FD, 0x2705, 0x270A, 0x270B, 0x2728,
             0x274C, 0x274E, 0x2753, 0x2754, 0x2755, 0x2757, 0x2795, 0x2796, 0x2797, 0x27B0, 0x27BF, 0x2B1B,
             0x2B1C, 0x2B50, 0x2B55]
  end

  # Greedy wrap by display width; a wide grapheme that would straddle the
  # edge starts the next row. A pasted line break shows as `↵` and ends its row.
  defp wrap_cells(cells, width) do
    {rows, row, _used} =
      Enum.reduce(cells, {[], [], 0}, fn {g, style, cur?}, {rows, row, used} ->
        cell = if g == "\n", do: {"↵", style, cur?}, else: {g, style, cur?}
        w = grapheme_width(elem(cell, 0))

        {rows, row, used} =
          if used + w > width and row != [] do
            {[Enum.reverse(row) | rows], [cell], w}
          else
            {rows, [cell | row], used + w}
          end

        if g == "\n", do: {[Enum.reverse(row) | rows], [], 0}, else: {rows, row, used}
      end)

    case row do
      [] when rows != [] -> Enum.reverse(rows)
      _ -> Enum.reverse([Enum.reverse(row) | rows])
    end
  end

  defp row_line(row) do
    row
    |> Enum.chunk_by(fn {_, style, _} -> style end)
    |> Enum.map(fn [{_, style, _} | _] = chunk -> Span.new(Enum.map_join(chunk, &elem(&1, 0)), style: style) end)
    |> Line.new()
  end
end
