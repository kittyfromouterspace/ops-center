defmodule OpsCenter.Watch do
  @moduledoc """
  B-3014: watch pairing and watch-credential resolution.

  The flow is deliberately boring:

      1. the watch asks for a pairing          -> 8-character code + poll token
      2. a signed-in admin approves the code  -> WatchDevice + pending token
      3. the watch polls with its poll token  -> token delivered exactly once

  Every step is bounded: codes expire in five minutes, are single-use, and the
  plaintext token is cleared on the first successful poll. Pairing start/poll
  are anonymous endpoints (the watch has no credential yet), so the controller
  rate-limits them by IP; approval requires a normal admin bearer.
  """
  alias OpsCenter.Accounts.User
  alias OpsCenter.Domain.WatchDevice
  alias OpsCenter.Domain.WatchPairing

  require Ash.Query

  @pairing_ttl_seconds 300
  @device_ttl_days 90
  @code_alphabet ~w(0 1 2 3 4 5 6 7 8 9 A B C D E F G H J K M N P Q R S T V W X Y Z)

  @doc """
  Start a pairing. Returns the human code, the private poll token and the
  display metadata. The private token is returned once and never stored in
  plaintext (only its hash).
  """
  def start_pairing do
    code = generate_code()
    poll_token = generate_secret("ocp_")
    expires_at = DateTime.shift(DateTime.utc_now(), second: @pairing_ttl_seconds)

    attrs = %{
      code_hash: hash(code),
      poll_token_hash: hash(poll_token),
      expires_at: expires_at
    }

    case WatchPairing
         |> Ash.Changeset.for_create(:start, attrs, authorize?: false)
         |> Ash.create() do
      {:ok, pairing} ->
        {:ok,
         %{
           pairing_id: pairing.id,
           code: code,
           poll_token: poll_token,
           expires_at: expires_at,
           expires_in_seconds: @pairing_ttl_seconds,
           verification_uri: "#{base_url()}/watch/pair?code=#{URI.encode_www_form(code)}",
           qr_payload: "opscentermobile://watch/pair?code=#{URI.encode_www_form(code)}"
         }}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Approve a pairing code as `user` (the controller has already checked admin).

  Creates the device and parks its plaintext token on the pairing row in one
  transaction. Returns the device (without the token).
  """
  def approve_pairing(code, %User{} = user, label) do
    label = normalize_label(label)
    device_expires_at = DateTime.shift(DateTime.utc_now(), day: @device_ttl_days)

    with {:ok, pairing} <- fetch_pending_pairing(code) do
      result =
        Ash.transaction([WatchDevice, WatchPairing], fn ->
          case WatchDevice.register(user.id, label, device_expires_at, actor: user) do
            {:ok, device} ->
              token = Ash.Resource.get_metadata(device, :plaintext_token)

              attrs = %{
                user_id: user.id,
                watch_device_id: device.id,
                pending_token: token,
                device_expires_at: device_expires_at,
                label: label
              }

              case WatchPairing.approve(pairing, attrs, authorize?: false) do
                {:ok, _pairing} ->
                  device

                {:error, error} ->
                  Ash.DataLayer.rollback(WatchDevice, error)
              end

            {:error, error} ->
              Ash.DataLayer.rollback(WatchDevice, error)
          end
        end)

      # B-3025: wake polls parked on this pairing, but only after the approve
      # transaction has committed — a premature wake would re-read stale data.
      case result do
        {:ok, device} ->
          broadcast_pairing_changed(pairing.id)
          {:ok, device}

        {:error, _} = error ->
          error
      end
    end
  end

  @doc """
  Poll a pairing with the private token issued at start.

  Returns `%{status: :pending | :approved | :expired | :consumed | :not_found}`.
  `:approved` carries the one-time device token and its expiry. Every map also
  carries `pairing_id` (nil for `:not_found`) so the controller can subscribe
  to that pairing's change topic (B-3025).
  """
  def poll_pairing(poll_token) when is_binary(poll_token) do
    hash = hash(poll_token)
    now = DateTime.utc_now()

    result =
      Ash.transaction(WatchPairing, fn ->
        query =
          WatchPairing
          |> Ash.Query.filter(poll_token_hash == ^hash)
          |> Ash.Query.lock("FOR UPDATE")

        case Ash.read_one(query, authorize?: false) do
          {:ok, nil} ->
            %{status: :not_found, pairing_id: nil}

          {:ok, %{consumed_at: %DateTime{}} = pairing} ->
            %{status: :consumed, pairing_id: pairing.id}

          {:ok, %{expires_at: expires_at} = pairing} ->
            if DateTime.after?(expires_at, now) do
              approved(pairing)
            else
              %{status: :expired, pairing_id: pairing.id}
            end

          {:error, error} ->
            Ash.DataLayer.rollback(WatchPairing, error)
        end
      end)

    # B-3025: wake the other parked polls only once the consume has committed,
    # otherwise their re-read can still see the pre-consume row and park again.
    case result do
      {:ok, %{status: :approved, pairing_id: pairing_id}} when is_binary(pairing_id) ->
        broadcast_pairing_changed(pairing_id)
        result

      _ ->
        result
    end
  end

  def poll_pairing(_), do: {:ok, %{status: :not_found, pairing_id: nil}}

  defp approved(%WatchPairing{} = pairing) do
    if is_nil(pairing.approved_at) do
      %{status: :pending, pairing_id: pairing.id}
    else
      consume_approved(pairing)
    end
  end

  defp consume_approved(%WatchPairing{pending_token: nil} = pairing) do
    %{status: :consumed, pairing_id: pairing.id}
  end

  defp consume_approved(%WatchPairing{} = pairing) do
    case WatchPairing.consume(pairing, %{}, authorize?: false) do
      {:ok, consumed} ->
        # B-3025: the wake-up is broadcast by poll_pairing/1 after the
        # consuming transaction commits. Broadcasting here would let other
        # polls re-read before the commit and park again.
        %{
          status: :approved,
          pairing_id: pairing.id,
          token: pairing.pending_token,
          device_id: consumed.watch_device_id,
          expires_at: consumed.device_expires_at
        }

      {:error, _error} ->
        %{status: :consumed, pairing_id: pairing.id}
    end
  end

  # B-3025: topic/message contract shared by approve_pairing/3 and the consume
  # path above. Broadcasters only signal "re-read"; the payload is never
  # trusted as the response itself (the source of truth is the DB).
  defp broadcast_pairing_changed(pairing_id) do
    Phoenix.PubSub.broadcast(
      OpsCenter.PubSub,
      "watch_pairing:#{pairing_id}",
      {:pairing_changed, pairing_id}
    )
  end

  @doc """
  Resolve a watch bearer token to its device and active user.

  Returns `{:ok, device, user}` or `{:error, reason}`. The caller
  (`WatchAuth`) turns every error into the same 401 so a lost watch cannot
  probe which part failed.
  """
  def authenticate(token) when is_binary(token) do
    if String.starts_with?(token, "ocw_") do
      hash = hash(token)
      now = DateTime.utc_now()

      with {:ok, device} <- find_device(hash),
           :ok <- check_device(device, now),
           {:ok, user} <- active_user(device) do
        WatchDevice.touch_last_seen(device, %{}, authorize?: false)
        {:ok, device, user}
      else
        _ -> {:error, :unauthorized}
      end
    else
      {:error, :unauthorized}
    end
  end

  def authenticate(_), do: {:error, :unauthorized}

  defp find_device(hash) do
    WatchDevice
    |> Ash.Query.filter(token_hash == ^hash)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, device} -> {:ok, device}
      {:error, error} -> {:error, error}
    end
  end

  defp check_device(%WatchDevice{revoked_at: %DateTime{}}, _now), do: {:error, :revoked}

  defp check_device(%WatchDevice{expires_at: expires_at}, now) do
    if DateTime.after?(expires_at, now), do: :ok, else: {:error, :expired}
  end

  defp active_user(%WatchDevice{user_id: user_id}) do
    case Ash.get(User, user_id, authorize?: false) do
      {:ok, %User{status: :active} = user} -> {:ok, user}
      {:ok, _} -> {:error, :inactive}
      {:error, error} -> {:error, error}
    end
  end

  defp fetch_pending_pairing(code) do
    code_hash = hash(code)
    now = DateTime.utc_now()

    query =
      Ash.Query.filter(
        WatchPairing,
        code_hash == ^code_hash and is_nil(consumed_at) and is_nil(approved_at) and
          expires_at > ^now
      )

    case Ash.read_one(query, authorize?: false) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, pairing} -> {:ok, pairing}
      {:error, error} -> {:error, error}
    end
  end

  @doc "True when a code is still pending (used by controllers/tests)."
  def pending_pairing?(code) when is_binary(code) do
    case fetch_pending_pairing(code) do
      {:ok, _} -> true
      _ -> false
    end
  end

  def device_expiry_days, do: @device_ttl_days
  def pairing_ttl_seconds, do: @pairing_ttl_seconds

  # ── token / code helpers ─────────────────────────────────────────────────

  def hash(value) when is_binary(value), do: :crypto.hash(:sha256, value)

  defp generate_secret(prefix) do
    prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  end

  defp generate_code do
    bytes = :crypto.strong_rand_bytes(8)

    bytes
    |> :binary.bin_to_list()
    |> Enum.map(fn byte -> Enum.at(@code_alphabet, rem(byte, 32)) end)
    |> Enum.chunk_every(4)
    |> Enum.map_join("-", &Enum.join/1)
  end

  defp normalize_label(label) when is_binary(label) do
    case String.trim(label) do
      "" -> "Garmin watch"
      value -> String.slice(value, 0, 80)
    end
  end

  defp normalize_label(_), do: "Garmin watch"

  defp base_url do
    Application.get_env(:ops_center, :watch_public_url, OpsCenter.Site.public_url())
  end
end
