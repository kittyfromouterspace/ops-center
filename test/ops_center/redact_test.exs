defmodule OpsCenter.RedactTest do
  @moduledoc """
  B-5166: crash reports shipped raw process state to the log store. Secrets
  (bundles, decrypted env maps, tokens, Cloak ciphers) must never reach a
  crash report, a supervisor report or a shipped log line.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Redact

  @canary "canary-s3cr3t-5166"

  describe "redact/1" do
    test "replaces sensitive keys and secret-looking env names" do
      term = [
        slug: "app-a",
        bundle: %{"PORT" => "4000"},
        env: %{"DB_PASSWORD" => @canary, "GITHUB_WEBHOOK_SECRET" => @canary, "PORT" => "4000"},
        ciphers: [default: {Cloak.Ciphers.AES.GCM, tag: "AES.GCM.V1", key: @canary}],
        boot: %{token: @canary}
      ]

      redacted = Redact.redact(term)

      refute inspect(redacted) =~ @canary
      assert redacted[:slug] == "app-a"
      assert redacted[:env]["PORT"] == "4000"
      assert redacted[:env]["DB_PASSWORD"] == "[REDACTED]"
    end

    test "walks structs, tuples and lists" do
      term = {:ok, [%URI{host: "h", userinfo: nil}, {%{"CLOAK_KEYS" => @canary}, %{}}]}
      redacted = Redact.redact(term)

      refute inspect(redacted) =~ @canary
      assert {:ok, [%URI{host: "h"}, {_, %{}}]} = redacted
    end

    test "leaves terms without secrets unchanged" do
      term = [slug: "app-a", memory: 512, ip: {10, 0, 0, 2}, env: %{"PORT" => "4000"}]
      assert Redact.redact(term) == term
    end
  end

  describe "log filter" do
    test "is installed ahead of Elixir's translator" do
      ids = Keyword.keys(:logger.get_primary_config().filters)
      assert :ops_center_redact in ids

      assert Enum.find_index(ids, &(&1 == :ops_center_redact)) <
               Enum.find_index(ids, &(&1 == :logger_translator))
    end

    test "redacts a GenServer crash report" do
      event = %{
        level: :error,
        meta: %{domain: [:otp]},
        msg:
          {:report,
           %{
             label: {:gen_server, :terminate},
             report: %{state: %{bundle_map: %{"K" => @canary}}, reason: :boom}
           }}
      }

      refute inspect(Redact.log_filter(event, [])) =~ @canary
    end
  end

  defmodule Holder do
    @moduledoc false
    use GenServer, restart: :temporary

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def init(opts), do: {:ok, %{opts: opts}}
    def handle_cast(:crash, _state), do: raise("boom: b5166 crash")
  end

  defmodule CaptureHandler do
    @moduledoc false
    def log(event, %{config: %{pid: pid}}), do: send(pid, {:logged, event})
  end

  test "a real crash under a supervisor ships no secret to any handler" do
    :ok = :logger.add_handler(:b5166_capture, CaptureHandler, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(:b5166_capture) end)

    {:ok, sup} = DynamicSupervisor.start_link(strategy: :one_for_one)

    {:ok, pid} =
      DynamicSupervisor.start_child(
        sup,
        {Holder, [slug: "app-a", env: %{"DB_PASSWORD" => @canary}, boot_token: @canary]}
      )

    ref = Process.monitor(pid)

    ExUnit.CaptureLog.capture_log(fn ->
      GenServer.cast(pid, :crash)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
      Process.sleep(100)
    end)

    events = collect_events([])

    assert Enum.any?(events, &(inspect(&1) =~ "boom: b5166 crash"))
    refute inspect(events, limit: :infinity, printable_limit: :infinity) =~ @canary
  end

  test "the VictoriaLogs handler ships the translation, not the raw report" do
    report = %{
      label: {:gen_server, :terminate},
      report: %{state: %{"DB_PASSWORD" => @canary}},
      elixir_translation: "GenServer terminating: boom"
    }

    entry =
      OpsCenter.VictoriaLogs.Logger.build_entry(%{
        level: :error,
        msg: {:report, report},
        meta: %{time: System.os_time(:microsecond)}
      })

    assert entry["_msg"] == "GenServer terminating: boom"
  end

  defp collect_events(acc) do
    receive do
      {:logged, event} -> collect_events([event | acc])
    after
      200 -> acc
    end
  end
end
