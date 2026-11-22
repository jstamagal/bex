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
end
