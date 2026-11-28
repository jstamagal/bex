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
