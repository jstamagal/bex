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
          draft: String.t()
        }

  defstruct graphemes: [],
            cursor: 0,
            history: [],
            history_idx: nil,
            draft: ""

  def new, do: %__MODULE__{}

  @spec text(t()) :: String.t()
  def text(%__MODULE__{graphemes: g}), do: Enum.join(g)

  @spec set_text(t(), String.t()) :: t()
  def set_text(%__MODULE__{} = input, str) when is_binary(str) do
    g = String.graphemes(str)
    %{input | graphemes: g, cursor: length(g)}
  end

  @spec insert(t(), String.t()) :: t()
  def insert(%__MODULE__{graphemes: g, cursor: c} = input, str) when is_binary(str) do
    clean = String.replace(str, ["\r", "\n"], " ")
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
    %{input | graphemes: Enum.take(g, c), history_idx: nil}
  end

  @spec kill_to_start(t()) :: t()
  def kill_to_start(%__MODULE__{graphemes: g, cursor: c} = input) do
    %{input | graphemes: Enum.drop(g, c), cursor: 0, history_idx: nil}
  end

  @spec kill_prev_word(t()) :: t()
  def kill_prev_word(%__MODULE__{cursor: 0} = input), do: input

  def kill_prev_word(%__MODULE__{graphemes: g, cursor: c} = input) do
    {left, right} = Enum.split(g, c)

    trimmed =
      left
      |> Enum.reverse()
      |> Enum.drop_while(&(&1 == " "))
      |> Enum.drop_while(&(&1 != " "))
      |> Enum.reverse()

    %{input | graphemes: trimmed ++ right, cursor: length(trimmed), history_idx: nil}
  end

  @spec submit(t()) :: {String.t(), t()}
  def submit(%__MODULE__{history: hist} = input) do
    line = text(input)

    new_hist =
      case String.trim(line) do
        "" -> hist
        non_empty -> [non_empty | List.delete(hist, non_empty)] |> Enum.take(@max_history)
      end

    {line, %__MODULE__{history: new_hist}}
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

  @spec tab_complete(t(), [String.t()], [String.t()]) :: t()
  def tab_complete(%__MODULE__{graphemes: g, cursor: c} = input, commands, nicks) do
    {left, right} = Enum.split(g, c)
    left_str = Enum.join(left)

    cond do
      Regex.match?(~r/^\/[A-Za-z0-9_-]*$/, left_str) ->
        prefix = String.downcase(String.slice(left_str, 1..-1//1))

        case Enum.find(commands, &String.starts_with?(&1, prefix)) do
          nil ->
            input

          match ->
            replacement = String.graphemes("/" <> match <> " ")
            %{input | graphemes: replacement ++ right, cursor: length(replacement)}
        end

      true ->
        {before_word, word} = split_last_word(left_str)

        if word == "" do
          input
        else
          down = String.downcase(word)
          clean_nicks = Enum.map(nicks, &Regex.replace(~r/^[@+%&~]+/, &1, ""))

          case Enum.find(clean_nicks, &String.starts_with?(String.downcase(&1), down)) do
            nil ->
              input

            match ->
              suffix = if before_word == "", do: ": ", else: " "
              new_left = String.graphemes(before_word <> match <> suffix)
              %{input | graphemes: new_left ++ right, cursor: length(new_left)}
          end
        end
    end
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

  defp split_last_word(str) do
    case Regex.run(~r/^(.*?)(\S+)$/s, str) do
      [_, head, word] -> {head, word}
      _ -> {str, ""}
    end
  end
end
