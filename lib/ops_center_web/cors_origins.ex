defmodule OpsCenterWeb.CorsOrigins do
  @moduledoc """
  The CORS origin allow-list, read per request (B-1311).

  `CORSPlug.init/1` merges `Application.get_all_env(:cors_plug)` — and Phoenix
  runs endpoint plug `init/1` at COMPILE time in prod. So the origin list was
  frozen at the `config.exs` default `["*"]` when the release was built, and
  the `MOBILE_CORS_ORIGINS` override in `runtime.exs` never took effect: on
  2026-10-01 prod answered `access-control-allow-origin: *` with the env var
  set and loaded. Handing CORSPlug this function (it accepts a 0-arity
  function for `:origin`) defers the read to request time.
  """

  @doc "The configured origins (`config :cors_plug, :origin`), default `[\"*\"]`."
  @spec list() :: [String.t()] | String.t()
  def list, do: Application.get_env(:cors_plug, :origin, ["*"])
end
