defmodule OpsCenter.Monitoring.TlsProbe do
  @moduledoc """
  B-828: read the peer certificate's expiry for a domain we terminate TLS for.

  ## Why this is not folded into `PublicEndpointProbe`

  That probe already performs a TLS handshake against every public domain every
  60 seconds, so capturing the certificate there looks free. It is not: `Req`
  discards the TLS session entirely and returns only status + body, with no
  supported path to the peer certificate. Reaching it would mean threading a
  custom Finch/Mint transport through the probe purely to read a value that
  changes once every ~60 days.

  So this is a separate, deliberately slow observation. Certificates do not
  change between ticks; checking hourly costs ~10 handshakes and keeps the
  minute-cadence probe untouched.

  ## verify_none, on purpose

  We are asking "when does this certificate expire", not "do I trust it". Chain
  verification would make an expired-or-untrusted cert fail the CONNECT, so the
  probe would return an error exactly when it has the most important thing to
  say. `:verify_none` means an already-expired certificate still yields its
  `not_after`, and the rule can report "expired 3 days ago" rather than a bare
  connection error.
  """

  @connect_timeout_ms 10_000

  @doc """
  Fetch `{:ok, not_after_datetime, issuer}` for a domain, or `{:error, reason}`.
  """
  @spec check(String.t(), keyword()) :: {:ok, DateTime.t(), String.t() | nil} | {:error, term()}
  def check(domain, opts \\ []) when is_binary(domain) do
    port = Keyword.get(opts, :port, 443)
    timeout = Keyword.get(opts, :timeout, @connect_timeout_ms)
    host = String.to_charlist(domain)

    ssl_opts = [
      verify: :verify_none,
      server_name_indication: host,
      active: false,
      versions: [:"tlsv1.2", :"tlsv1.3"]
    ]

    case :ssl.connect(host, port, ssl_opts, timeout) do
      {:ok, sock} ->
        result =
          case :ssl.peercert(sock) do
            {:ok, der} -> from_der(der)
            {:error, reason} -> {:error, {:peercert, reason}}
          end

        :ssl.close(sock)
        result

      {:error, reason} ->
        {:error, {:connect, reason}}
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @doc false
  @spec from_der(binary()) :: {:ok, DateTime.t(), String.t() | nil} | {:error, term()}
  def from_der(der) when is_binary(der) do
    cert = :public_key.pkix_decode_cert(der, :otp)

    {:OTPCertificate, tbs, _sig_alg, _sig} = cert
    {:OTPTBSCertificate, _v, _serial, _alg, issuer, validity, _subj, _spki, _a, _b, _exts} = tbs
    {:Validity, _not_before, not_after} = validity

    case parse_time(not_after) do
      {:ok, dt} -> {:ok, dt, issuer_cn(issuer)}
      :error -> {:error, {:unparseable_not_after, not_after}}
    end
  rescue
    e -> {:error, {:decode, Exception.message(e)}}
  end

  @doc """
  Parse an X.509 validity time into a `DateTime` (pure — the testable core).

  X.509 carries two encodings and both appear in the wild:

    * `:utcTime` — `YYMMDDhhmmssZ`. Two-digit year, so RFC 5280 says
      **00-49 means 20xx and 50-99 means 19xx**. Getting that wrong turns a
      certificate valid until 2030 into one that expired in 1930, which would
      page immediately and look like a real emergency.
    * `:generalTime` — `YYYYMMDDhhmmssZ`, unambiguous, used for dates from 2050.
  """
  @spec parse_time({:utcTime | :generalTime, charlist() | binary()}) ::
          {:ok, DateTime.t()} | :error
  def parse_time({kind, chars}) when is_list(chars), do: parse_time({kind, List.to_string(chars)})

  def parse_time({:utcTime, <<yy::binary-2, rest::binary>>}) do
    year =
      case String.to_integer(yy) do
        n when n < 50 -> 2000 + n
        n -> 1900 + n
      end

    build(Integer.to_string(year), rest)
  rescue
    _ -> :error
  end

  def parse_time({:generalTime, <<yyyy::binary-4, rest::binary>>}), do: build(yyyy, rest)

  def parse_time(_), do: :error

  defp build(year, <<mo::binary-2, d::binary-2, h::binary-2, mi::binary-2, s::binary-2, _::binary>>) do
    with {:ok, date} <-
           Date.new(String.to_integer(year), String.to_integer(mo), String.to_integer(d)),
         {:ok, time} <-
           Time.new(String.to_integer(h), String.to_integer(mi), String.to_integer(s)),
         {:ok, naive} <- NaiveDateTime.new(date, time) do
      {:ok, DateTime.from_naive!(naive, "Etc/UTC")}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp build(_, _), do: :error

  # Best-effort issuer CN, for the alert payload only — never load-bearing.
  defp issuer_cn({:rdnSequence, rdns}) do
    rdns
    |> List.flatten()
    |> Enum.find_value(fn
      {:AttributeTypeAndValue, {2, 5, 4, 3}, value} -> to_display(value)
      _ -> nil
    end)
  rescue
    _ -> nil
  end

  defp issuer_cn(_), do: nil

  defp to_display({:utf8String, v}) when is_binary(v), do: v
  defp to_display({_, v}) when is_list(v), do: List.to_string(v)
  defp to_display(v) when is_binary(v), do: v
  defp to_display(v) when is_list(v), do: List.to_string(v)
  defp to_display(_), do: nil
end
