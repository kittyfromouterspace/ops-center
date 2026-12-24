defmodule OpsCenter.Repo.Migrations.B5299ActuationLeases do
  @moduledoc """
  B-5299: the reconciler's per-placement actuation fence as a committed row
  lease, so no transaction or connection checkout spans a host RPC. Written by
  hand (no Ash resource): `Reconciler.Dispatch` reads and writes it with plain
  SQL, like `maintenance_leases`.
  """

  use Ecto.Migration

  def up do
    create table(:actuation_leases, primary_key: false) do
      add :lock_key, :text, null: false, primary_key: true
      add :holder, :text, null: false
      add :action, :text, null: false
      add :acquired_at, :utc_datetime_usec, null: false
      add :expires_at, :utc_datetime_usec, null: false
    end
  end

  def down do
    drop table(:actuation_leases)
  end
end
