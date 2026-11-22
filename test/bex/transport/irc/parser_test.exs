defmodule Bex.Transport.IRC.ParserTest do
  use ExUnit.Case, async: true

  alias Bex.Transport.IRC.Parser

  test "parses standard PRIVMSG with nick!user@host prefix and trailing param" do
    {:ok, msg} = Parser.parse(":sERFR97!~surfer@dialup.mindspring.com PRIVMSG #thedraw :wHATZ uP dEWDLEBOiZ\r\n")
    assert msg.nick == "sERFR97"
    assert msg.user == "~surfer"
    assert msg.host == "dialup.mindspring.com"
    assert msg.command == "PRIVMSG"
    assert msg.params == ["#thedraw", "wHATZ uP dEWDLEBOiZ"]
  end

  test "parses IRCv3 message tags" do
    {:ok, msg} = Parser.parse("@time=2026-11-22T10:00:00Z;badge=op\\:1 :alice!a@b PRIVMSG #dev :hi :there")
    assert msg.tags["time"] == "2026-11-22T10:00:00Z"
    assert msg.tags["badge"] == "op;1"
    assert msg.command == "PRIVMSG"
    assert msg.params == ["#dev", "hi :there"]
  end

  test "parses PING and numeric replies" do
    {:ok, ping} = Parser.parse("PING :irc.prison.net")
    assert ping.command == "PING"
    assert ping.params == ["irc.prison.net"]

    {:ok, num} = Parser.parse(":irc.prison.net 353 sERFR97 = #thedraw :@sERFR97 +bot1 ape")
    assert num.command == "353"
    assert num.params == ["sERFR97", "=", "#thedraw", "@sERFR97 +bot1 ape"]
  end

  test "parses and formats CTCP ACTION" do
    ctcp = Parser.format_ctcp("ACTION", "cracks open Dr Pepper")
    assert Parser.parse_ctcp(ctcp) == {:ctcp, "ACTION", "cracks open Dr Pepper"}
    assert Parser.parse_ctcp("normal text") == :not_ctcp
  end

  test "rejects empty lines" do
    assert Parser.parse("   \r\n") == {:error, :empty}
  end
end
