defmodule OpsCenter.Ticketing.Providers.GitHub do
  @moduledoc """
  GitHub Issues provider (B-4730).

  The ticket's external home is a GitHub issue in the repo resolved by
  `repo_for/1`:
    1. `config :ops_center, :ticketing_github_repos` — a
       `%{project_slug => "owner/repo"}` map (set from the
       `TICKET_GITHUB_REPOS` JSON env in runtime.exs, or directly in
       deployment config). First matching project slug of the ticket wins.
    2. the ticket's own `repo` field when it already looks like
       `"owner/repo"`.

  Auth: `config :ops_center, :ticketing_github_token` (env
  `GITHUB_TOKEN` in runtime.exs) — a token with Issues read/write on
  the mapped repos. HTTP goes through Req with the
  `:ticketing_http_opts` app-env seam (tests stub it with `Req.Test`,
  the coding-agent-client pattern).

  Outbound mapping: `:shipped`/`:superseded` → `state: "closed"`,
  everything else open, always with the B-NNN alias in the body footer
  so the two systems cross-reference without a lookup.
  """

  @behaviour OpsCenter.Ticketing.Provider

  @api_base "https://api.github.com"

  @impl true
  def create_issue(item) do
    with {:ok, repo} <- repo_for(item) do
      :post
      |> request("/repos/#{repo}/issues", %{
        "title" => item.title,
        "body" => outbound_body(item)
      })
      |> ref_from(item)
    end
  end

  @impl true
  def update_issue(item) do
    with {:ok, repo} <- repo_for(item),
         {:ok, number} <- issue_number(item) do
      :patch
      |> request("/repos/#{repo}/issues/#{number}", %{
        "title" => item.title,
        "body" => outbound_body(item),
        "state" => outbound_state(item)
      })
      |> ref_from(item)
    end
  end

  @impl true
  def comment_issue(item, body) do
    with {:ok, repo} <- repo_for(item),
         {:ok, number} <- issue_number(item) do
      case request(:post, "/repos/#{repo}/issues/#{number}/comments", %{
             "body" => "#{item.number} via OpsCenter:\n\n#{body}"
           }) do
        {:ok, _} -> :ok
        {:error, _} = error -> error
      end
    end
  end

  @impl true
  def fetch_issue(item) do
    with {:ok, repo} <- repo_for(item),
         {:ok, number} <- issue_number(item),
         {:ok, body} <- request(:get, "/repos/#{repo}/issues/#{number}") do
      {:ok,
       %{
         title: body["title"],
         body: body["body"],
         provider_status: body["state"]
       }}
    end
  end

  @impl true
  def parse_webhook(event, payload) when event in ["opened", "edited", "closed", "reopened", nil] do
    with repo when is_binary(repo) <- get_in(payload, ["repository", "full_name"]),
         %{"number" => n, "title" => title, "body" => body, "state" => state} <-
           payload["issue"] do
      {:ok,
       %{
         external_key: "#{repo}##{n}",
         title: title,
         body: body,
         provider_status: state
       }}
    else
      _ -> :ignore
    end
  end

  def parse_webhook(_event, _payload), do: :ignore

  # --- mapping helpers -------------------------------------------------

  defp outbound_state(%{status: status}) when status in [:shipped, :superseded], do: "closed"
  defp outbound_state(_item), do: "open"

  defp outbound_body(item) do
    """
    #{item.body}

    ---
    OpsCenter #{item.number}#{item.superseded_by && " · superseded by #{item.superseded_by}"}
    """
  end

  defp ref_from({:ok, body}, _item) do
    {:ok,
     %{
       external_key: external_key_from_body(body),
       external_url: body["html_url"],
       provider_status: body["state"]
     }}
  end

  defp ref_from({:error, _} = error, _item), do: error

  defp external_key_from_body(%{"repository_url" => url, "number" => n}) do
    repo =
      url
      |> String.replace_prefix(@api_base <> "/repos/", "")
      |> URI.decode()

    "#{repo}##{n}"
  end

  defp external_key_from_body(_), do: nil

  defp issue_number(%{external_key: key}) when is_binary(key) do
    case String.split(key, "#") do
      [_repo, n] ->
        case Integer.parse(n) do
          {num, ""} -> {:ok, num}
          _ -> {:error, :bad_external_key}
        end

      _ ->
        {:error, :bad_external_key}
    end
  end

  defp issue_number(_item), do: {:error, :not_created}

  @doc """
  Resolve the `"owner/repo"` for an item: configured slug map first
  (in the item's project order), then the item's own `repo` field when
  it already is an owner/repo pair.
  """
  def repo_for(item) do
    configured = Application.get_env(:ops_center, :ticketing_github_repos, %{})

    slugs =
      item
      |> Map.get(:projects, [])
      |> Enum.map(& &1.slug)

    mapped = Enum.find_value(slugs, fn slug -> configured[slug] end)

    cond do
      is_binary(mapped) and mapped != "" ->
        {:ok, mapped}

      is_binary(item.repo) and String.contains?(item.repo, "/") ->
        {:ok, item.repo}

      true ->
        {:error, :no_repo_mapping}
    end
  end

  # --- HTTP -------------------------------------------------------------

  defp request(method, path, body \\ nil) do
    token = Application.get_env(:ops_center, :ticketing_github_token)

    if is_binary(token) and token != "" do
      opts =
        [
          base_url: @api_base,
          auth: {:bearer, token},
          headers: [{"accept", "application/vnd.github+json"}]
        ] ++ Application.get_env(:ops_center, :ticketing_http_opts, [])

      req =
        opts
        |> Req.new()
        |> then(fn r ->
          if body, do: Req.merge(r, json: body), else: r
        end)

      case Req.request(req, method: method, url: path) do
        {:ok, %{status: status, body: resp}} when status in 200..299 ->
          {:ok, resp}

        {:ok, %{status: status, body: resp}} ->
          {:error, {:http, status, resp |> inspect() |> String.slice(0, 300)}}

        {:error, reason} ->
          {:error, {:transport, reason |> inspect() |> String.slice(0, 300)}}
      end
    else
      {:error, :missing_github_token}
    end
  end
end
