defmodule OpsCenter.Repo.Migrations.B35PublicEndpointStatusErrorText do
  @moduledoc """
  B-35: the v1.1 baseline created `public_endpoint_status.error` as
  varchar(255), while the resource (and its snapshot) say `text`. A TLS
  failure's error is longer, so the insert failed and the probe lost its
  record for exactly the broken domain. Written by hand: the snapshot already
  says `text`, so codegen sees no change.
  """

  use Ecto.Migration

  def up do
    execute("ALTER TABLE public_endpoint_status ALTER COLUMN error TYPE text")
  end

  def down do
    execute(
      "ALTER TABLE public_endpoint_status ALTER COLUMN error TYPE varchar(255) USING left(error, 255)"
    )
  end
end
