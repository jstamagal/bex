defmodule Bex.TUI.InputTest do
  use ExUnit.Case, async: true

  alias Bex.TUI.Input

  test "grapheme-safe editing, emacs kills, and history" do
    inp =
      Input.new()
      |> Input.insert("hello 🦍 world")
      |> Input.move_left()
      |> Input.move_left()
      |> Input.backspace()

    assert Input.text(inp) == "hello 🦍 wold"

    inp2 = inp |> Input.move_home() |> Input.kill_to_end()
    assert Input.text(inp2) == ""

    {submitted, inp3} =
      Input.new()
      |> Input.insert("first cmd")
      |> Input.submit()

    assert submitted == "first cmd"
    assert Input.text(inp3) == ""

    recalled = Input.history_prev(inp3)
    assert Input.text(recalled) == "first cmd"
    assert Input.text(Input.history_next(recalled)) == ""
  end

  defp rows_text(lines), do: Enum.map(lines, fn l -> Enum.map_join(l.spans, & &1.content) end)

  test "layout wraps the prompt and text by width and reports total rows" do
    s = %ExRatatui.Style{}
    inp = Input.new() |> Input.insert("abcdefghij")
    {lines, total} = Input.layout(inp, "> ", 5, 10, s, s, s)
    # "> abcdefghij" + cursor cell = 13 cells -> 3 rows of 5
    assert total == 3
    assert rows_text(lines) == ["> abc", "defgh", "ij "]
  end

  test "layout keeps the cursor row on screen when the text outgrows max_rows" do
    s = %ExRatatui.Style{}
    inp = Input.new() |> Input.insert(String.duplicate("x", 40) <> "END")
    {lines, total} = Input.layout(inp, "> ", 10, 2, s, s, s)
    assert total == 5
    assert length(lines) == 2
    assert List.last(rows_text(lines)) =~ "END"

    {top, _} = Input.layout(Input.move_home(inp), "> ", 10, 2, s, s, s)
    assert hd(rows_text(top)) =~ "> "
  end

  test "wide graphemes take two columns and never straddle the edge" do
    s = %ExRatatui.Style{}
    assert Input.grapheme_width("🦍") == 2
    assert Input.grapheme_width("a") == 1
    {lines, _} = Input.layout(Input.new() |> Input.insert("ab🦍"), "", 3, 5, s, s, s)
    assert rows_text(lines) == ["ab", "🦍 "]
  end

  test "paste keeps line breaks, turns tabs to spaces, drops other controls" do
    inp = Input.new() |> Input.insert("say: ") |> Input.paste("one\r\n\ttwo\u0007\rthree")
    assert Input.text(inp) == "say: one\n    two\nthree"
    assert inp.cursor == length(String.graphemes(Input.text(inp)))
  end

  test "a pasted line break shows as ↵ and ends its row" do
    s = %ExRatatui.Style{}
    {lines, total} = Input.layout(Input.new() |> Input.paste("ab\ncd"), "> ", 20, 10, s, s, s)
    assert total == 2
    assert rows_text(lines) == ["> ab↵", "cd "]
  end

  test "tab completion completes slash commands and channel nicks" do
    cmd_done =
      Input.new()
      |> Input.insert("/th")
      |> Input.tab_complete(["theme", "topic"], ["@sERFR97", "+agent01"])

    assert Input.text(cmd_done) == "/theme "

    nick_done =
      Input.new()
      |> Input.insert("ag")
      |> Input.tab_complete(["theme"], ["@sERFR97", "+agent01"])

    assert Input.text(nick_done) == "agent01: "
  end

  test "kill ring, yank, word moves, alt+d" do
    inp = Input.new() |> Input.insert("one two three")
    inp = Input.kill_prev_word(inp)
    assert Input.text(inp) == "one two "
    inp = inp |> Input.move_home() |> Input.yank()
    assert Input.text(inp) == "threeone two "

    inp = Input.new() |> Input.insert("alpha beta gamma") |> Input.move_home() |> Input.word_right()
    assert inp.cursor == 5
    inp = Input.kill_next_word(inp)
    assert Input.text(inp) == "alpha gamma"
    inp = inp |> Input.move_end() |> Input.word_left()
    assert inp.cursor == 6
  end

  test "tab cycles candidates and completes #channels" do
    inp = Input.new() |> Input.insert("a")
    inp = Input.tab_complete(inp, [], ["alice", "amy"])
    assert Input.text(inp) == "alice: "
    inp = Input.tab_complete(inp, [], ["alice", "amy"])
    assert Input.text(inp) == "amy: "
    inp = Input.tab_complete(inp, [], ["alice", "amy"])
    assert Input.text(inp) == "alice: "

    chan = Input.new() |> Input.insert("/join #th") |> Input.tab_complete(["join"], [], ["#thedraw", "#other"])
    assert Input.text(chan) == "/join #thedraw "
  end

  test "insert drops control bytes" do
    assert Input.new() |> Input.insert("a\e[31mb\x07c\nd") |> Input.text() == "a[31mbc d"
  end
end
