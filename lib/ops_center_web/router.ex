defmodule OpsCenterWeb.Router do
  use OpsCenterWeb, :router
  use AshAuthentication.Phoenix.Router
  use AshAuthentication.Phoenix.Oauth2Server.Router

  import Oban.Web.Router

  alias Elixir.AshAuthentication.Phoenix.Overrides.DaisyUI
  alias OpsCenter.Accounts.User
  alias OpsCenter.Agent.Policy, as: AgentPolicy
  alias OpsCenterWeb.Api.V1
  alias OpsCenterWeb.Plugs.RateLimit
  alias OpsCenterWeb.Plugs.RequireApiAuth

  # B-3023: the :api pipeline's bearer resolution now lives in
  # OpsCenterWeb.ApiAuth so HTTP and /api/socket share ONE credential
  # resolver; see that module for the exact accepted token shapes.
  pipeline :browser do
    plug :accepts, ["html", "json"]
    plug :fetch_session
    plug :fetch_live_flash
    plug OpsCenterWeb.Plugs.SessionTimeout, timeout_seconds: 3600
    plug :put_root_layout, html: {OpsCenterWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug OpsCenterWeb.Plugs.SecurityHeaders
    plug :load_from_session
    plug :set_actor, :user
    # B-4842: the TOTP second factor guards every browser route, not only
    # LiveViews (OAuth consent and GitHub connect are plain controllers).
    plug OpsCenterWeb.Plugs.RequireTotpVerified
  end

  # B-5092: a first-party client (static registration with skip_consent)
  # gets its consent recorded before the library's consent step.
  pipeline :first_party_consent do
    plug OpsCenterWeb.Plugs.FirstPartyConsent, oauth2_server: OpsCenter.Oauth2Server
  end

  pipeline :api do
    plug :accepts, ["json"]
    # B-3023: the three token resolvers + the active-account gate live in
    # OpsCenterWeb.ApiAuth. The /api/socket connect path runs the very same
    # plug chain, so a credential is accepted on one only if accepted on both.
    plug OpsCenterWeb.ApiAuth
  end

  # OAuth 2.1 protocol endpoints (B-1265): /oauth/token, /oauth/revoke, and
  # the /.well-known discovery documents. Unauthenticated by design (clients
  # haven't finished authenticating yet), so NOT the :api pipeline — but
  # rate-limited as an anti-DoS posture per RFC 7591 §5.
  pipeline :oauth_protocol do
    plug :accepts, ["json"]
    plug RateLimit, bucket: :oauth, limit: 60, window_ms: 60_000, json: true
  end

  pipeline :api_webhook do
    plug :accepts, ["json"]
  end

  pipeline :rate_limited_auth do
    plug RateLimit, bucket: :auth, limit: 10, window_ms: 60_000
  end

  pipeline :mcp do
    plug AshAuthentication.Strategy.ApiKey.Plug,
      resource: User,
      required?: true

    # B-1458 (SEC-07): MCP credentials must not outlive account rejection —
    # same active-account gate the :api pipeline enforces.
    plug RequireApiAuth

    plug OpsCenterWeb.Plugs.StampApiKeyUsage

    # B-800: one row per tools/call. Until this existed nothing recorded MCP
    # usage at all — ash_ai emits no telemetry and JSON-RPC hides errors inside
    # an HTTP 200, so the request log could not tell a working call from a
    # rejected one.
    plug OpsCenterWeb.Plugs.RecordMcpToolCall
  end

  pipeline :internal_api do
    plug :accepts, ["json"]
    plug OpsCenterWeb.Plugs.VerifyInternalToken
    # B-3266: a capability grant is only good on the routes made for it.
    plug OpsCenterWeb.Plugs.GrantRouteScope
  end

  # Boot-token bundle fetch: VMs present a one-shot per-VM bearer token
  # issued at start time. The token IS the auth — no shared
  # INTERNAL_API_TOKEN. Reachable only over fc-bridge / WireGuard mesh.
  pipeline :vm_boot_api do
    plug :accepts, ["json"]
  end

  pipeline :rate_limited_api do
    plug RateLimit, bucket: :api, limit: 60, window_ms: 60_000, json: true
  end

  # B-3022: the watch's pair/poll retries are anonymous and bursty. Counting
  # them in `:api` let one operator's watch consume the phone app's budget
  # behind the same NAT IP, so the two watch scopes get their own counter.
  pipeline :rate_limited_watch do
    plug RateLimit, bucket: :watch, limit: 60, window_ms: 60_000, json: true
  end

  # B-3014: anonymous watch pairing endpoints (start/poll). No auth by design,
  # but rate-limited by IP. Must NOT reuse `:api`, which ends in
  # RequireApiAuth and would 401 every unpaired watch.
  pipeline :public_api do
    plug :accepts, ["json"]
  end

  # B-3014: watch credentials are their own credential class. They never
  # authenticate on `:api`, so a lost watch cannot read the general API.
  pipeline :watch_api do
    plug :accepts, ["json"]
    plug OpsCenterWeb.Plugs.WatchAuth
  end

  # MCP server for AI agent access (API key required)
  scope "/mcp" do
    pipe_through :mcp

    forward "/", AshAi.Mcp.Router,
      protocol_version_statement: "2024-11-05",
      # Read-only observation + role-gated planning writes (B-291). Write
      # authorization is enforced by the BacklogItem Ash policy (admin-only),
      # not by omission here — a user/mission_user key gets Forbidden.
      tools: AgentPolicy.mcp_exposed_tools(),
      otp_app: :ops_center
  end

  # Hot code upgrade endpoint — gated OFF by default (B-1449, SDK-01a): the
  # in-place replacement path is authorised by a bearer credential that three
  # projects' env files share. RuntimeUpgradeGate 404s + audit-logs while
  # disabled; OPS_CENTER_RUNTIME_ENABLED=true re-enables.
  forward "/runtime-upgrade", OpsCenterWeb.Plugs.RuntimeUpgradeGate

  # NOTE: the /runbooks/:slug endpoint was removed — it was an unauthenticated

  # GitHub OAuth flow. `start` is admin-gated and seeds the one-time state
  # read of runbook markdown and is not used. Runbook markdown stays in the
  # into the session (B-1458 SEC-06); the callback validates and consumes it
  # repo (infrastructure/runbooks/); monitoring rules still validate it there.

  # before exchanging the code. GET callbacks are not covered by the browser
  # CSRF token, so the state IS the anti-CSRF boundary here.
  scope "/auth/github", OpsCenterWeb do
    pipe_through [:browser]
    get "/start", GitHubOAuthController, :start
    get "/callback", GitHubOAuthController, :callback

    # B-5294: register OpsCenter's GitHub App from a manifest and adopt its
    # installation (admin only; the session-bound state guards `created`).
    get "/app/new", GitHubAppController, :new
    get "/app/created", GitHubAppController, :created
    get "/app/installed", GitHubAppController, :installed
  end

  scope "/", OpsCenterWeb do
    pipe_through :browser

    # TOTP verification route (must be before authenticated routes)
    ash_authentication_live_session :totp_verification,
      on_mount: [{OpsCenterWeb.LiveUserAuth, :live_user_required_no_totp_check}] do
      live "/totp-verify", TotpVerifyLive
    end

    # Completes the TOTP second factor. The flag is flipped ONLY for a
    # server-signed proof minted by TotpVerifyLive after a real code check —
    # a bare `?verified=true` here used to be a 2FA bypass.
    get "/totp-callback", TotpController, :callback

    # B-5063: the signed-in user's sidebar as JSON, for add-on pages mounted
    # under this origin (Agents at /agents).
    get "/nav", NavController, :show

    # Legacy /projects redirects (keep indefinitely for external links)
    get "/projects", PageController, :redirect_projects_index
    get "/projects/:id", PageController, :redirect_project_by_id

    ash_authentication_live_session :authenticated_routes,
      on_mount: [
        {OpsCenterWeb.LiveUserAuth, :live_user_required},
        {OpsCenterWeb.LiveUserAuth, :assign_nav_path},
        # B-5106: fresh TOTP before sensitive events.
        OpsCenterWeb.StepUp
      ],
      layout: {OpsCenterWeb.Layouts, :app} do
      live "/", MissionControlLive
      live "/atlas", AtlasLive
      live "/dashboard", DashboardLive
      live "/servers", ServersLive
      live "/servers/:id", ServerLive
      live "/missions", MissionsLive
      live "/missions/:slug", MissionLive
      # B-5261: go live / add a test environment / readiness.
      live "/missions/:slug/environments", EnvironmentsLive
      live "/campaigns", CampaignsLive
      live "/campaigns/:slug", CampaignLive
      live "/vms", VmsLive
      live "/vms/:id", VmLive
      live "/databases", DatabasesLive
      live "/databases/:id", DatabaseLive
      live "/deployments", DeploymentsLive
      live "/deployments/:id", DeploymentLive
      live "/drift", DriftLive
      live "/cost-allocation", CostAllocationLive
      live "/slo-attainment", SloAttainmentLive
      live "/incidents", IncidentsLive
      live "/incidents/:id", IncidentLive
      live "/backlog", BacklogLive
      live "/backlog/:number", BacklogItemLive
      live "/documents", DocumentsLive
      live "/documents/:id", DocumentLive
      live "/build", BuildContainerLive
      live "/logs", LogsLive
      live "/backups", BackupsLive
      live "/secrets", SecretsLive
      live "/users", UsersLive
      live "/settings", SettingsLive
      live "/security", SecurityLive
      live "/notifications", NotificationPreferencesLive
      live "/host-security", HostSecurityLive
      live "/host-security/:host", HostSecurityLive
      live "/log-analysis", LogAnalysisLive
      live "/log-analysis/:id", LogAnalysisLive
    end

    # Admin-only LiveViews.
    ash_authentication_live_session :admin_routes,
      on_mount: [
        {OpsCenterWeb.LiveUserAuth, :live_user_required},
        {OpsCenterWeb.LiveUserAuth, :assign_nav_path},
        {OpsCenterWeb.LiveUserAuth, :live_admin_required},
        OpsCenterWeb.StepUp
      ],
      layout: {OpsCenterWeb.Layouts, :app} do
      live "/dispatch-audit", DispatchAuditLive
      # B-5057: core's approvals screen (proposals + Agents add-on cards).
      live "/approvals", ApprovalsLive
      # B-3042: reboot wave monitoring (read-only).
      live "/reboot-waves", RebootWavesLive
    end
  end

  scope "/api", OpsCenterWeb.Api do
    pipe_through [:api, :rate_limited_api]

    post "/servers/:id/drain", ServerController, :drain
    post "/servers/:id/bring-online", ServerController, :bring_online
  end

  # OAuth 2.1 authorization server (B-1265): user-driven consent step on the
  # browser pipeline (session + CSRF), client-facing protocol endpoints on
  # the rate-limited JSON pipeline (no CSRF, no session).
  scope "/" do
    pipe_through [:browser, :first_party_consent]
    oauth2_server_consent_routes(oauth2_server: OpsCenter.Oauth2Server)
  end

  scope "/" do
    pipe_through :oauth_protocol
    oauth2_server_protocol_routes(oauth2_server: OpsCenter.Oauth2Server)
  end

  # B-3014/B-3015: the Garmin watch surface. Pairing start/poll are anonymous
  # (the watch has no credential yet) but rate-limited; everything else is
  # behind a watch-scoped `ocw_` credential.
  scope "/api/v1/watch", OpsCenterWeb.Api.V1.Watch do
    pipe_through [:public_api, :rate_limited_watch]

    post "/pair/start", PairingController, :start
    post "/pair/poll", PairingController, :poll
  end

  scope "/api/v1/watch", V1 do
    pipe_through [:watch_api, :rate_limited_watch]

    get "/me", WatchController, :me
    get "/snapshot", WatchController, :snapshot
    get "/approvals", WatchController, :approvals
    get "/approvals/:id", WatchController, :show
    post "/approvals/:id/decision", WatchController, :decide
  end

  # B-3014: the phone's device-management surface for watches.
  scope "/api/v1/watch-devices", V1 do
    pipe_through [:api, :rate_limited_api]

    get "/", WatchDevicesController, :index
    post "/pair", WatchDevicesController, :pair
    delete "/:id", WatchDevicesController, :delete
  end

  # Mobile read API (B-158). Composite operator views — drift + mission
  # control — served as plain JSON through the existing bearer/api-key auth
  # pipeline. Derivation is shared with the LiveViews (manifest §1.6).
  scope "/api/v1", V1 do
    pipe_through [:api, :rate_limited_api]

    get "/drift", DriftController, :index
    get "/mission-control", MissionControlController, :index
    get "/campaigns", CampaignsController, :index
    get "/campaigns/:slug", CampaignsController, :show
    get "/me", MeController, :index
    # The release the channel last finished rolling out (Ansible's release_ref).
    get "/release", ReleaseController, :show

    # B-159 mobile write API: alert triage + the deploy pause lever. Plain-JSON
    # action endpoints over the existing Alert/ProjectIntent actions; declared
    # before the forward so the explicit routes win.
    post "/alerts/:id/acknowledge", AlertActionsController, :acknowledge
    post "/alerts/:id/extend-ack", AlertActionsController, :extend_ack
    post "/alerts/:id/clear-ack", AlertActionsController, :clear_ack
    post "/alerts/:id/resolve", AlertActionsController, :resolve
    post "/projects/:id/intent/pause", IntentActionsController, :pause
    post "/projects/:id/intent/resume", IntentActionsController, :resume

    # B-160: push device registration (idempotent upsert) + self-scoped
    # listing + removal. Plain JSON like /me — transport-by-shape (B-158).
    get "/push-devices", PushDevicesController, :index
    post "/push-devices", PushDevicesController, :create
    delete "/push-devices/:id", PushDevicesController, :delete

    # B-2317: the caller's own push preferences (self-scoped, plain JSON).
    get "/notification-preferences", NotificationPreferencesController, :index
    put "/notification-preferences", NotificationPreferencesController, :update
    delete "/notification-preferences/:id", NotificationPreferencesController, :delete

    # B-2291: the phone's approvals surface — ops_center-native proposals
    # plus the forge's ephemeral gate cards proxied with the caller's own
    # credential. Admin-only in the controller.
    get "/approvals", ApprovalsController, :index
    post "/approvals/proposals/:id/approve", ApprovalsController, :approve_proposal
    post "/approvals/proposals/:id/reject", ApprovalsController, :reject_proposal
    post "/approvals/gate/:id/resolve", ApprovalsController, :resolve_gate
    post "/approvals/notify", ApprovalsController, :notify

    # B-2620: the owner's live verdict on a situation. Admin-only.
    post "/situations/:id/label", SituationsController, :label

    # B-2319: the Pulse aggregate — infra counts + the forge's agent
    # dimension, one round trip for the phone's verdict screen. Admin-only.
    get "/pulse", PulseController, :index

    # Resourceful reads (Alert, Incident) + OpenAPI spec at /api/v1/open_api.
    # Forward is last so the explicit composite routes above win; everything
    # else under /api/v1 is handled by AshJsonApi.
    forward "/", JsonApiRouter
  end

  # GitHub webhook uses signature verification, not Bearer auth
  scope "/api/webhooks", OpsCenterWeb.Api do
    pipe_through [:api_webhook, :rate_limited_api]

    post "/github", GitHubWebhookController, :handle

    # B-4730: ticketing providers (projection inbound sync).
    post "/ticketing/github", TicketingWebhookController, :github
    post "/ticketing/jira", TicketingWebhookController, :jira
  end

  # Internal API for Build Agent to report deployment status and logs
  scope "/api/internal", OpsCenterWeb.Api do
    pipe_through [:internal_api]

    post "/deployments/:id/log", InternalController, :append_log
    post "/deployments/:id/status", InternalController, :update_status
    post "/deployments/:id/telemetry", InternalController, :push_telemetry
    post "/telemetry", InternalController, :push_generic_telemetry

    # B-2831 (H9-P1): the HOST-ADMIN roster the Ansible host_admins role
    # consumes at play time — ops_center is the source of truth for admin
    # membership, so there is no sync step to drift.
    get "/host-admins", InternalController, :host_admins

    # B-5113: Ansible's victorialogs role hands the store's select password
    # to ops center (checked against the store, stored encrypted, bound).
    post "/victorialogs/select-password", VictoriaLogsController, :select_password

    # B-2829 (H9-P2): short-lived ops-agent host-SSH certificates for agent
    # sessions (coding_agent mints per coder run).
    post "/ssh-cert", InternalController, :ssh_cert

    # B-54: narrow GitHub tokens from OpsCenter's App for the Agents add-on
    # (a :github_token_minter grant only).
    post "/github-token", GitHubTokenController, :create

    # B-19: one project's dev secrets for the coding agent (a
    # :dev_secrets_reader grant only).
    post "/dev-secrets/:slug", DevSecretsController, :create

    post "/heartbeat", HeartbeatController, :heartbeat

    # B-3252: the private metrics channel. Capability grants only — the
    # controller refuses the shared bearer and takes the project from the grant.
    post "/metrics", MetricsIngestController, :create

    # B-3261: versioned campaign event aggregates. Capability grants only;
    # identity comes from the grant, never from the payload.
    post "/analytics", AnalyticsIngestController, :create

    # B-42: cron check-ins from apps that schedule their own jobs. Capability
    # grants only; the project comes from the grant, never from the request.
    post "/crons/:cron/checkin", CronCheckinController, :create

    # B-1007: ops_center's INTENDED fleet for a project — the quorum
    # denominator a project cannot derive about itself from inside a
    # partition. Read-only; intent (composition), never observation.
    get "/fleet/:slug", FleetIntentController, :show

    # B-434: slow-cadence per-host storage facts (zpool/dataset/snapshot/mount)
    # from the fusebox HostFactsPump — separate from the liveness heartbeat.
    post "/host_facts", HostFactsController, :host_facts

    # B-436: project-node status (off-mesh, no fusebox) — app_a reports a
    # project node's status.json.
    post "/project_node_status", ProjectNodeStatusController, :report

    # B-821: nightly backup outcome, reported BY the backup host (server3 has no
    # fusebox, and the old SSH pull could never work — no ssh binary in the VM).
    # Names only the databases that dumped successfully; the rest age out.
    post "/backup_status", BackupStatusController, :report

    post "/security/events", InternalController, :push_security_events

    # B-118: external HTTPS probe results from the server3 witness prober.
    post "/probe-results", InternalController, :push_probe_results

    get "/network-pools/:project_slug/:server_name", InternalController, :network_pool

    # B-824: which host units this server should report on. The declaration moved
    # out of fusebox's hardcoded @default_watched_units and into ManagedService
    # rows, so ops_center declares and fusebox observes (§1.1 / §4 invariant 1).
    get "/watched_units/:server_name", WatchedUnitsController, :index

    post "/artifacts", ArtifactController, :create
    post "/artifacts/:hash/status", ArtifactController, :update_status
    post "/artifacts/:hash/present_on", ArtifactController, :present_on
    post "/artifacts/inventory", ArtifactController, :inventory

    post "/build-queue/claim", BuildQueueController, :claim
    post "/build-queue/:id/done", BuildQueueController, :done
    post "/build-queue/:id/failed", BuildQueueController, :failed
    post "/build-queue/:id/step", BuildQueueController, :step
    post "/build-queue/:id/log", BuildQueueController, :log
    post "/build-queue/:id/dependency-manifest", DependencyManifestController, :create

    # B-1335 phase 1: runtime custom-domain onboarding for a project —
    # app_b's community-domain admin calls these to add/remove edge
    # routing + TLS for a domain (no Ansible run, no operator).
    get "/projects/:project_slug/domains", ProjectDomainsController, :index
    post "/projects/:project_slug/domains", ProjectDomainsController, :create
    delete "/projects/:project_slug/domains/:domain", ProjectDomainsController, :delete

    # B-2321 P2: the harness gate runner reports gate step timings and reads
    # them back to size its gate deadline. `:gate_runner` grant only.
    post "/step_timings", StepTimingsController, :create
    get "/step_timings/:project/:kind", StepTimingsController, :show
  end

  # Boot-time secret bundle fetch for in-VM ops_center_runtime bootstrap.
  # Auth is the per-VM boot token, not the shared internal API token.
  scope "/api/internal", OpsCenterWeb.Api do
    pipe_through [:vm_boot_api]

    post "/secrets/bundle", SecretsBundleController, :fetch
  end

  scope "/", OpsCenterWeb do
    pipe_through [:browser, :rate_limited_auth]

    # Public signup is disabled (bogus signups): no register route/UI. Operators
    # are created by admins on /users. Password + magic-link registration are
    # switched off on the User resource's strategies.
    auth_routes AuthController, User, path: "/auth"
    sign_out_route AuthController

    # Remove these if you'd like to use your own authentication views
    sign_in_route reset_path: "/reset",
                  auth_routes_prefix: "/auth",
                  on_mount: [{OpsCenterWeb.LiveUserAuth, :live_no_user}],
                  overrides: [
                    OpsCenterWeb.AuthOverrides,
                    DaisyUI
                  ]

    # Remove this if you do not want to use the reset password feature
    reset_route auth_routes_prefix: "/auth",
                overrides: [
                  OpsCenterWeb.AuthOverrides,
                  DaisyUI
                ]

    # Remove this if you do not use the confirmation strategy
    confirm_route User, :confirm_new_user,
      auth_routes_prefix: "/auth",
      overrides: [OpsCenterWeb.AuthOverrides, DaisyUI]

    # Remove this if you do not use the magic link strategy.
    magic_sign_in_route(User, :magic_link,
      auth_routes_prefix: "/auth",
      overrides: [OpsCenterWeb.AuthOverrides, DaisyUI]
    )
  end

  # Other scopes may use custom stacks.
  # scope "/api", OpsCenterWeb do
  #   pipe_through :api
  # end

  # Enable LiveDashboard and Swoosh mailbox preview in development
  if Application.compile_env(:ops_center, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: OpsCenterWeb.Telemetry
      forward "/mailbox", Elixir.Plug.Swoosh.MailboxPreview
    end

    scope "/" do
      pipe_through :browser

      oban_dashboard("/oban")
    end
  end
end
