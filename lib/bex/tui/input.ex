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

  @spec backspace(t()) :: t()
  def backspace(%__MODULE__{cursor: 0} = input), do: input

  def backspace(%__MODULE__{graphemes: g, cursor: c} = input) do
    {left, right} = Enum.split(g, c)
    %{input | graphemes: Enum.drop(left, -1) ++ right, cursor: c - 1, history_idx: nil}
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

  @spec render_line(t(), String.t(), Style.t(), Style.t(), Style.t()) :: Line.t()
  def render_line(%__MODULE__{graphemes: g, cursor: c}, prompt, prompt_style, text_style, cursor_style) do
    {left, right} = Enum.split(g, c)
    left_str = Enum.join(left)

    {cursor_char, tail_str} =
      case right do
        [] -> {" ", ""}
        [ch | rest] -> {ch, Enum.join(rest)}
      end

    spans =
      [
        Span.new(prompt, style: prompt_style),
        if(left_str != "", do: Span.new(left_str, style: text_style)),
        Span.new(cursor_char, style: cursor_style),
        if(tail_str != "", do: Span.new(tail_str, style: text_style))
      ]
      |> Enum.reject(&is_nil/1)

    Line.new(spans)
  end
end
