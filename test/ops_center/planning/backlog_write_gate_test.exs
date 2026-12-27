defmodule OpsCenter.Planning.BacklogWriteGateTest do
  @moduledoc "B-291: role-gated writes (admin only) + secret-redaction on write."
  use OpsCenter.DataCase, async: true

  alias Ash.Error.Forbidden
  alias Ash.Error.Invalid
  alias OpsCenter.Planning.BacklogItem

  @admin %{platform_role: :admin}
  @user %{platform_role: :user}
  @mission %{platform_role: :mission_user}

  describe "role gate (enforced on the action)" do
    test "admin may create; user and mission_user are forbidden" do
      assert {:ok, _item} =
               OpsCenter.Factory.create_ticket(%{number: "B-410", title: "t"}, actor: @admin)

      assert {:error, %Forbidden{}} =
               OpsCenter.Factory.create_ticket(%{number: "B-411", title: "t"}, actor: @user)

      assert {:error, %Forbidden{}} =
               OpsCenter.Factory.create_ticket(%{number: "B-412", title: "t"}, actor: @mission)

      # …but both non-admins may read it: it has no mission (B-5423, owner
      # decision 2026-12-27; backlog_read_scope_test has the other cases).
      assert {:ok, _} = BacklogItem.by_number("B-410", actor: @user)
      assert {:ok, _} = BacklogItem.by_number("B-410", actor: @mission)
    end

    test "user may not update or ship an existing item" do
      {:ok, item} = OpsCenter.Factory.create_ticket(%{number: "B-413", title: "t"}, actor: @admin)

      assert {:error, %Forbidden{}} =
               BacklogItem.update(item, %{title: "x"}, actor: @user)

      assert {:error, %Forbidden{}} =
               BacklogItem.ship(item, %{summary: "nope"}, actor: @user)
    end
  end

  describe "secret-redaction on write (B-291)" do
    test "rejects a body that looks like it carries a token" do
      assert {:error, %Invalid{}} =
               OpsCenter.Factory.create_ticket(
                 %{number: "B-420", title: "t", body: "api_token=sk-live-abc123"},
                 actor: @admin
               )
    end

    test "rejects a private key in the body" do
      key = "-----BEGIN RSA PRIVATE KEY-----\nMIIE...\n-----END RSA PRIVATE KEY-----"

      assert {:error, %Invalid{}} =
               OpsCenter.Factory.create_ticket(%{number: "B-421", title: "t", body: key},
                 actor: @admin
               )
    end

    test "ordinary prose mentioning a password is fine" do
      assert {:ok, _} =
               OpsCenter.Factory.create_ticket(
                 %{
                   number: "B-422",
                   title: "DB password contains / chars — URL-encode it",
                   body: "see runbook"
                 },
                 actor: @admin
               )
    end

    test "the bulk importer (:upsert) is not secret-gated" do
      # Trusted bulk path — must not fail import on already-reviewed content.
      assert {:ok, _} =
               BacklogItem.upsert("B-423", %{number: "B-423", title: "t", body: "api_token=x"}, authorize?: false)
    end
  end
end
