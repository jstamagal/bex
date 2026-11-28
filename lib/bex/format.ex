defmodule Bex.Format do
  @moduledoc """
  99-colour 24-bit `%K`/`%C` format compiler & ircII/BitchX expando interpolator.

  Compiles format strings directly into `ExRatatui.Text.Line` / `Span` structs
  with native `{:rgb, r, g, b}` colours resolved from `Bex.Store`.

  Supported inline formatting codes:
    * `%Knn` or `%Kn` — set foreground colour from 99-colour palette (0..98)
    * `%Kfg,bg` — set foreground and background palette slots
    * `%K` (not followed by digit) — reset fg/bg colours
    * `%Cnn` / `%Cfg,bg` / `%C` — alias for `%K` (compatible with `js/defaults/fset`)
    * `%n` — reset all colours and modifiers
    * `%B` — toggle bold
    * `%I` — toggle italic
    * `%_` — toggle underline
    * `%V` — toggle reverse
    * `%%` — literal `%`

  Supported expandos:
    * `$0`, `$1`, ... — positional argument N
    * `$0-`, `$1-`, ... — positional argument N through end joined by spaces
    * `$*` — all positional arguments joined by spaces
    * `$BANNER` — recursively expands `FSET BANNER`
    * `$Z` — local `HH:MM:SS` (the event's time inside hooks and renders)
    * `$C`, `$N`, `$S`, `$T`, `$W` — context expandos (channel, nick, server, target, window)
    * `$VAR` — lookup in `Bex.Store` variables or FSETs
  """

  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias Bex.Store

  @spec render_fset(String.t(), [String.t()], map()) :: Line.t()
  def render_fset(fset_name, args \\ [], ctx \\ %{}) do
    template = Store.get_fset(fset_name, "$0-")
    expanded = expand(template, args, ctx)
    to_line(expanded)
  end

  @doc """
  Expand expandos in one pass. Argument and context values go in as they are
  and are never expanded again; an FSET named by `$NAME` is expanded in turn
  (4 levels deep at most).
  """
  @spec expand(String.t(), [String.t()], map()) :: String.t()
  def expand(template, args \\ [], ctx \\ %{}) when is_binary(template) do
    base_ctx = Map.merge(%{"Z" => clock(nil)}, stringify_keys(ctx))
    expand_once(template, Enum.map(args, &to_string/1), base_ctx, 0)
  end

  @doc "Local `HH:MM:SS` for a UTC timestamp (now when nil)."
  @spec clock(DateTime.t() | nil) :: String.t()
  def clock(nil), do: clock(DateTime.utc_now())

  def clock(%DateTime{} = dt) do
    {_, {h, m, s}} = :calendar.universal_time_to_local_time(DateTime.to_naive(dt) |> NaiveDateTime.to_erl())
    :io_lib.format("~2..0B:~2..0B:~2..0B", [h, m, s]) |> IO.iodata_to_binary()
  end

  @doc "Escape `%` so text prints literally through `to_line/1`."
  @spec escape(String.t()) :: String.t()
  def escape(text), do: String.replace(to_string(text), "%", "%%")

  @doc """
  Text from the network to markup: `%` is escaped, mIRC codes (^B bold, ^C
  colour, ^O reset, ^V reverse, ^] italic, ^_ underline) become `%` codes,
  every other control byte (ESC included) is dropped.
  """
  @spec irc_to_markup(String.t()) :: String.t()
  def irc_to_markup(text) do
    text
    |> to_string()
    |> escape()
    |> String.replace(~r/\x03(\d{1,2})(?:,(\d{1,2}))?/, fn m ->
      case Regex.run(~r/\x03(\d{1,2})(?:,(\d{1,2}))?/, m) do
        [_, fg, bg] -> "%K#{fg},#{bg}"
        [_, fg] -> "%K#{fg}"
      end
    end)
    |> String.replace("\x03", "%K")
    |> String.replace("\x02", "%B")
    |> String.replace("\x0f", "%n")
    |> String.replace("\x16", "%V")
    |> String.replace("\x1d", "%I")
    |> String.replace("\x1f", "%_")
    |> String.replace(~r/[\x00-\x1f\x7f]/, "")
  end

  @spec to_line(String.t(), Style.t()) :: Line.t()
  def to_line(text, base_style \\ %Style{}) when is_binary(text) do
    sanitized = text |> String.replace(["\r", "\n", "\t"], " ") |> String.replace(~r/[\x00-\x1f\x7f]/, "")
    spans = parse_spans(sanitized, base_style, base_style, [], "")
    Line.new(spans)
  end

  @spec to_lines(String.t(), Style.t()) :: [Line.t()]
  def to_lines(text, base_style \\ %Style{}) when is_binary(text) do
    text
    |> String.replace("\r\n", "\n")
    |> String.split("\n")
    |> Enum.map(&to_line(&1, base_style))
  end

  @spec strip_codes(String.t()) :: String.t()
  def strip_codes(text) when is_binary(text) do
    text
    |> to_line()
    |> Map.fetch!(:spans)
    |> Enum.map_join(& &1.content)
  end

  # --- Expando substitution ---

  defp expand_once(str, args, ctx, depth) do
    Regex.replace(~r/\$(?:\*|[0-9]+-?|[A-Za-z_][A-Za-z0-9_]*|\$)/, str, fn match ->
      case match do
        "$$" ->
          "$"

        "$*" ->
          Enum.join(args, " ")

        "$" <> rest ->
          cond do
            String.ends_with?(rest, "-") and Regex.match?(~r/^[0-9]+-$/, rest) ->
              idx = rest |> String.trim_trailing("-") |> String.to_integer()
              args |> Enum.drop(idx) |> Enum.join(" ")

            Regex.match?(~r/^[0-9]+$/, rest) ->
              idx = String.to_integer(rest)
              Enum.at(args, idx, "")

            true ->
              upper = String.upcase(rest)

              cond do
                Map.has_key?(ctx, upper) -> Map.fetch!(ctx, upper)
                Map.has_key?(ctx, rest) -> Map.fetch!(ctx, rest)
                (v = Store.get_var(upper, "")) != "" -> v
                depth >= 4 -> ""
                (f = Store.get_fset(upper, "")) != "" -> expand_once(f, args, ctx, depth + 1)
                upper == "BANNER" -> "%K4*%K%K0*%K%K12*%K"
                true -> ""
              end
          end
      end
    end)
  end

  defp stringify_keys(map) do
    Map.new(map, fn {k, v} -> {String.upcase(to_string(k)), to_string(v || "")} end)
  end

  # --- %K / %C / style state machine ---

  defp parse_spans("", _base, style, acc, buf) do
    acc = flush_buf(acc, buf, style)

    case Enum.reverse(acc) do
      [] -> [Span.new("", style: style)]
      spans -> spans
    end
  end

  defp parse_spans("%%" <> rest, base, style, acc, buf) do
    parse_spans(rest, base, style, acc, buf <> "%")
  end

  defp parse_spans("%n" <> rest, base, style, acc, buf) do
    acc = flush_buf(acc, buf, style)
    parse_spans(rest, base, base, acc, "")
  end

  defp parse_spans("%B" <> rest, base, style, acc, buf) do
    acc = flush_buf(acc, buf, style)
    parse_spans(rest, base, toggle_mod(style, :bold), acc, "")
  end

  defp parse_spans("%I" <> rest, base, style, acc, buf) do
    acc = flush_buf(acc, buf, style)
    parse_spans(rest, base, toggle_mod(style, :italic), acc, "")
  end

  defp parse_spans("%_" <> rest, base, style, acc, buf) do
    acc = flush_buf(acc, buf, style)
    parse_spans(rest, base, toggle_mod(style, :underlined), acc, "")
  end

  defp parse_spans("%V" <> rest, base, style, acc, buf) do
    acc = flush_buf(acc, buf, style)
    parse_spans(rest, base, toggle_mod(style, :reversed), acc, "")
  end

  defp parse_spans(<<?%, code, rest::binary>>, base, style, acc, buf) when code in [?K, ?C] do
    acc = flush_buf(acc, buf, style)

    case parse_color_spec(rest) do
      {:fg_bg, fg_slot, bg_slot, tail} ->
        new_style = %{
          style
          | fg: resolve_slot(fg_slot, base.fg),
            bg: resolve_slot(bg_slot, base.bg)
        }

        parse_spans(tail, base, new_style, acc, "")

      {:fg, fg_slot, tail} ->
        new_style = %{style | fg: resolve_slot(fg_slot, base.fg)}
        parse_spans(tail, base, new_style, acc, "")

      {:reset, tail} ->
        new_style = %{style | fg: base.fg, bg: base.bg}
        parse_spans(tail, base, new_style, acc, "")
    end
  end

  defp parse_spans(binary, base, style, acc, buf) do
    case String.next_grapheme(binary) do
      {g, rest} -> parse_spans(rest, base, style, acc, buf <> g)
      nil -> parse_spans("", base, style, acc, buf)
    end
  end

  defp parse_color_spec(rest) do
    case take_up_to_two_digits(rest) do
      {nil, _} ->
        {:reset, rest}

      {fg, "," <> after_comma} ->
        case take_up_to_two_digits(after_comma) do
          {nil, _} -> {:fg, fg, "," <> after_comma}
          {bg, tail} -> {:fg_bg, fg, bg, tail}
        end

      {fg, tail} ->
        {:fg, fg, tail}
    end
  end

  defp take_up_to_two_digits(<<d1, d2, rest::binary>>) when d1 in ?0..?9 and d2 in ?0..?9 do
    {(d1 - ?0) * 10 + (d2 - ?0), rest}
  end

  defp take_up_to_two_digits(<<d1, rest::binary>>) when d1 in ?0..?9 do
    {d1 - ?0, rest}
  end

  defp take_up_to_two_digits(rest), do: {nil, rest}

  defp resolve_slot(slot, fallback) do
    case Store.palette_rgb(slot) do
      nil -> fallback
      rgb -> rgb
    end
  end

  defp toggle_mod(%Style{modifiers: mods} = style, mod) do
    if mod in mods do
      %{style | modifiers: List.delete(mods, mod)}
    else
      %{style | modifiers: [mod | mods]}
    end
  end

  defp flush_buf(acc, "", _style), do: acc
  defp flush_buf(acc, buf, style), do: [Span.new(buf, style: style) | acc]
end
