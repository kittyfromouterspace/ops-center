defmodule OpsCenter.Security.SignalEmissionTest do
  @moduledoc """
  B-2484: every Fusebox security event lands in the signal store (scrubbed),
  and no credential-shaped value is ever stored in signal facts.
  """

  use OpsCenter.DataCase, async: false

  alias OpsCenter.Insight.Signal
  alias OpsCenter.Insight.Signals
  alias OpsCenter.Security.EventHandler

  require Ash.Query

  describe "security_event/2 (pure)" do
    test "entities: server + typed rule + exepath" do
      signal =
        Signals.security_event(%{
          "source" => "falco",
          "host" => "server5",
          "rule" => "Read sensitive file untrusted",
          "severity" => "warning",
          "message" => "read /etc/shadow",
          "metadata" => %{"exepath" => "/usr/sbin/visudo"}
        })

      assert signal.kind == :security
      assert "server:server5" in signal.entities
      assert "falco:Read sensitive file untrusted" in signal.entities
      assert "exepath:/usr/sbin/visudo" in signal.entities
      assert signal.facts["severity"] == "warning"
      assert signal.facts["exepath"] == "/usr/sbin/visudo"
      assert signal.source_ref =~ "security:falco:server5:"
    end

    test "credential-shaped KEYS are dropped; key-material VALUES are fingerprinted" do
      facts =
        Signals.scrubbed_facts(%{
          "rule" => "ok",
          "password" => "hunter2",
          "ssh_private_key" => "-----BEGIN OPENSSH PRIVATE KEY-----",
          "api_token" => "tok-123",
          "note" => ""
        })

      assert facts == %{"rule" => "ok"}

      # A long opaque blob is fingerprinted, never stored raw.
      blob = String.duplicate("a", 90)
      assert Signals.scrubbed_facts(%{"blob" => blob})["blob"] =~ "sha256:"
      refute Signals.scrubbed_facts(%{"blob" => blob})["blob"] == blob
    end

    test "an sshd access signal carries the fingerprint (public material), not the key" do
      signal = Signals.ssh_access("server5", "SHA256:6iWgEs", "198.51.100.148", "root")

      assert signal.kind == :access
      assert signal.entities == ["server:server5", "ssh_key:SHA256:6iWgEs"]

      assert signal.facts == %{
               "user" => "root",
               "source_ip" => "198.51.100.148",
               "fingerprint" => "SHA256:6iWgEs"
             }

      refute signal.facts["fingerprint"] =~ "BEGIN"
    end
  end

  describe "the EventHandler ingest" do
    test "every ingested event is emitted as a :security signal (scrubbed facts)" do
      EventHandler.ingest([
        %{
          "source" => "falco",
          "host" => "server5",
          "rule" => "unexpected_privilege_escalation",
          "severity" => "critical",
          "message" => "sudoers modified",
          "timestamp" => "2026-11-07T16:49:00Z",
          "metadata" => %{"exepath" => "/usr/sbin/visudo", "user_password" => "secret"}
        }
      ])

      # The ingest is a cast — wait for the GenServer to have handled it.
      wait_for(fn -> signal_for("unexpected_privilege_escalation") end)

      {:ok, [signal]} = signal_for("unexpected_privilege_escalation")
      assert signal.kind == :security
      assert signal.facts["exepath"] == "/usr/sbin/visudo"
      # The credential-shaped key was scrubbed before the write.
      refute Map.has_key?(signal.facts, "user_password")
    end

    defp signal_for(rule) do
      Signal
      |> Ash.Query.filter(kind == :security)
      |> Ash.read(authorize?: false)
      |> then(fn {:ok, rows} -> {:ok, Enum.filter(rows, &(&1.facts["rule"] == rule))} end)
    end

    defp wait_for(fun, tries \\ 40) do
      case fun.() do
        {:ok, [_ | _]} ->
          :ok

        _ when tries <= 0 ->
          flunk("the event never landed")

        _ ->
          Process.sleep(50)
          wait_for(fun, tries - 1)
      end
    end
  end
end
