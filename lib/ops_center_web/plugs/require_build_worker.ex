defmodule OpsCenterWeb.Plugs.RequireBuildWorker do
  @moduledoc """
  B-1452: the build-queue and artifact-registration endpoints are for the build
  worker (build_agent) only.

  Before this, every tenant VM's shared `INTERNAL_API_TOKEN` could claim any
  project's build (the claim payload carries that project's `release_cookie`),
  mark builds done with an arbitrary artifact hash, and flip artifact status.

  Accepted credentials:

    * a `:build_worker` capability grant carrying `:build_write`
      (delivered as `OPS_CENTER_BUILD_TOKEN` to projects with
      `"BUILD_WORKER" => "enabled"`, i.e. build_agent);
    * the shared bearer, ONLY while `:build_api_shared_bearer` is `:allow`
      (env `BUILD_API_SHARED_BEARER=allow`). B-4841: the default is `:refuse`;
      `allow` is a migration switch for installs whose build worker still
      authenticates with the shared bearer.

  Any other grant is refused. Refusals log the credential class and IP, never
  token material.
  """

  import Phoenix.Controller, only: [json: 2]
  import Plug.Conn

  require Logger

  @capability :build_write

  def init(opts), do: opts

  def call(conn, _opts) do
    case conn.assigns[:internal_grant] do
      %{grant_type: :build_worker, capabilities: caps} = grant ->
        if @capability in (caps || []), do: conn, else: refuse(conn, grant.subject)

      %{subject: subject} ->
        refuse(conn, subject)

      nil ->
        if shared_bearer_allowed?(), do: conn, else: refuse(conn, "shared-bearer")
    end
  end

  @doc false
  def shared_bearer_allowed?, do: Application.get_env(:ops_center, :build_api_shared_bearer, :refuse) == :allow

  defp refuse(conn, subject) do
    ip = conn.remote_ip |> :inet.ntoa() |> to_string()

    Logger.warning("BuildWorkerAuth: refused #{conn.method} #{conn.request_path} for credential #{subject} from #{ip}")

    conn
    |> put_status(:forbidden)
    |> json(%{error: "forbidden", message: "requires a build_worker capability grant"})
    |> halt()
  end
end
