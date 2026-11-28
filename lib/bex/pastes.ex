defmodule Bex.Pastes do
  @moduledoc """
  Large pastes and clipboard images in the input line, the way js does them
  (`js/pastes.py`, `js/clipimage.py`).

  A paste of more than `PASTE_COLLAPSE_LINES` lines (default 10), or more than
  `PASTE_COLLAPSE_CHARS` characters (default 1000), is kept in `Bex.Store` and
  the input line gets `[paste #N +X lines]` (or `[paste #N X chars]` when only
  the character limit is passed). `expand/1` puts the text back when the line
  is sent. A limit of 0 is no limit; both are `/set` variables.

  `read_clipboard_image/1` reads the image on the clipboard (`PASTE_IMAGE_COMMAND`
  when set, else `wl-paste` under Wayland, else `xclip` under X11), keeps its
  bytes and returns `[image #N]`. `images/1` lists the images a line names, for
  a transport that can send them (ACP).
  """

  alias Bex.Store

  @paste_marker ~r/\[paste #([1-9][0-9]{0,8})(?: \+\d+ lines| \d+ chars)\]/
  @image_marker ~r/\[image #([1-9][0-9]{0,8})\]/
  # A marker at the very end of the text before the cursor (for backspace).
  @trailing_marker ~r/\[(?:paste #[1-9][0-9]{0,8}(?: \+\d+ lines| \d+ chars)|image #[1-9][0-9]{0,8})\]\z/

  @wayland ["wl-paste", "--type", "image/png"]
  @x11 ["xclip", "-selection", "clipboard", "-t", "image/png", "-o"]
  @timeout_ms 5_000

  @doc "Pasted text with line endings made `\\n`."
  @spec normalize(String.t()) :: String.t()
  def normalize(text), do: text |> String.replace("\r\n", "\n") |> String.replace("\r", "\n")

  @doc """
  What a bracketed paste puts in the input line: the text itself, or for a
  large paste the marker that stands for it.
  """
  @spec for_input(String.t()) :: String.t()
  def for_input(text) do
    text = normalize(text)
    lines = limit("PASTE_COLLAPSE_LINES", 10)
    chars = limit("PASTE_COLLAPSE_CHARS", 1000)
    if collapses?(text, lines, chars), do: keep(text, lines), else: text
  end

  @doc "Whether a paste of `text` collapses to a marker. A limit of 0 is no limit."
  @spec collapses?(String.t(), non_neg_integer(), non_neg_integer()) :: boolean()
  def collapses?(text, line_limit, char_limit) do
    n_lines = line_count(text)
    (line_limit > 0 and n_lines > line_limit) or (char_limit > 0 and String.length(text) > char_limit)
  end

  @doc "Keep `text` and return its marker."
  @spec keep(String.t(), non_neg_integer()) :: String.t()
  def keep(text, line_limit) do
    n = Store.keep_paste(:text, text)
    n_lines = line_count(text)

    if line_limit > 0 and n_lines > line_limit,
      do: "[paste ##{n} +#{n_lines} lines]",
      else: "[paste ##{n} #{String.length(text)} chars]"
  end

  @doc """
  `line` with every kept paste's marker replaced by the paste, in one pass,
  so a marker inside a paste stays as it is. Unknown markers stay as written.
  """
  @spec expand(String.t()) :: String.t()
  def expand(line) do
    if String.contains?(line, "[paste #") do
      Regex.replace(@paste_marker, line, fn whole, n ->
        Store.paste(:text, String.to_integer(n)) || whole
      end)
    else
      line
    end
  end

  @doc "The kept images `line` names, in order, each once: `[{marker, mime, bytes}]`."
  @spec images(String.t()) :: [{String.t(), String.t(), binary()}]
  def images(line) do
    @image_marker
    |> Regex.scan(line)
    |> Enum.uniq()
    |> Enum.flat_map(fn [marker, n] ->
      case Store.paste(:image, String.to_integer(n)) do
        {mime, bytes} -> [{marker, mime, bytes}]
        nil -> []
      end
    end)
  end

  @doc "Length in graphemes of a paste or image marker that ends `text`, else 0."
  @spec trailing_marker_length(String.t()) :: non_neg_integer()
  def trailing_marker_length(text) do
    case Regex.run(@trailing_marker, text) do
      [m] -> String.length(m)
      _ -> 0
    end
  end

  @doc """
  Read the clipboard image, keep it, and return `{:ok, "[image #N]"}`, or
  `{:error, line}` with one line for the operator. Blocks up to 5 s; call it
  off the UI process.
  """
  @spec read_clipboard_image(map()) :: {:ok, String.t()} | {:error, String.t()}
  def read_clipboard_image(env \\ System.get_env()) do
    with {:ok, [cmd | args]} <- clipboard_command(env),
         {:ok, path} <- find(cmd),
         {:ok, bytes} <- run(path, args, cmd),
         {:ok, mime} <- image_mime(bytes) do
      {:ok, "[image ##{Store.keep_paste(:image, {mime, bytes})}]"}
    end
  end

  @doc false
  def clipboard_command(env) do
    configured = String.trim(Store.get_var("PASTE_IMAGE_COMMAND", ""))

    cond do
      configured != "" ->
        case OptionParser.split(configured) do
          [] -> {:error, "Clipboard image not read: PASTE_IMAGE_COMMAND: empty command"}
          argv -> {:ok, argv}
        end

      present?(env["WAYLAND_DISPLAY"]) ->
        {:ok, @wayland}

      present?(env["DISPLAY"]) ->
        {:ok, @x11}

      true ->
        {:error, "No clipboard: no Wayland or X11 display. PASTE_IMAGE_COMMAND names a command that prints the image."}
    end
  end

  @doc "The image mime type of `bytes`, read from its first bytes."
  @spec image_mime(binary()) :: {:ok, String.t()} | {:error, String.t()}
  def image_mime(<<0x89, "PNG", _::binary>>), do: {:ok, "image/png"}
  def image_mime(<<0xFF, 0xD8, 0xFF, _::binary>>), do: {:ok, "image/jpeg"}
  def image_mime(<<"GIF8", _::binary>>), do: {:ok, "image/gif"}
  def image_mime(<<"RIFF", _::binary-size(4), "WEBP", _::binary>>), do: {:ok, "image/webp"}
  def image_mime(_), do: {:error, "No image on the clipboard."}

  defp find(cmd) do
    case System.find_executable(cmd) do
      nil -> {:error, "Clipboard image not read: #{cmd} is not installed."}
      path -> {:ok, path}
    end
  end

  # The clipboard tool runs in a task so a hung tool costs @timeout_ms at most.
  defp run(path, args, cmd) do
    task = Task.async(fn -> System.cmd(path, args) end)

    case Task.yield(task, @timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {bytes, 0}} -> {:ok, bytes}
      {:ok, {_bytes, _code}} -> {:error, "No image on the clipboard."}
      nil -> {:error, "Clipboard image not read: #{cmd}: timed out after #{div(@timeout_ms, 1000)}s"}
    end
  end

  defp present?(v), do: is_binary(v) and v != ""

  defp line_count(text), do: length(String.split(text, "\n"))

  defp limit(var, default) do
    case Integer.parse(Store.get_var(var, "")) do
      {n, ""} when n >= 0 -> n
      _ -> default
    end
  end
end
