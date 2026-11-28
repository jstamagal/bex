defmodule Bex.FormatTest do
  use ExUnit.Case

  alias Bex.Format
  alias Bex.Store
  alias ExRatatui.Text.{Line, Span}

  setup do
    Store.load_defaults()
    :ok
  end

  test "FSET BANNER %K4*%K%K0*%K%K12*%K compiles to red, white, and blue 24-bit RGB spans" do
    Store.put_fset("BANNER", "%K4*%K%K0*%K%K12*%K")
    %Line{spans: spans} = Format.render_fset("BANNER")

    assert Enum.map(spans, & &1.content) == ["*", "*", "*"]
    assert Enum.at(spans, 0).style.fg == {:rgb, 255, 0, 0}
    assert Enum.at(spans, 1).style.fg == {:rgb, 255, 255, 255}
    assert Enum.at(spans, 2).style.fg == {:rgb, 0, 0, 252}
  end

  test "supports both %K and %C 99-colour codes plus fg,bg and modifiers" do
    %Line{spans: spans} = Format.to_line("%B%K09,02hi%K%B %C94dim%n plain")

    assert [
             %Span{content: "hi", style: s1},
             %Span{content: " ", style: s2},
             %Span{content: "dim", style: s3},
             %Span{content: " plain", style: s4}
           ] = spans

    assert s1.fg == {:rgb, 0, 252, 0}
    assert s1.bg == {:rgb, 0, 0, 127}
    assert :bold in s1.modifiers
    assert s2.fg == nil
    assert s3.fg == {:rgb, 129, 129, 129}
    assert s4.fg == nil
    assert s4.modifiers == []
  end

  test "expands positional $0, $1-, $*, $BANNER, and context expandos" do
    Store.put_fset("BANNER", "%K4*%K%K0*%K%K12*%K")
    out = Format.expand("$BANNER [$C] <$0> $1-", ["alice", "hello", "world"], %{c: "#thedraw"})
    assert out == "%K4*%K%K0*%K%K12*%K [#thedraw] <alice> hello world"
    assert Format.strip_codes(out) == "*** [#thedraw] <alice> hello world"
  end

  test "text inside an argument is not expanded again" do
    out = Format.expand("<$0> $1-", ["me", "echo", "$HOME", "$$", "$0"], %{})
    assert out == "<me> echo $HOME $$ $0"
    assert Format.expand("cost $$5", [], %{}) == "cost $5"
    assert Format.strip_codes(Format.escape("100%K4 done")) == "100%K4 done"
  end

  test "theme switching updates 24-bit palette slots immediately" do
    assert :ok = Store.load_theme("bitchx")
    assert Store.palette_rgb(4) == {:rgb, 255, 85, 85}

    assert :ok = Store.load_theme("bx")
    assert Store.palette_rgb(4) == {:rgb, 239, 68, 68}
  end
end
