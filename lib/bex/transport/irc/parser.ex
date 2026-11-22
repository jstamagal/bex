defmodule Bex.Transport.IRC.Parser do
  @moduledoc """
  Pure RFC 1459 / RFC 2812 / IRCv3 message parser and CTCP helper.
  Zero network I/O — fully unit-testable.
  """

  defmodule Message do
    @type t :: %__MODULE__{
            tags: map(),
            prefix: String.t() | nil,
            nick: String.t() | nil,
            user: String.t() | nil,
            host: String.t() | nil,
            command: String.t(),
            params: [String.t()],
            raw: String.t()
          }

    defstruct tags: %{},
              prefix: nil,
              nick: nil,
              user: nil,
              host: nil,
              command: "",
              params: [],
              raw: ""
  end

  @spec parse(String.t()) :: {:ok, Message.t()} | {:error, :empty}
  def parse(raw_line) when is_binary(raw_line) do
    line = raw_line |> String.trim_trailing("\n") |> String.trim_trailing("\r")

    if String.trim(line) == "" do
      {:error, :empty}
    else
      {tags, rest} = parse_tags(line)
      {prefix, rest} = parse_prefix(rest)
      {nick, user, host} = split_prefix(prefix)
      {command, params} = parse_command_and_params(rest)

      {:ok,
       %Message{
         tags: tags,
         prefix: prefix,
         nick: nick,
         user: user,
         host: host,
         command: String.upcase(command),
         params: params,
         raw: line
       }}
    end
  end

  @spec parse_ctcp(String.t()) :: {:ctcp, String.t(), String.t()} | :not_ctcp
  def parse_ctcp(<<1, rest::binary>>) do
    inner = String.trim_trailing(rest, <<1>>)

    case String.split(inner, " ", parts: 2) do
      [cmd, arg] -> {:ctcp, String.upcase(cmd), arg}
      [cmd] -> {:ctcp, String.upcase(cmd), ""}
    end
  end

  def parse_ctcp(_), do: :not_ctcp

  @spec format_ctcp(String.t(), String.t()) :: String.t()
  def format_ctcp(cmd, ""), do: <<1>> <> String.upcase(cmd) <> <<1>>
  def format_ctcp(cmd, arg), do: <<1>> <> String.upcase(cmd) <> " " <> arg <> <<1>>

  defp parse_tags("@" <> rest) do
    case String.split(rest, " ", parts: 2) do
      [tag_str, tail] ->
        tags =
          tag_str
          |> String.split(";", trim: true)
          |> Map.new(fn pair ->
            case String.split(pair, "=", parts: 2) do
              [k, v] -> {k, unescape_tag(v)}
              [k] -> {k, true}
            end
          end)

        {tags, String.trim_leading(tail)}

      [_] ->
        {%{}, ""}
    end
  end

  defp parse_tags(line), do: {%{}, line}

  defp unescape_tag(v) do
    v
    |> String.replace("\\:", ";")
    |> String.replace("\\s", " ")
    |> String.replace("\\r", "\r")
    |> String.replace("\\n", "\n")
    |> String.replace("\\\\", "\\")
  end

  defp parse_prefix(":" <> rest) do
    case String.split(rest, " ", parts: 2) do
      [prefix, tail] -> {prefix, String.trim_leading(tail)}
      [prefix] -> {prefix, ""}
    end
  end

  defp parse_prefix(line), do: {nil, line}

  defp split_prefix(nil), do: {nil, nil, nil}

  defp split_prefix(prefix) do
    case String.split(prefix, "!", parts: 2) do
      [nick, user_host] ->
        case String.split(user_host, "@", parts: 2) do
          [user, host] -> {nick, user, host}
          [user] -> {nick, user, nil}
        end

      [server_or_nick] ->
        {server_or_nick, nil, nil}
    end
  end

  defp parse_command_and_params(line) do
    {head, trailing} = split_trailing(line)
    tokens = String.split(head, " ", trim: true)

    case tokens do
      [] -> {"", []}
      [cmd | mid] -> {cmd, if(trailing != nil, do: mid ++ [trailing], else: mid)}
    end
  end

  defp split_trailing(line) do
    case :binary.match(line, " :") do
      {pos, 2} ->
        {binary_part(line, 0, pos), binary_part(line, pos + 2, byte_size(line) - pos - 2)}

      :nomatch ->
        {line, nil}
    end
  end
end
