# A scripted ACP agent for the transport test: one JSON-RPC object per line
# on stdin/stdout. A prompt streams a thought, text split across chunks, a
# tool call, asks permission, then reports the option the client chose.
defmodule FakeAcp do
  def loop do
    case IO.gets("") do
      :eof -> :ok
      line -> line |> JSON.decode!() |> handle(); loop()
    end
  end

  defp handle(%{"id" => id, "method" => "initialize"}) do
    out(%{jsonrpc: "2.0", id: id, result: %{protocolVersion: 1, agentInfo: %{name: "fake", version: "9"}, agentCapabilities: %{promptCapabilities: %{image: true}}}})
  end

  defp handle(%{"id" => id, "method" => "session/new"}) do
    out(%{jsonrpc: "2.0", id: id, result: %{sessionId: "s1"}})
  end

  # A prompt whose text starts with "blocks" answers with what it received.
  defp handle(%{"id" => id, "method" => "session/prompt", "params" => %{"prompt" => [%{"text" => "blocks" <> _ = text} | images]}}) do
    kinds = Enum.map_join(images, ",", &"#{&1["type"]}:#{&1["mimeType"]}:#{byte_size(Base.decode64!(&1["data"]))}")
    update(%{sessionUpdate: "agent_message_chunk", content: %{type: "text", text: "got #{byte_size(text)} bytes [#{kinds}]\n"}})
    out(%{jsonrpc: "2.0", id: id, result: %{stopReason: "end_turn"}})
  end

  defp handle(%{"id" => id, "method" => "session/prompt", "params" => %{"prompt" => [%{"text" => text}]}}) do
    update(%{sessionUpdate: "agent_thought_chunk", content: %{type: "text", text: "pondering #{text}\n"}})
    update(%{sessionUpdate: "agent_message_chunk", content: %{type: "text", text: "hello\nwor"}})
    update(%{sessionUpdate: "agent_message_chunk", content: %{type: "text", text: "ld"}})
    update(%{sessionUpdate: "tool_call", toolCallId: "t1", title: "shell", kind: "execute", status: "pending", rawInput: %{command: "ls"}})

    out(%{jsonrpc: "2.0", id: 900, method: "session/request_permission",
          params: %{sessionId: "s1", toolCall: %{toolCallId: "t1", title: "shell", rawInput: %{command: "ls"}},
                    options: [%{optionId: "allow", name: "Allow once", kind: "allow_once"},
                              %{optionId: "deny", name: "Reject once", kind: "reject_once"}]}})

    %{"id" => 900, "result" => %{"outcome" => outcome}} = JSON.decode!(IO.gets(""))
    chose = outcome["optionId"] || outcome["outcome"]
    update(%{sessionUpdate: "tool_call_update", toolCallId: "t1", status: "completed", content: [%{type: "content", content: %{type: "text", text: "a.txt\nb.txt"}}]})
    update(%{sessionUpdate: "agent_message_chunk", content: %{type: "text", text: "\nchose #{chose}"}})
    out(%{jsonrpc: "2.0", id: id, result: %{stopReason: "end_turn"}})
  end

  defp handle(%{"method" => "session/cancel"}), do: :ok
  defp handle(%{"id" => id}), do: out(%{jsonrpc: "2.0", id: id, error: %{code: -32601, message: "nope"}})
  defp handle(_), do: :ok

  defp update(u), do: out(%{jsonrpc: "2.0", method: "session/update", params: %{sessionId: "s1", update: u}})
  defp out(map), do: IO.write([JSON.encode!(map), "\n"])
end

FakeAcp.loop()
