defmodule OpsCenter.Ticketing.Provider do
  @moduledoc """
  Behaviour for a ticketing system of record (B-4730).

  OpsCenter's backlog is a *projection*: the `B-NNN` alias is always
  allocated locally (it is the stable key for trailers, MCP tools,
  claims and audit), while title/body/comments/status flow to an
  external provider (GitHub Issues, Jira) when one is configured, or
  stay purely local (`:local`, the zero-config default).

  Providers are dumb about OpsCenter policy: `OpsCenter.Ticketing.Sync`
  resolves which provider an item uses (per-ticket pin → per-project
  `Project.config["ticket_provider"]` → install default
  `:ticket_provider`), calls these callbacks, and stamps the result
  (`external_key`, `external_url`, `provider_status`, `sync_state`)
  onto the item. Status mapping lives here, at the edge:

    * outbound: internal `:shipped`/`:superseded` closes the external
      issue; everything else keeps it open.
    * inbound: external state is recorded in `provider_status` and
      title/body are refreshed, but internal status is NEVER auto-flipped
      (external "closed" might mean wontfix; shipping is an OpsCenter
      decision recorded via `ship_backlog_item`).

  Adding a provider (Linear, GitLab, …) = one module implementing this
  behaviour + a line in `Sync.provider_module/1`. No core changes.
  """

  alias OpsCenter.Planning.BacklogItem

  @type ref :: %{
          external_key: String.t() | nil,
          external_url: String.t() | nil,
          provider_status: String.t() | nil
        }

  @type fetched :: %{
          title: String.t() | nil,
          body: String.t() | nil,
          provider_status: String.t() | nil
        }

  @type inbound :: %{
          external_key: String.t(),
          title: String.t() | nil,
          body: String.t() | nil,
          provider_status: String.t() | nil
        }

  @callback create_issue(BacklogItem.t()) :: {:ok, ref()} | {:error, term()}
  @callback update_issue(BacklogItem.t()) :: {:ok, ref()} | {:error, term()}
  @callback comment_issue(BacklogItem.t(), body :: String.t()) :: :ok | {:error, term()}
  @callback fetch_issue(BacklogItem.t()) :: {:ok, fetched()} | {:error, term()}
  @callback parse_webhook(event :: String.t() | nil, payload :: map()) ::
              {:ok, inbound()} | :ignore
end
