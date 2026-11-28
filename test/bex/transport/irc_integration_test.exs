defmodule Bex.Transport.IRCIntegrationTest do
  use ExUnit.Case

  alias Bex.Bus
  alias Bex.Event
  alias Bex.Transport
  alias Bex.Transport.IRC

  test "connects to a live TCP mock IRCd, answers PING, joins channel, and exchanges PRIVMSG" do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, packet: :line, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    parent = self()

    server_pid =
      spawn_link(fn ->
        {:ok, client} = :gen_tcp.accept(listen, 5_000)
        {:ok, cap_line} = :gen_tcp.recv(client, 0, 5_000)
        send(parent, {:ircd_cap, cap_line})
        {:ok, nick_line} = :gen_tcp.recv(client, 0, 5_000)
        {:ok, user_line} = :gen_tcp.recv(client, 0, 5_000)
        send(parent, {:ircd_got, nick_line, user_line})

        :gen_tcp.send(client, ":mock.ircd 001 testape :Welcome to mock.ircd\r\n")
        :gen_tcp.send(client, "PING :token123\r\n")

        {:ok, pong_line} = :gen_tcp.recv(client, 0, 5_000)
        send(parent, {:ircd_pong, pong_line})

        {:ok, join_line} = :gen_tcp.recv(client, 0, 5_000)
        send(parent, {:ircd_join, join_line})
        :gen_tcp.send(client, ":testape!u@h JOIN :#thedraw\r\n")
        :gen_tcp.send(client, ":friend!f@h PRIVMSG #thedraw :yo from ircd\r\n")

        {:ok, msg_line} = :gen_tcp.recv(client, 0, 5_000)
        send(parent, {:ircd_privmsg, msg_line})

        :gen_tcp.close(client)
        :gen_tcp.close(listen)
      end)

    Bus.subscribe(:events)

    {:ok, pid} =
      Transport.start_transport(IRC,
        id: "mock.ircd",
        host: "127.0.0.1",
        port: port,
        tls?: false,
        nick: "testape"
      )

    assert_receive {:ircd_cap, "CAP LS 302\r\n"}, 2_000
    assert_receive {:ircd_got, "NICK testape\r\n", "USER bex 0 * :Bex Elixir/ExRatatui Client\r\n"}, 2_000
    assert_receive {:ircd_pong, "PONG :token123\r\n"}, 2_000

    assert :ok = IRC.join(pid, "#thedraw")
    assert_receive {:ircd_join, "JOIN #thedraw\r\n"}, 2_000

    assert_receive {:bex_bus, :events, %Event{type: :privmsg, source: "friend", target: "#thedraw", text: "yo from ircd"}},
                   2_000

    assert :ok = IRC.send_msg(pid, "#thedraw", "wHATZ uP dEWDLEBOiZ")
    assert_receive {:ircd_privmsg, "PRIVMSG #thedraw :wHATZ uP dEWDLEBOiZ\r\n"}, 2_000

    Transport.stop("mock.ircd", "done")
    ref = Process.monitor(server_pid)
    assert_receive {:DOWN, ^ref, :process, ^server_pid, _}, 2_000
  end
end
