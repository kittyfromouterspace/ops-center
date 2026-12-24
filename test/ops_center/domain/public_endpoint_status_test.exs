defmodule OpsCenter.Domain.PublicEndpointStatusTest do
  @moduledoc """
  B-35: a TLS failure's `inspect(reason)` is longer than 255 characters. The
  column was varchar(255), so the insert failed and every probe of exactly the
  broken domain was dropped.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.PublicEndpointStatus

  defp record(error) do
    PublicEndpointStatus.record(
      %{
        domain: "broken.example.org",
        probed_at: DateTime.utc_now(),
        status_code: nil,
        latency_ms: 12,
        outcome: :error,
        error: error,
        vantage: :internal
      },
      authorize?: false
    )
  end

  test "a 1 000-character error is recorded unchanged" do
    error = "%Mint.TransportError{reason: {:tls_alert, " <> String.duplicate("x", 958)
    assert String.length(error) == 1000

    assert {:ok, row} = record(error)
    assert row.error == error
  end

  test "a longer error is recorded, cut to 1 000 characters with its start kept" do
    error = "%Mint.TransportError{reason: :hostname_mismatch} " <> String.duplicate("y", 5000)

    assert {:ok, row} = record(error)
    assert String.length(row.error) == 1000
    assert String.starts_with?(row.error, "%Mint.TransportError{reason: :hostname_mismatch}")
  end

  test "no error stays nil" do
    assert {:ok, row} = record(nil)
    assert row.error == nil
  end
end
