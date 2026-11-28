defmodule Bex.PastesTest do
  use ExUnit.Case

  alias Bex.Pastes
  alias Bex.Store
  alias Bex.TUI.Input

  setup do
    for v <- ~w(PASTE_COLLAPSE_LINES PASTE_COLLAPSE_CHARS PASTE_IMAGE_COMMAND), do: Store.set_var(v, "")
    :ok
  end

  test "small pastes stay as text, large ones collapse to a marker that expands back" do
    assert Pastes.for_input("one\r\ntwo") == "one\ntwo"

    big = Enum.map_join(1..12, "\n", &"row #{&1}")
    marker = Pastes.for_input(big)
    assert marker =~ ~r/^\[paste #\d+ \+12 lines\]$/
    assert Pastes.expand("see #{marker} ok") == "see #{big} ok"

    long = String.duplicate("x", 1500)
    chars = Pastes.for_input(long)
    assert chars =~ ~r/^\[paste #\d+ 1500 chars\]$/
    assert Pastes.expand(chars) == long
  end

  test "limits come from /set and 0 means no limit" do
    Store.set_var("PASTE_COLLAPSE_LINES", "0")
    Store.set_var("PASTE_COLLAPSE_CHARS", "0")
    big = String.duplicate("a\n", 50)
    assert Pastes.for_input(big) == big
  end

  test "expand is one pass and leaves unknown markers alone" do
    inner = Pastes.keep("has [paste #999999 +3 lines] inside", 10)
    assert Pastes.expand(inner) == "has [paste #999999 +3 lines] inside"
    assert Pastes.expand("[paste #999998 4 chars]") == "[paste #999998 4 chars]"
  end

  test "images/1 finds kept images once each, in order" do
    n = Store.keep_paste(:image, {"image/png", "PNGBYTES"})
    assert [{m, "image/png", "PNGBYTES"}] = Pastes.images("[image ##{n}] and [image ##{n}] and [image #999999]")
    assert m == "[image ##{n}]"
  end

  test "image_mime reads magic bytes" do
    assert Pastes.image_mime(<<0x89, "PNG", 1, 2>>) == {:ok, "image/png"}
    assert Pastes.image_mime(<<0xFF, 0xD8, 0xFF, 0>>) == {:ok, "image/jpeg"}
    assert Pastes.image_mime("RIFF1234WEBPxx") == {:ok, "image/webp"}
    assert Pastes.image_mime("hello") == {:error, "No image on the clipboard."}
  end

  test "read_clipboard_image keeps what PASTE_IMAGE_COMMAND prints" do
    path = Path.join(System.tmp_dir!(), "bex_test_clip.png")
    File.write!(path, <<0x89, "PNG", "rest">>)
    Store.set_var("PASTE_IMAGE_COMMAND", "cat #{path}")
    assert {:ok, "[image #" <> _ = marker} = Pastes.read_clipboard_image(%{})
    assert [{^marker, "image/png", _}] = Pastes.images(marker)

    Store.set_var("PASTE_IMAGE_COMMAND", "")
    assert {:error, "No clipboard" <> _} = Pastes.read_clipboard_image(%{})
    File.rm(path)
  end

  test "backspace removes a whole marker" do
    inp = Input.new() |> Input.insert("hi [paste #3 +12 lines]")
    assert Input.text(Input.backspace(inp)) == "hi "
    assert Input.text(Input.backspace(Input.insert(Input.new(), "hi [image #2]"))) == "hi "
    assert Input.text(Input.backspace(Input.insert(Input.new(), "hi ]"))) == "hi "
  end
end
