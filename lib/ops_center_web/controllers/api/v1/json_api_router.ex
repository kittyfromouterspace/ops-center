defmodule OpsCenterWeb.Api.V1.JsonApiRouter do
  @moduledoc """
  JSON:API router for the resourceful mobile reads (B-158): `Alert` and
  `Incident`. Mounted under `/api/v1` by the Phoenix router, behind the same
  `:api` bearer/api-key auth pipeline as the composite endpoints.

  Serves the OpenAPI spec at `/api/v1/open_api` so the Expo/TS client can
  generate types instead of hand-maintaining them.

  The `modify_open_api` hook folds the **composite** endpoints (`/drift`,
  `/mission-control`, `/me`) into that spec. They are plain controllers
  rather than JSON:API resources — a DriftRow is a computed projection with
  no real identity — so AshJsonApi's generator cannot see them on its own.
  Without the hook the published spec would describe only the resourceful
  reads and the client would still have to hand-write the rest.

  See `OpsCenterWeb.Api.V1.OpenApi` for the rationale.
  """
  use AshJsonApi.Router,
    domains: [OpsCenter.Domain],
    open_api: "/open_api",
    modify_open_api: {OpsCenterWeb.Api.V1.OpenApi, :modify, []}
end
