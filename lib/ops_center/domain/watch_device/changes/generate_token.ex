defmodule OpsCenter.Domain.WatchDevice.Changes.GenerateToken do
  @moduledoc """
  B-3014: mint an `ocw_` watch credential and store only its hash.

  The plaintext is attached as `:plaintext_token` metadata on the returned
  record, mirroring `AshAuthentication.Strategy.ApiKey.GenerateApiKey`. The
  pairing row holds it until the watch's first poll, then clears it.
  """
  use Ash.Resource.Change

  @prefix "ocw_"
  @token_bytes 32

  @impl true
  def change(changeset, _opts, _context) do
    token = @prefix <> Base.url_encode64(:crypto.strong_rand_bytes(@token_bytes), padding: false)
    hash = :crypto.hash(:sha256, token)

    changeset
    |> Ash.Changeset.force_change_attribute(:token_hash, hash)
    |> Ash.Changeset.force_change_attribute(:token_prefix, String.slice(token, 0, 12))
    |> Ash.Changeset.after_action(fn _changeset, device ->
      {:ok, Ash.Resource.put_metadata(device, :plaintext_token, token)}
    end)
  end
end
