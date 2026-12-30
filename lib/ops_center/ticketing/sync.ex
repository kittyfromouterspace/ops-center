defmodule OpsCenter.Ticketing.Sync do
  @moduledoc """
  The sync engine between the local backlog projection and the external
  provider (B-4730). All policy lives here; providers stay dumb.

  Resolution order for an item's provider:
    1. `item.ticket_provider` when pinned (stamped on first sync)
    2. per-project override: any linked project's
       `config["ticket_provider"]` (`"github" | "jira" | "local" | "none"`)
    3. install default: `config :ops_center, :ticket_provider`
       (env `TICKET_PROVIDER`, default `:local`)

  Write path is async: writes enqueue `TicketSyncWorker`; the worker
  calls create-or-update, then stamps the projection
  (`external_key/url`, `provider_status`, `sync_state`,
  `provider_updated_at`). Failures stamp `sync_state: :failed` +
  `last_sync_error` and return an error so Oban retries with backoff;
  the periodic poll worker re-enqueues failures hourly.

  Inbound path (webhook/poll fetch) refreshes title/body +
  `provider_status` only — internal status is never auto-flipped
  (see `OpsCenter.Ticketing.Provider` moduledoc for the rationale).
  """

  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Ticketing.Providers.GitHub
  alias OpsCenter.Ticketing.Providers.Jira
  alias OpsCenter.Ticketing.Providers.Local

  require Ash.Query
  require Logger

  @type provider_name :: :local | :github | :jira | :none

  @doc "Resolve the provider name for an item (item must have `:projects` loaded for step 2)."
  @spec provider_name(BacklogItem.t()) :: provider_name()
  def provider_name(%{ticket_provider: pinned}) when pinned in [:github, :jira] do
    pinned
  end

  def provider_name(item) do
    project_override(item) || install_default()
  end

  defp project_override(item) do
    item
    |> Map.get(:projects, [])
    |> Enum.find_value(fn project ->
      case get_in(project.config || %{}, ["ticket_provider"]) do
        name when name in ["github", "jira"] -> String.to_existing_atom(name)
        "local" -> :local
        "none" -> :none
        _ -> nil
      end
    end)
  end

  defp install_default do
    case Application.get_env(:ops_center, :ticket_provider, :local) do
      p when p in [:local, :github, :jira, :none] -> p
      p when is_binary(p) -> parse_name(p)
      _ -> :local
    end
  end

  defp parse_name(name) do
    case String.to_existing_atom(name) do
      p when p in [:local, :github, :jira, :none] -> p
      _ -> :local
    end
  rescue
    ArgumentError -> :local
  end

  @doc "The provider module for a name, or nil for `:none`."
  @spec provider_module(provider_name()) :: module() | nil
  def provider_module(:local), do: Local
  def provider_module(:github), do: GitHub
  def provider_module(:jira), do: Jira
  def provider_module(:none), do: nil

  @doc """
  Push the item's current state to its provider (create when no
  external key yet, update otherwise) and stamp the projection.
  Returns `:ok` or `{:error, reason}` (the worker retries on error).
  """
  @spec perform_item(BacklogItem.t()) :: :ok | {:error, term()}
  def perform_item(item) do
    provider = provider_name(item)

    case provider_module(provider) do
      nil ->
        stamp(item, %{ticket_provider: :none, sync_state: :local})

      module ->
        result =
          if is_binary(item.external_key) and item.external_key != "" do
            module.update_issue(item)
          else
            module.create_issue(item)
          end

        apply_result(item, provider, result)
    end
  end

  @doc """
  Push one activity's narrative as an external comment. Retries are the
  caller's job (Oban): `:not_created` while the issue doesn't exist yet
  is an error so the job backs off until the create lands.

  `activity` may carry `:from` and `:asked` (e-mail addresses). A Jira copy
  starts with them, because Jira shows the account of the API token as the
  author of every copy (B-83). Other providers get no names: a GitHub issue
  can be public.
  """
  @spec perform_comment(BacklogItem.t(), map()) :: :ok | {:error, term()}
  def perform_comment(item, activity) do
    body = activity.summary

    if not is_binary(body) or body == "" do
      :ok
    else
      case provider_module(provider_name(item)) do
        nil -> :ok
        Local -> :ok
        Jira -> Jira.comment_issue(item, names_line(activity) <> body)
        module -> module.comment_issue(item, body)
      end
    end
  end

  defp names_line(%{from: from, asked: asked}) when not is_nil(from) and not is_nil(asked),
    do: "#{from} asks #{asked}:\n\n"

  defp names_line(%{from: from}) when not is_nil(from), do: "From #{from}:\n\n"
  defp names_line(_activity), do: ""

  @doc """
  Pull the external state for an item with an external key and apply
  title/body/provider_status to the projection when changed. Local/none
  providers and uncreated items are no-ops; never-created items that
  are in `:failed` state are the poll worker's re-enqueue concern.
  """
  @spec refresh_from_provider(BacklogItem.t()) :: :ok | {:error, term()}
  def refresh_from_provider(item) do
    with module when not is_nil(module) <- provider_module(provider_name(item)),
         true <- is_binary(item.external_key) and item.external_key != "",
         {:ok, fetched} <- module.fetch_issue(item) do
      apply_inbound(%{
        external_key: item.external_key,
        title: fetched.title,
        body: fetched.body,
        provider_status: fetched.provider_status
      })
    else
      nil -> :ok
      false -> :ok
      {:error, _} = error -> error
    end
  end

  @doc """
  Apply an inbound (webhook/poll) payload to the projection row found by
  `external_key`. Title/body/provider_status only — see moduledoc.
  Returns `:ok`, `:ignore` (no matching item), or `{:error, term}`.
  """
  @spec apply_inbound(map()) :: :ok | :ignore | {:error, term()}
  def apply_inbound(%{external_key: key} = inbound) when is_binary(key) do
    case BacklogItem
         |> Ash.Query.filter(external_key == ^key)
         |> Ash.read_one(authorize?: false) do
      {:ok, nil} ->
        :ignore

      {:ok, item} ->
        attrs =
          %{
            title: inbound[:title],
            # B-32: drop our own footer, or the next push appends another.
            body: OpsCenter.Ticketing.Footer.strip(inbound[:body]),
            provider_status: inbound[:provider_status],
            provider_updated_at: DateTime.utc_now()
          }
          |> Enum.reject(fn {_k, v} -> is_nil(v) end)
          |> Map.new()

        case item
             |> Ash.Changeset.for_update(:apply_inbound, attrs, authorize?: false)
             |> Ash.update() do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  def apply_inbound(_inbound), do: :ignore

  # --- stamping -----------------------------------------------------------

  defp apply_result(item, provider, {:ok, ref}) do
    stamp(item, %{
      ticket_provider: provider,
      external_key: ref.external_key || item.external_key,
      external_url: ref.external_url || item.external_url,
      provider_status: ref.provider_status || item.provider_status,
      sync_state: sync_state_for(provider),
      last_sync_error: nil,
      provider_updated_at: DateTime.utc_now()
    })
  end

  defp apply_result(item, provider, {:error, reason}) do
    Logger.warning("Ticketing.Sync #{item.number} via #{provider} failed: #{reason |> inspect() |> String.slice(0, 300)}")

    stamp(item, %{
      ticket_provider: provider,
      sync_state: :failed,
      last_sync_error: reason |> inspect() |> String.slice(0, 500)
    })

    {:error, reason}
  end

  defp sync_state_for(:local), do: :local
  defp sync_state_for(_), do: :synced

  defp stamp(item, attrs) do
    # Skip no-op stamps (local provider on every write would otherwise
    # churn updated_at and re-fire hash recomputation down the line).
    # provider_updated_at is excluded from the comparison: it is a
    # freshness marker, not state.
    comparable = Map.keys(attrs) -- [:provider_updated_at]

    if Map.take(item, comparable) == Map.take(attrs, comparable) do
      :ok
    else
      case item
           |> Ash.Changeset.for_update(:apply_ticket_sync, attrs, authorize?: false)
           |> Ash.update() do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end
end
