defmodule OpsCenter.Accounts.SecondFactor do
  @moduledoc """
  Checks a user's second factor: a TOTP code or a backup code.

  One check for the sign-in page (`OpsCenterWeb.TotpController`) and for the
  step-up prompt (`OpsCenterWeb.StepUp`), so both share one rate limit: 5
  attempts in 5 minutes per user, whatever the outcome and wherever they were
  made. Every outcome writes an `AuthEvent`.
  """

  alias OpsCenter.Accounts.AuthEvent
  alias OpsCenter.Accounts.BackupCode
  alias OpsCenter.Accounts.TOTP

  require Logger

  @max_attempts 5
  @lockout_ms 300_000

  @type input :: {:code | :backup_code | :any, String.t()}
  @type result :: :ok | {:error, :invalid, attempts_left :: non_neg_integer()} | {:error, :locked}

  @doc """
  Checks `input` for `user`.

    * `{:code, code}`: the authenticator code of the current or the previous
      30 second window;
    * `{:backup_code, code}`: an unused backup code, which is used up;
    * `{:any, text}`: six digits are a code, anything else a backup code.

  `meta` may carry `:ip_address` and `:user_agent` for the audit event.
  """
  @spec verify(map(), input(), map()) :: result()
  def verify(user, input, meta \\ %{}) do
    case OpsCenter.RateLimiter.hit("totp_verify:#{user.id}", @lockout_ms, @max_attempts) do
      {:deny, _limit} ->
        log(user, "totp_locked", meta, %{})
        {:error, :locked}

      {:allow, count} ->
        case check(user, normalise(input)) do
          {:ok, event} ->
            log(user, event, meta, %{})
            :ok

          {:error, event} ->
            log(user, event, meta, %{attempt: count})
            {:error, :invalid, max(@max_attempts - count, 0)}
        end
    end
  end

  @doc "The message for a refused check. Draft wording."
  @spec message({:error, :invalid, non_neg_integer()} | {:error, :locked}) :: String.t()
  def message({:error, :locked}), do: "Too many attempts. Try again in 5 minutes."
  def message({:error, :invalid, 0}), do: "Invalid code."
  def message({:error, :invalid, left}), do: "Invalid code. #{left} attempt(s) remaining."

  defp normalise({:any, text}) when is_binary(text) do
    text = String.trim(text)
    if text =~ ~r/\A\d{6}\z/, do: {:code, text}, else: {:backup_code, text}
  end

  defp normalise({kind, text}) when kind in [:code, :backup_code] and is_binary(text), do: {kind, String.trim(text)}

  defp normalise(_), do: :none

  defp check(%{totp_enabled: true, totp_secret: secret}, {:code, code}) do
    if TOTP.valid_code?(secret, code), do: {:ok, "totp_verified"}, else: {:error, "totp_failed"}
  end

  defp check(%{totp_enabled: true} = user, {:backup_code, code}) when code != "" do
    code = String.downcase(code)

    with {:ok, backup_codes} <- BackupCode.list_for_user(user.id, actor: user),
         %{} = match <- Enum.find(backup_codes, &TOTP.verify_backup_code(code, &1.code_hash)),
         # The user's own unused code, after a match. `use_code` matches unused
         # codes only, so of two requests with one code a single one succeeds.
         {:ok, _used} <- BackupCode.use_code(match, authorize?: false) do
      {:ok, "backup_code_used"}
    else
      _ -> {:error, "backup_code_failed"}
    end
  end

  defp check(_user, _input), do: {:error, "totp_failed"}

  # A system write: there is no actor that the AuthEvent create policy would
  # accept at this point (the user is mid sign-in). Without `authorize?: false`
  # the row is refused and nothing is recorded (B-5408).
  defp log(user, event_type, meta, metadata) do
    result =
      AuthEvent.log_event(
        %{
          user_id: user.id,
          event_type: event_type,
          ip_address: meta[:ip_address],
          user_agent: meta[:user_agent],
          metadata: metadata
        },
        authorize?: false
      )

    with {:error, error} <- result do
      Logger.warning("auth event #{event_type} not recorded: #{Exception.message(error)}")
    end

    :ok
  end
end
