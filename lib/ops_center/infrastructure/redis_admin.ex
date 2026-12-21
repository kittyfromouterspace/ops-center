defmodule OpsCenter.Infrastructure.RedisAdmin do
  @moduledoc """
  Minimal RESP2 client for the host-managed Redis service (B-4732) —
  just enough admin surface (PING, ACL, INFO) with no new dependency.

  Hosts come from `config :ops_center, :redis_hosts`
  (env `REDIS_HOSTS_JSON` in runtime.exs):
  `%{"compute1" => %{"host" => "172.20.4.1", "port" => 6379}}`
  (B-5085: port is each host's **direct** container port, not the
  HAProxy frontend — on the replica host the frontend forwards to the
  primary, so per-host ACL changes would never reach the replica).

  Admin calls log in as `opscenter-admin` when
  `config :ops_center, :redis_admin_password` is set (env
  `REDIS_ADMIN_PASSWORD`); the redis role creates that user and turns
  the open `default` user off. Every ACL change is followed by
  `ACL SAVE` so project users survive a Redis restart.

  ACL model: one user per project slug (`ACL SETUSER <slug> on
  >password ~* &* allcommands`). Key-pattern isolation (`~<slug>:*`)
  would break frameworks that don't prefix their keys (Laravel's
  default cache/queue prefixes), so v1 isolation is authentication +
  the documented prefix convention (BullMQ `prefix`, Predis `prefix`
  option), same trust class as the shared PostgreSQL cluster.
  Per-project Redis containers remain the hard-isolation upgrade path.
  """

  require Logger

  @type reply :: {:ok, term()} | {:error, term()}

  @admin_user "opscenter-admin"

  @doc "Configured Redis hosts."
  @spec hosts() :: map()
  def hosts, do: Application.get_env(:ops_center, :redis_hosts, %{})

  @spec host_config(String.t()) :: {:ok, map()} | {:error, :no_redis_host}
  def host_config(server) do
    case Map.fetch(hosts(), server) do
      {:ok, cfg} -> {:ok, cfg}
      :error -> {:error, :no_redis_host}
    end
  end

  @spec host_names() :: [String.t()]
  def host_names, do: hosts() |> Map.keys() |> Enum.sort()

  @spec ping(String.t()) :: :ok | {:error, term()}
  def ping(server) do
    case command(server, ["PING"]) do
      {:ok, "PONG"} -> :ok
      {:ok, other} -> {:error, {:unexpected_ping_reply, other}}
      {:error, _} = error -> error
    end
  end

  @spec set_acl_user(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def set_acl_user(server, user, password) when is_binary(user) and is_binary(password) do
    case command(server, [
           "ACL",
           "SETUSER",
           user,
           "reset",
           "on",
           ">" <> password,
           "~*",
           "&*",
           "allcommands"
         ]) do
      {:ok, _} -> save_acl(server)
      {:error, _} = error -> error
    end
  end

  @spec del_acl_user(String.t(), String.t()) :: :ok | {:error, term()}
  def del_acl_user(server, user) do
    case command(server, ["ACL", "DELUSER", user]) do
      {:ok, _} -> save_acl(server)
      {:error, _} = error -> error
    end
  end

  # B-5085: persist runtime ACL changes to the role's aclfile. An
  # instance started by an older role has no aclfile; that is logged,
  # not fatal, so provisioning keeps working until the role is re-run.
  defp save_acl(server) do
    case command(server, ["ACL", "SAVE"]) do
      {:ok, _} ->
        :ok

      {:error, {:redis, "ERR This Redis instance is not configured to use an ACL file" <> _}} ->
        Logger.warning("RedisAdmin: #{server} has no ACL file; ACL change not persisted (re-run the redis role)")

        :ok

      {:error, _} = error ->
        error
    end
  end

  @spec acl_users(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def acl_users(server) do
    case command(server, ["ACL", "LIST"]) do
      {:ok, lines} when is_list(lines) ->
        users =
          Enum.flat_map(lines, fn line ->
            case String.split(to_string(line), " ") do
              ["user", name | _] -> [name]
              _ -> []
            end
          end)

        {:ok, users}

      {:ok, _} ->
        {:ok, []}

      {:error, _} = error ->
        error
    end
  end

  @doc "Parsed INFO section as a string-keyed map (e.g. INFO memory for maxmemory)."
  @spec info(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def info(server, section) do
    case command(server, ["INFO", section]) do
      {:ok, bulk} when is_binary(bulk) ->
        parsed =
          bulk
          |> String.split("\n", trim: true)
          |> Enum.reject(&String.starts_with?(&1, "#"))
          |> Map.new(fn line ->
            case String.split(line, ":", parts: 2) do
              [k, v] -> {k, v}
              [k] -> {k, ""}
            end
          end)

        {:ok, parsed}

      {:ok, _} ->
        {:ok, %{}}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Run one command. `auth` is an optional `{user, password}` ACL user;
  it defaults to the configured admin login (none when no
  `:redis_admin_password` is set).
  """
  @spec command(String.t(), [binary()], {binary(), binary()} | nil) :: reply()
  def command(server, args, auth \\ admin_auth()) do
    with {:ok, cfg} <- host_config(server),
         {:ok, sock} <-
           :gen_tcp.connect(
             String.to_charlist(cfg["host"] || "127.0.0.1"),
             cfg["port"] || 6379,
             [:binary, active: false],
             5_000
           ) do
      try do
        with :ok <- maybe_auth(sock, auth),
             :ok <- send_command(sock, args) do
          read_reply(sock, "")
        end
      after
        :gen_tcp.close(sock)
      end
    end
  end

  defp admin_auth do
    case Application.get_env(:ops_center, :redis_admin_password) do
      password when is_binary(password) and password != "" -> {@admin_user, password}
      _ -> nil
    end
  end

  defp maybe_auth(_sock, nil), do: :ok

  defp maybe_auth(sock, {user, password}) do
    case send_command(sock, ["AUTH", user, password]) do
      :ok -> sock |> read_reply("") |> ok_or_error()
      error -> error
    end
  end

  defp ok_or_error({:ok, "OK"}), do: :ok
  defp ok_or_error({:ok, _}), do: :ok
  defp ok_or_error({:error, _} = error), do: error

  defp send_command(sock, args) do
    payload =
      IO.iodata_to_binary([
        "*#{length(args)}\r\n"
        | Enum.map(args, fn arg ->
            arg = to_string(arg)
            ["$", Integer.to_string(byte_size(arg)), "\r\n", arg, "\r\n"]
          end)
      ])

    case :gen_tcp.send(sock, payload) do
      :ok -> :ok
      {:error, reason} -> {:error, {:redis_send, reason}}
    end
  end

  # --- RESP parsing with a manual buffer -------------------------------------
  # One command per connection, so leftover buffer after the top-level
  # reply is irrelevant; array elements thread it explicitly.

  defp read_reply(sock, buffer) do
    case read_reply_buffered(sock, buffer) do
      {:ok, value, _rest} -> {:ok, value}
      {:error, _} = error -> error
    end
  end

  defp read_reply_buffered(sock, buffer) do
    case read_line(sock, buffer) do
      {:ok, {type, line}, buffer} -> parse_reply_buffered(sock, type, line, buffer)
      {:error, _} = error -> error
    end
  end

  defp parse_reply_buffered(_sock, "+", line, buffer), do: {:ok, line, buffer}
  defp parse_reply_buffered(_sock, "-", line, _buffer), do: {:error, {:redis, line}}
  defp parse_reply_buffered(_sock, ":", line, buffer), do: {:ok, parse_int(line), buffer}

  defp parse_reply_buffered(sock, "$", line, buffer) do
    case parse_int(line) do
      -1 ->
        {:ok, nil, buffer}

      len when is_integer(len) and len >= 0 ->
        case read_bytes(sock, buffer, len + 2) do
          {:ok, data, rest} -> {:ok, binary_part(data, 0, len), rest}
          {:error, _} = error -> error
        end

      _ ->
        {:error, :bad_redis_reply}
    end
  end

  defp parse_reply_buffered(sock, "*", line, buffer) do
    case parse_int(line) do
      -1 ->
        {:ok, nil, buffer}

      count when is_integer(count) and count >= 0 ->
        read_array_buffered(sock, buffer, count, [])
    end
  end

  defp parse_reply_buffered(_sock, _type, _line, _buffer), do: {:error, :bad_redis_reply}

  defp read_array_buffered(_sock, buffer, 0, acc), do: {:ok, Enum.reverse(acc), buffer}

  defp read_array_buffered(sock, buffer, n, acc) do
    case read_reply_buffered(sock, buffer) do
      {:ok, value, rest} -> read_array_buffered(sock, rest, n - 1, [value | acc])
      {:error, _} = error -> error
    end
  end

  defp read_line(sock, buffer) do
    case :binary.match(buffer, "\r\n") do
      {idx, 2} when idx >= 1 ->
        line = binary_part(buffer, 0, idx)
        rest = binary_part(buffer, idx + 2, byte_size(buffer) - idx - 2)
        {:ok, {binary_part(line, 0, 1), binary_part(line, 1, byte_size(line) - 1)}, rest}

      {0, 2} ->
        # stray CRLF — skip it and read the next line
        read_line(sock, binary_part(buffer, 2, byte_size(buffer) - 2))

      :nomatch ->
        case :gen_tcp.recv(sock, 0, 5_000) do
          {:ok, data} -> read_line(sock, buffer <> data)
          {:error, reason} -> {:error, {:redis_recv, reason}}
        end
    end
  end

  defp read_bytes(_sock, buffer, n) when byte_size(buffer) >= n do
    {:ok, binary_part(buffer, 0, n), binary_part(buffer, n, byte_size(buffer) - n)}
  end

  defp read_bytes(sock, buffer, n) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, data} -> read_bytes(sock, buffer <> data, n)
      {:error, reason} -> {:error, {:redis_recv, reason}}
    end
  end

  defp parse_int(str) do
    case Integer.parse(str) do
      {int, _} -> int
      :error -> -2
    end
  end
end
