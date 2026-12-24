defmodule OpsCenter.Ticketing.Providers.Jira do
  @moduledoc """
  Jira provider (B-4730) — built for fleets whose teams already live in
  Jira.

  Config (all via `config :ops_center`, wired from env in runtime.exs):
    * `:ticketing_jira_base_url` — e.g. `"https://example.atlassian.net"`
    * `:ticketing_jira_email` + `:ticketing_jira_token` — HTTP basic auth
      ( Atlassian API token)
    * `:ticketing_jira_projects` — `%{project_slug => "KEY"}` map
      (env `TICKET_JIRA_PROJECTS`, JSON)
    * `:ticketing_jira_default_project` — fallback project key
    * `:ticketing_jira_issue_type` — issue type name for created issues
      (env `TICKET_JIRA_ISSUE_TYPE`, default `"Task"`; Jira Cloud
      rejects a create without one, B-28)
    * `:ticketing_jira_done_transitions` / `:ticketing_jira_close_transitions`
      — transition target names for shipped/superseded (defaults below)

  Bodies are converted markdown→ADF minimally (paragraphs; headings and
  code lose formatting in v1 — documented limitation, title + B-NNN
  footer always survive). Inbound ADF→text is equally plain.

  Outbound status mapping: `:shipped` → first matching done-transition,
  `:superseded` → first matching close-transition. No matching
  transition is an explicit error (`{:no_transition, available}`)
  stamped failed by the sync worker — never a silent no-op.
  """

  @behaviour OpsCenter.Ticketing.Provider

  @impl true
  def create_issue(item) do
    with {:ok, project_key} <- project_key_for(item) do
      :post
      |> request("/rest/api/3/issue", %{
        "fields" => %{
          "project" => %{"key" => project_key},
          "issuetype" => %{"name" => issue_type()},
          "summary" => item.title,
          "description" => text_to_adf(outbound_body(item))
        }
      })
      |> ref_from()
    end
  end

  @impl true
  def update_issue(item) do
    with {:ok, key} <- issue_key(item),
         {:ok, _} <-
           request(:put, "/rest/api/3/issue/#{key}", %{
             "fields" => %{
               "summary" => item.title,
               "description" => text_to_adf(outbound_body(item))
             }
           }),
         :ok <- maybe_transition(item, key) do
      ref_from({:ok, %{"key" => key}})
    end
  end

  @impl true
  def comment_issue(item, body) do
    with {:ok, key} <- issue_key(item) do
      case request(:post, "/rest/api/3/issue/#{key}/comment", %{
             "body" => text_to_adf("#{item.number} via OpsCenter:\n\n#{body}")
           }) do
        {:ok, _} -> :ok
        {:error, _} = error -> error
      end
    end
  end

  @impl true
  def fetch_issue(item) do
    with {:ok, key} <- issue_key(item),
         {:ok, resp} <-
           request(:get, "/rest/api/3/issue/#{key}?fields=summary,description,status") do
      fields = resp["fields"] || %{}

      {:ok,
       %{
         title: fields["summary"],
         body: adf_to_text(fields["description"]),
         provider_status: get_in(fields, ["status", "name"])
       }}
    end
  end

  @impl true
  def parse_webhook(event, payload) when event in ["jira:issue_created", "jira:issue_updated", nil] do
    with key when is_binary(key) <- get_in(payload, ["issue", "key"]),
         fields when is_map(fields) <- get_in(payload, ["issue", "fields"]) do
      {:ok,
       %{
         external_key: key,
         title: fields["summary"],
         body: adf_to_text(fields["description"]),
         provider_status: get_in(fields, ["status", "name"])
       }}
    else
      _ -> :ignore
    end
  end

  def parse_webhook(_event, _payload), do: :ignore

  # --- transitions -------------------------------------------------------

  defp maybe_transition(%{status: :shipped} = item, key), do: transition(item, key, done_transition_names())

  defp maybe_transition(%{status: :superseded} = item, key), do: transition(item, key, close_transition_names())

  defp maybe_transition(_item, _key), do: :ok

  defp transition(_item, key, names) do
    with {:ok, resp} <- request(:get, "/rest/api/3/issue/#{key}/transitions"),
         {:ok, transition} <- find_transition(resp["transitions"] || [], names) do
      case request(:post, "/rest/api/3/issue/#{key}/transitions", %{
             "transition" => %{"id" => transition["id"]}
           }) do
        {:ok, _} -> :ok
        {:error, _} = error -> error
      end
    end
  end

  defp find_transition(transitions, names) do
    wanted = Enum.map(names, &String.downcase/1)

    case Enum.find(transitions, fn t ->
           String.downcase(t["name"] || "") in wanted or
             String.downcase(get_in(t, ["to", "name"]) || "") in wanted
         end) do
      nil ->
        {:error,
         {:no_transition,
          Enum.map_join(transitions, ", ", fn t ->
            "#{t["name"]}→#{get_in(t, ["to", "name"])}"
          end)}}

      transition ->
        {:ok, transition}
    end
  end

  defp done_transition_names do
    Application.get_env(:ops_center, :ticketing_jira_done_transitions, [
      "Done",
      "Closed",
      "Resolved"
    ])
  end

  defp close_transition_names do
    Application.get_env(:ops_center, :ticketing_jira_close_transitions, [
      "Closed",
      "Cancelled",
      "Won't Do"
    ])
  end

  # --- mapping helpers ---------------------------------------------------

  defp outbound_body(item), do: OpsCenter.Ticketing.Footer.render(item)

  defp ref_from({:ok, %{"key" => key} = resp}) do
    base = base_url()

    {:ok,
     %{
       external_key: key,
       external_url: if(base, do: "#{base}/browse/#{key}"),
       provider_status: get_in(resp, ["fields", "status", "name"])
     }}
  end

  defp ref_from({:error, _} = error), do: error
  defp ref_from(_other), do: {:error, :bad_response}

  defp issue_key(%{external_key: key}) when is_binary(key) and key != "", do: {:ok, key}
  defp issue_key(_item), do: {:error, :not_created}

  @doc """
  Resolve the Jira project key: configured slug map (first matching
  project), then the install default.
  """
  def project_key_for(item) do
    configured = Application.get_env(:ops_center, :ticketing_jira_projects, %{})

    slugs = item |> Map.get(:projects, []) |> Enum.map(& &1.slug)
    mapped = Enum.find_value(slugs, fn slug -> configured[slug] end)
    fallback = Application.get_env(:ops_center, :ticketing_jira_default_project)

    cond do
      is_binary(mapped) and mapped != "" -> {:ok, mapped}
      is_binary(fallback) and fallback != "" -> {:ok, fallback}
      true -> {:error, :no_jira_project_mapping}
    end
  end

  defp issue_type do
    case Application.get_env(:ops_center, :ticketing_jira_issue_type) do
      name when is_binary(name) and name != "" -> name
      _ -> "Task"
    end
  end

  defp base_url do
    case Application.get_env(:ops_center, :ticketing_jira_base_url) do
      url when is_binary(url) and url != "" -> String.trim_trailing(url, "/")
      _ -> nil
    end
  end

  # --- ADF conversion (minimal, v1) ---------------------------------------

  @doc "Markdown-ish text → Atlassian Document Format (paragraphs only)."
  def text_to_adf(text) when is_binary(text) do
    content =
      text
      |> String.split(~r/\n\s*\n/, trim: true)
      |> Enum.map(fn para ->
        %{
          "type" => "paragraph",
          "content" => [%{"type" => "text", "text" => String.trim(para)}]
        }
      end)

    %{
      "type" => "doc",
      "version" => 1,
      "content" => if(content == [], do: [%{"type" => "paragraph", "content" => []}], else: content)
    }
  end

  def text_to_adf(_), do: text_to_adf("")

  @doc "ADF (or plain string) → plain text, paragraphs joined by blank lines."
  def adf_to_text(%{"type" => "doc", "content" => content}) when is_list(content) do
    content
    |> Enum.map(&adf_node_text/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  def adf_to_text(text) when is_binary(text), do: text
  def adf_to_text(_), do: nil

  # The Jira editor stores a line break inside a paragraph as a hardBreak node,
  # and a divider as a rule node (B-48).
  defp adf_node_text(%{"type" => "hardBreak"}), do: "\n"
  defp adf_node_text(%{"type" => "rule"}), do: "---"

  defp adf_node_text(%{"content" => content}) when is_list(content) do
    Enum.map_join(content, "", &adf_node_text/1)
  end

  defp adf_node_text(%{"text" => text}) when is_binary(text), do: text
  defp adf_node_text(_), do: ""

  # --- HTTP ---------------------------------------------------------------

  defp request(method, path, body \\ nil) do
    base = base_url()
    email = Application.get_env(:ops_center, :ticketing_jira_email)
    token = Application.get_env(:ops_center, :ticketing_jira_token)

    cond do
      is_nil(base) ->
        {:error, :missing_jira_base_url}

      not (is_binary(email) and email != "" and is_binary(token) and token != "") ->
        {:error, :missing_jira_credentials}

      true ->
        opts =
          [
            base_url: base,
            auth: {:basic, "#{email}:#{token}"},
            headers: [{"accept", "application/json"}]
          ] ++ Application.get_env(:ops_center, :ticketing_http_opts, [])

        req =
          opts
          |> Req.new()
          |> then(fn r -> if body, do: Req.merge(r, json: body), else: r end)

        case Req.request(req, method: method, url: path) do
          {:ok, %{status: status, body: resp}} when status in 200..299 ->
            {:ok, resp || %{}}

          {:ok, %{status: status, body: resp}} ->
            {:error, {:http, status, resp |> inspect() |> String.slice(0, 300)}}

          {:error, reason} ->
            {:error, {:transport, reason |> inspect() |> String.slice(0, 300)}}
        end
    end
  end
end
