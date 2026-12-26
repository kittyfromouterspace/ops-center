defmodule OpsCenter.Accounts.TOTP do
  @moduledoc """
  TOTP (Time-based One-Time Password) helpers for 2FA.
  """

  @issuer "OpsCenter"

  def generate_secret do
    NimbleTOTP.secret()
  end

  def otpauth_uri(secret, email) do
    NimbleTOTP.otpauth_uri("#{@issuer}:#{email}", secret, issuer: @issuer)
  end

  def generate_qr_svg(secret, email) do
    secret
    |> otpauth_uri(email)
    |> EQRCode.encode()
    |> EQRCode.svg(width: 200)
  end

  @period 30

  @doc """
  Whether `code` is the code of the current 30 second window or of the one
  before it. A code read near the end of its window is typed, or filled by a
  password manager, in the next one; refusing it made correct codes fail
  (B-5392).
  """
  def valid_code?(secret, code, now \\ System.os_time(:second))

  def valid_code?(secret, code, now) when is_binary(secret) and is_binary(code) do
    NimbleTOTP.valid?(secret, code, time: now) or
      NimbleTOTP.valid?(secret, code, time: now - @period)
  end

  def valid_code?(_secret, _code, _now), do: false

  def generate_backup_codes(count \\ 10) do
    Enum.map(1..count, fn _ ->
      5
      |> :crypto.strong_rand_bytes()
      |> Base.encode32(padding: false)
      |> String.downcase()
    end)
  end

  def hash_backup_code(code) do
    :sha256 |> :crypto.hash(code) |> Base.encode16(case: :lower)
  end

  def verify_backup_code(code, hash) do
    hash_backup_code(code) == hash
  end
end
