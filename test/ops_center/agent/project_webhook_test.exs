defmodule OpsCenter.Agent.ProjectWebhookTest do
  @moduledoc """
  A project's Discord webhook URL is a credential (the token is in the path).
  It lives encrypted in `Secret`, never on the project row, which every project
  read (MCP `get_project_by_slug`, the mission page) exposes.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Agent.ProjectWebhook
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory

  @url "https://discord.com/api/webhooks/123/token-abc"

  defp reload(project), do: Ash.get!(Project, project.id, authorize?: false)

  defp stored(slug) do
    case Secret.get_by_service_and_key(slug, ProjectWebhook.secret_key(),
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %Secret{encrypted_value: enc}} -> enc
      _ -> nil
    end
  end

  defp with_plaintext(project, url) do
    project
    |> Ash.Changeset.for_update(:update, %{discord_webhook_url: url})
    |> Ash.update!(authorize?: false)
  end

  test "put/2 stores it encrypted and keeps it off the project row" do
    project =
      :project
      |> Factory.create!(%{})
      |> with_plaintext("https://discord.com/api/webhooks/old/old")

    assert :ok = ProjectWebhook.put(project, @url)

    assert reload(project).discord_webhook_url == nil
    enc = stored(project.slug)
    assert is_binary(enc)
    refute enc =~ "token-abc", "the stored value must be ciphertext"
    assert ProjectWebhook.url(project.slug) == @url
    assert ProjectWebhook.url(reload(project)) == @url
  end

  test "a blank put removes it" do
    project = Factory.create!(:project, %{})
    :ok = ProjectWebhook.put(project, @url)

    assert :ok = ProjectWebhook.put(project, "  ")
    assert stored(project.slug) == nil
    assert ProjectWebhook.url(project.slug) == nil
    refute ProjectWebhook.configured?(reload(project))
  end

  test "an unmigrated project still resolves from the attribute" do
    project = :project |> Factory.create!(%{}) |> with_plaintext(@url)

    assert ProjectWebhook.url(project) == @url
    assert ProjectWebhook.url(project.slug) == @url
  end

  test "migrate_plaintext/0 moves every plaintext URL into secrets and clears the rows" do
    a = :project |> Factory.create!(%{}) |> with_plaintext(@url)
    b = Factory.create!(:project, %{})

    assert {:ok, moved} = ProjectWebhook.migrate_plaintext()
    assert a.slug in moved
    refute b.slug in moved

    assert reload(a).discord_webhook_url == nil
    assert ProjectWebhook.url(a.slug) == @url
    assert ProjectWebhook.url(b.slug) == nil

    # Idempotent: nothing left to move.
    assert {:ok, again} = ProjectWebhook.migrate_plaintext()
    refute a.slug in again
  end
end
