defmodule OpsCenter.ControlPlane.B3256GrantSeatRaceTest do
  @moduledoc """
  B-3256: two actuations of one placement both issued its capability-grant
  seat. The loser's INSERT waited behind the winner's open actuation
  transaction and failed on `capability_grants_active_seat_index`; Ash threw
  the rollback out of the lock transaction and `Reconciler.Dispatch` logged
  the whole changeset — token_hash and the Cloak-sealed token included
  (2026-11-29, example_app, three times).

  `async: false`: the seat-lock test holds a real advisory lock on a SECOND
  sandbox connection. Two processes sharing one sandbox connection would share
  one Postgres session, where advisory locks are re-entrant and transactions
  serialise anyway — a test written that way passes with or without the fix.
  """
  use OpsCenter.DataCase, async: false

  alias Ecto.Adapters.SQL
  alias Ecto.Adapters.SQL.Sandbox
  alias OpsCenter.ControlPlane.CapabilityGrants
  alias OpsCenter.ControlPlane.Reconciler.Dispatch
  alias OpsCenter.Domain.CapabilityGrant
  alias OpsCenter.Repo

  defp seat_attrs(tag) do
    [
      subject: "b3256-#{tag}@server4/placement:ingest",
      slug: "b3256-#{tag}",
      server_name: "server4",
      placement_name: "ingest",
      capabilities: [:heartbeat_write]
    ]
  end

  defp seat(attrs) do
    %{
      grant_type: :runtime_heartbeat,
      slug: attrs[:slug],
      server_name: attrs[:server_name],
      placement_name: attrs[:placement_name]
    }
  end

  describe "seat issuance is serialised per seat" do
    test "an issuer waits while another connection holds the seat's lock" do
      attrs = seat_attrs(System.unique_integer([:positive]))
      key = CapabilityGrants.seat_lock_key(seat(attrs))
      parent = self()

      holder =
        Task.async(fn ->
          :ok = Sandbox.checkout(Repo)

          Repo.transaction(fn ->
            SQL.query!(Repo, "SELECT pg_advisory_xact_lock(hashtext($1::text))", [key])
            send(parent, :seat_locked)
            Process.sleep(700)
          end)
        end)

      assert_receive :seat_locked, 5_000

      {micros, {:ok, _grant, plaintext}} =
        :timer.tc(fn -> CapabilityGrants.issue_or_existing(:runtime_heartbeat, attrs) end)

      Task.await(holder)

      assert is_binary(plaintext)
      # It waited for the holder instead of racing it.
      assert micros >= 500_000
    end

    test "different seats never contend" do
      a = seat_attrs("a#{System.unique_integer([:positive])}")
      b = seat_attrs("b#{System.unique_integer([:positive])}")
      refute CapabilityGrants.seat_lock_key(seat(a)) == CapabilityGrants.seat_lock_key(seat(b))

      key = CapabilityGrants.seat_lock_key(seat(a))
      parent = self()

      holder =
        Task.async(fn ->
          :ok = Sandbox.checkout(Repo)

          Repo.transaction(fn ->
            SQL.query!(Repo, "SELECT pg_advisory_xact_lock(hashtext($1::text))", [key])
            send(parent, :seat_locked)
            Process.sleep(700)
          end)
        end)

      assert_receive :seat_locked, 5_000

      {micros, {:ok, _, _}} =
        :timer.tc(fn -> CapabilityGrants.issue_or_existing(:runtime_heartbeat, b) end)

      Task.await(holder)

      assert micros < 500_000
    end

    test "nested in an outer (actuation) transaction it returns the same credential and commits" do
      attrs = seat_attrs(System.unique_integer([:positive]))

      {:ok, {t1, t2}} =
        Repo.transaction(fn ->
          {:ok, _, t1} = CapabilityGrants.issue_or_existing(:runtime_heartbeat, attrs)
          {:ok, _, t2} = CapabilityGrants.issue_or_existing(:runtime_heartbeat, attrs)
          {t1, t2}
        end)

      assert t1 == t2
      assert {:ok, _, ^t1} = CapabilityGrants.issue_or_existing(:runtime_heartbeat, attrs)
    end
  end

  describe "Dispatch never logs a changeset's values" do
    # The exact shape Ash throws when an action fails inside an outer transaction.
    defp prod_shape_throw do
      changeset =
        CapabilityGrant
        |> Ash.Changeset.for_create(:create, %{
          grant_type: :runtime_heartbeat,
          subject: "example_app@server4/placement:ingest",
          slug: "example_app",
          server_name: "server4",
          placement_name: "ingest",
          capabilities: [:heartbeat_write],
          token_hash: "afec23e7039af104b9e1f55ac4e5ce0835e91ba11c86552ffa7831dbd8839313",
          token_sealed: <<1, 10, 65, 69, 83, 46, 71, 67, 77, 46, 86, 51, 224, 174>>
        })
        |> Ash.Changeset.add_error(
          Ash.Error.Unknown.UnknownError.exception(
            error:
              "** (Ecto.ConstraintError) constraint error when attempting to insert struct:\n\n" <>
                "    * \"capability_grants_active_seat_index\" (unique_constraint)\n"
          )
        )

      {DBConnection, make_ref(), changeset}
    end

    test "the thrown rollback names resource, action and error, never the attributes" do
      text = Dispatch.describe_reason(prod_shape_throw())

      assert text =~ "transaction rolled back"
      assert text =~ "CapabilityGrant.create"
      assert text =~ "ConstraintError"

      refute text =~ "afec23e7"
      refute text =~ "token_hash"
      refute text =~ "token_sealed"
      refute text =~ "<<1, 10"
    end

    test "a changeset nested inside some other term is still redacted" do
      {_, _, changeset} = prod_shape_throw()
      text = Dispatch.describe_reason({:unexpected, %{payload: changeset}})

      refute text =~ "afec23e7"
      refute text =~ "<<1, 10"
    end

    test "plain reasons stay readable" do
      assert Dispatch.describe_reason(:timeout) == ":timeout"

      assert Dispatch.describe_reason({:distributing, "server4"}) ==
               ~s({:distributing, "server4"})

      assert Dispatch.describe_reason(%RuntimeError{message: "boom\nmore"}) == "boom"
    end
  end
end
