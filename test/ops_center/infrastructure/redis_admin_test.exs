defmodule OpsCenter.Infrastructure.RedisAdminTest do
  @moduledoc """
  B-5085: RedisAdmin against a tiny in-process RESP server, which records
  every command it receives and answers from a reply function.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Infrastructure.RedisAdmin

  defmodule FakeRedis do
    @moduledoc false

    def start(test_pid, reply_fun) do
      {:ok, listen} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listen)
      pid = spawn_link(fn -> accept_loop(listen, test_pid, reply_fun) end)
      :ok = :gen_tcp.controlling_process(listen, pid)
      {port, pid}
    end

    defp accept_loop(listen, test_pid, reply_fun) do
      case :gen_tcp.accept(listen) do
        {:ok, sock} ->
          serve(sock, "", test_pid, reply_fun)
          accept_loop(listen, test_pid, reply_fun)

        {:error, _} ->
          :ok
      end
    end

    defp serve(sock, buffer, test_pid, reply_fun) do
      case parse(buffer) do
        {:ok, args, rest} ->
          send(test_pid, {:redis_cmd, args})
          :ok = :gen_tcp.send(sock, reply_fun.(args))
          serve(sock, rest, test_pid, reply_fun)

        :more ->
          case :gen_tcp.recv(sock, 0, 2_000) do
            {:ok, data} -> serve(sock, buffer <> data, test_pid, reply_fun)
            {:error, _} -> :gen_tcp.close(sock)
          end
      end
    end

    defp parse("*" <> rest) do
      with [count, rest] <- String.split(rest, "\r\n", parts: 2),
           {:ok, args, rest} <- parse_bulks(String.to_integer(count), rest, []) do
        {:ok, args, rest}
      else
        _ -> :more
      end
    end

    defp parse(_), do: :more

    defp parse_bulks(0, rest, acc), do: {:ok, Enum.reverse(acc), rest}

    defp parse_bulks(n, "$" <> rest, acc) do
      with [len, rest] <- String.split(rest, "\r\n", parts: 2),
           len = String.to_integer(len),
           <<arg::binary-size(^len), "\r\n", rest::binary>> <- rest do
        parse_bulks(n - 1, rest, [arg | acc])
      else
        _ -> :more
      end
    end

    defp parse_bulks(_, _, _), do: :more
  end

  @ok "+OK\r\n"

  defp start_fake(reply_fun) do
    {port, _pid} = FakeRedis.start(self(), reply_fun)

    Application.put_env(:ops_center, :redis_hosts, %{
      "compute1" => %{"host" => "127.0.0.1", "port" => port}
    })

    port
  end

  setup do
    on_exit(fn ->
      Application.delete_env(:ops_center, :redis_hosts)
      Application.delete_env(:ops_center, :redis_admin_password)
    end)

    :ok
  end

  test "authenticates as opscenter-admin when an admin password is configured" do
    Application.put_env(:ops_center, :redis_admin_password, "admin-pw")

    start_fake(fn
      ["PING"] -> "+PONG\r\n"
      _ -> @ok
    end)

    assert :ok = RedisAdmin.ping("compute1")
    assert_received {:redis_cmd, ["AUTH", "opscenter-admin", "admin-pw"]}
    assert_received {:redis_cmd, ["PING"]}
  end

  test "sends no AUTH when no admin password is configured" do
    start_fake(fn ["PING"] -> "+PONG\r\n" end)

    assert :ok = RedisAdmin.ping("compute1")
    refute_received {:redis_cmd, ["AUTH" | _]}
  end

  test "a refused admin login is an error, not a silent success" do
    Application.put_env(:ops_center, :redis_admin_password, "wrong")

    start_fake(fn
      ["AUTH" | _] -> "-WRONGPASS invalid username-password pair or user is disabled.\r\n"
      _ -> "+PONG\r\n"
    end)

    assert {:error, _} = RedisAdmin.ping("compute1")
    refute_received {:redis_cmd, ["PING"]}
  end

  test "set_acl_user saves the ACL file afterwards" do
    start_fake(fn _ -> @ok end)

    assert :ok = RedisAdmin.set_acl_user("compute1", "app1", "pw")
    assert_received {:redis_cmd, ["ACL", "SETUSER", "app1" | rules]}
    # Pub/sub channels too: Redis 7 denies them by default, and guests used
    # to have them as the open default user (Laravel broadcasting).
    assert "&*" in rules
    assert_received {:redis_cmd, ["ACL", "SAVE"]}
  end

  test "del_acl_user saves the ACL file afterwards" do
    start_fake(fn _ -> ":1\r\n" end)

    assert :ok = RedisAdmin.del_acl_user("compute1", "app1")
    assert_received {:redis_cmd, ["ACL", "DELUSER", "app1"]}
    assert_received {:redis_cmd, ["ACL", "SAVE"]}
  end

  test "an instance without an ACL file still counts as success (older role)" do
    start_fake(fn
      ["ACL", "SAVE"] ->
        "-ERR This Redis instance is not configured to use an ACL file. You may want to specify users via the ACL SETUSER command and then issue a CONFIG REWRITE (assuming you have a Redis configuration file set) in order to store users in the Redis configuration.\r\n"

      _ ->
        @ok
    end)

    assert :ok = RedisAdmin.set_acl_user("compute1", "app1", "pw")
  end

  test "any other ACL SAVE failure is an error" do
    start_fake(fn
      ["ACL", "SAVE"] ->
        "-ERR There was an error trying to save the ACLs. Please check the server logs for more information\r\n"

      _ ->
        @ok
    end)

    assert {:error, _} = RedisAdmin.set_acl_user("compute1", "app1", "pw")
  end

  test "a failed SETUSER is an error and nothing is saved" do
    start_fake(fn
      ["ACL", "SETUSER" | _] -> "-ERR Error in ACL SETUSER modifier\r\n"
      _ -> @ok
    end)

    assert {:error, _} = RedisAdmin.set_acl_user("compute1", "app1", "pw")
    refute_received {:redis_cmd, ["ACL", "SAVE"]}
  end
end
