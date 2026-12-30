defmodule OpsCenter.TicketingTest do
  @moduledoc """
  B-4730: provider resolution, async push + stamp, comment push,
  inbound apply, and provider HTTP contracts (Req.Test stubs — the
  the coding-agent service-client seam pattern via `:ticketing_http_opts`).
  """
  use OpsCenter.DataCase, async: false
  use Oban.Testing, repo: OpsCenter.Repo

  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.TicketSyncWorker
  alias OpsCenter.Ticketing.Footer
  alias OpsCenter.Ticketing.Providers.GitHub
  alias OpsCenter.Ticketing.Providers.Jira
  alias OpsCenter.Ticketing.Sync

  @gh_stub __MODULE__.GitHubStub
  @jira_stub __MODULE__.JiraStub
  @env_keys [
    :ticket_provider,
    :ticketing_github_token,
    :ticketing_github_repos,
    :ticketing_jira_base_url,
    :ticketing_jira_email,
    :ticketing_jira_token,
    :ticketing_jira_projects,
    :ticketing_jira_default_project,
    :ticketing_jira_issue_type,
    :ticketing_http_opts
  ]

  setup do
    prev = Map.new(@env_keys, fn k -> {k, Application.get_env(:ops_center, k)} end)
    Application.put_env(:ops_center, :ticketing_http_opts, plug: {Req.Test, @gh_stub})

    on_exit(fn ->
      Enum.each(prev, fn
        {k, nil} -> Application.delete_env(:ops_center, k)
        {k, v} -> Application.put_env(:ops_center, k, v)
      end)
    end)

    # GitHub stub: echoes requested state on PATCH so outbound mapping
    # is observable through the stamped provider_status.
    Req.Test.stub(@gh_stub, fn conn ->
      body = conn |> Plug.Conn.read_body() |> elem(1)
      decoded = if body == "", do: %{}, else: Jason.decode!(body)
      path = conn.request_path

      cond do
        conn.method == "POST" and String.ends_with?(path, "/issues") ->
          Req.Test.json(conn, %{
            "number" => 42,
            "html_url" => "https://github.com/acme/widgets/issues/42",
            "state" => "open",
            "repository_url" => "https://api.github.com/repos/acme/widgets"
          })

        conn.method == "PATCH" ->
          Application.put_env(:ops_center, :test_last_patch_state, decoded["state"])

          Req.Test.json(conn, %{
            "number" => 42,
            "html_url" => "https://github.com/acme/widgets/issues/42",
            "state" => decoded["state"] || "open",
            "repository_url" => "https://api.github.com/repos/acme/widgets"
          })

        conn.method == "POST" and String.ends_with?(path, "/comments") ->
          Application.put_env(:ops_center, :test_last_comment, path)
          Application.put_env(:ops_center, :test_last_comment_text, decoded["body"])
          Req.Test.json(conn, %{"id" => 7})

        conn.method == "GET" ->
          Req.Test.json(conn, %{
            "title" => "External title",
            "body" => "External body",
            "state" => "open"
          })

        true ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{})
      end
    end)

    :ok
  end

  defp put_jira_env do
    Application.put_env(:ops_center, :ticketing_http_opts, plug: {Req.Test, @jira_stub})
    Application.put_env(:ops_center, :ticket_provider, :jira)
    Application.put_env(:ops_center, :ticketing_jira_base_url, "https://acme.atlassian.net")
    Application.put_env(:ops_center, :ticketing_jira_email, "ops@example.org")
    Application.put_env(:ops_center, :ticketing_jira_token, "test-token")
    Application.put_env(:ops_center, :ticketing_jira_projects, %{"demo" => "ENG"})
  end

  defp create_item(attrs \\ %{}) do
    defaults = %{title: "Fix the widget", impact: 3, complexity: 2, project_slugs: ["demo"]}
    {:ok, item} = Factory.create_ticket(Map.merge(defaults, attrs), authorize?: false)
    item
  end

  defp reload(item), do: Ash.load!(item, [:projects], authorize?: false)

  defp perform(item, extra \\ %{}) do
    args = Map.merge(%{"backlog_item_id" => item.id}, extra)
    TicketSyncWorker.perform(%Oban.Job{args: args})
  end

  describe "resolution + local default" do
    test "default install: worker stamps :local and makes no external reference" do
      Application.put_env(:ops_center, :ticket_provider, :local)
      Factory.create!(:project, %{slug: "demo", config: %{"ticket_provider" => "local"}})

      item = create_item()
      assert :ok = perform(item)

      reloaded = Ash.get!(BacklogItem, item.id, authorize?: false)
      assert reloaded.ticket_provider == :local
      assert reloaded.sync_state == :local
      assert is_nil(reloaded.external_key)
    end

    test "per-project config overrides the install default" do
      Application.put_env(:ops_center, :ticket_provider, :local)
      Application.put_env(:ops_center, :ticketing_github_token, "test-token")
      Application.put_env(:ops_center, :ticketing_github_repos, %{"demo" => "acme/widgets"})

      Factory.create!(:project, %{
        slug: "demo",
        config: %{"ticket_provider" => "github"}
      })

      item = create_item()
      assert Sync.provider_name(reload(item)) == :github
      assert :ok = perform(item)

      reloaded = Ash.get!(BacklogItem, item.id, authorize?: false)
      assert reloaded.external_key == "acme/widgets#42"
      assert reloaded.external_url == "https://github.com/acme/widgets/issues/42"
      assert reloaded.sync_state == :synced
      assert reloaded.ticket_provider == :github
    end
  end

  describe "GitHub push" do
    setup do
      Application.put_env(:ops_center, :ticketing_github_token, "test-token")
      Application.put_env(:ops_center, :ticketing_github_repos, %{"demo" => "acme/widgets"})
      Factory.create!(:project, %{slug: "demo", config: %{"ticket_provider" => "github"}})
      :ok
    end

    test "shipped items close the GitHub issue" do
      item = create_item()
      assert :ok = perform(item)

      {:ok, _} = BacklogItem.ship(item, %{summary: "shipped it"}, authorize?: false)
      shipped = BacklogItem |> Ash.get!(item.id, authorize?: false) |> reload()
      assert shipped.status == :shipped

      assert :ok = Sync.perform_item(shipped)
      assert Application.get_env(:ops_center, :test_last_patch_state) == "closed"

      reloaded = Ash.get!(BacklogItem, item.id, authorize?: false)
      assert reloaded.provider_status == "closed"
    end

    test "comments push to the issue" do
      item = create_item()
      assert :ok = perform(item)

      {:ok, _item} =
        BacklogItem.comment(item, %{summary: "looks fixed locally"}, authorize?: false)

      activity = Enum.find(activity_list(item), &(&1.action == :commented))

      assert :ok = perform(item, %{"backlog_activity_id" => activity.id})
      assert Application.get_env(:ops_center, :test_last_comment) =~ "/issues/42/comments"
    end

    test "missing token stamps :failed with the reason" do
      Application.delete_env(:ops_center, :ticketing_github_token)
      item = create_item()

      assert {:error, :missing_github_token} = perform(item)

      reloaded = Ash.get!(BacklogItem, item.id, authorize?: false)
      assert reloaded.sync_state == :failed
      assert reloaded.last_sync_error =~ "missing_github_token"
    end
  end

  defp activity_list(item) do
    {:ok, rows} = BacklogActivity.for_item(item.id, authorize?: false)
    rows
  end

  describe "Jira push" do
    test "create stamps the issue key; shipped transitions to Done" do
      stub_jira()
      put_jira_env()
      Factory.create!(:project, %{slug: "demo"})

      item = create_item()
      assert :ok = perform(item)

      created = Ash.get!(BacklogItem, item.id, authorize?: false)
      assert created.external_key == "ENG-7"
      assert created.external_url == "https://acme.atlassian.net/browse/ENG-7"

      {:ok, _} = BacklogItem.ship(created, %{summary: "done"}, authorize?: false)
      shipped = BacklogItem |> Ash.get!(item.id, authorize?: false) |> reload()
      assert :ok = Sync.perform_item(shipped)
      assert Application.get_env(:ops_center, :test_jira_transitioned) == "ENG-7"
    end

    # B-28: Jira Cloud rejects a create without fields.issuetype
    # ("Specify an issue type"); the stub enforces that like the real API.
    test "create sends issuetype Task by default" do
      stub_jira()
      put_jira_env()
      Factory.create!(:project, %{slug: "demo"})

      item = create_item()
      assert :ok = perform(item)

      assert Application.get_env(:ops_center, :test_jira_issuetype) == %{"name" => "Task"}
      assert Ash.get!(BacklogItem, item.id, authorize?: false).external_key == "ENG-7"
    end

    test "create sends the configured issue type" do
      stub_jira()
      put_jira_env()
      Application.put_env(:ops_center, :ticketing_jira_issue_type, "Bug")
      Factory.create!(:project, %{slug: "demo"})

      item = create_item()
      assert :ok = perform(item)

      assert Application.get_env(:ops_center, :test_jira_issuetype) == %{"name" => "Bug"}
    end

    test "ADF conversion round-trips paragraphs" do
      adf = Jira.text_to_adf("First para\n\nSecond para")
      assert length(adf["content"]) == 2
      assert Jira.adf_to_text(adf) == "First para\n\nSecond para"
    end
  end

  # B-48: the Jira editor rewrites the footer paragraph we sent.
  describe "footer after a description edited in the Jira UI" do
    defp para(nodes), do: %{"type" => "paragraph", "content" => nodes}
    defp text(t), do: %{"type" => "text", "text" => t}

    test "a hardBreak between rule and footer line comes back as a line break" do
      adf = %{
        "type" => "doc",
        "version" => 1,
        "content" => [
          para([text("The widget breaks.")]),
          para([text("---"), %{"type" => "hardBreak"}, text("OpsCenter B-7")])
        ]
      }

      assert Jira.adf_to_text(adf) == "The widget breaks.\n\n---\nOpsCenter B-7"
      assert Footer.strip(Jira.adf_to_text(adf)) == "The widget breaks."
    end

    test "a divider (rule node) with the footer line in its own paragraph" do
      adf = %{
        "type" => "doc",
        "version" => 1,
        "content" => [
          para([text("The widget breaks.")]),
          %{"type" => "rule"},
          para([text("OpsCenter B-7")])
        ]
      }

      assert Footer.strip(Jira.adf_to_text(adf)) == "The widget breaks."
    end

    test "longer rule, NBSP, blank lines and CRLF are all stripped" do
      for footer <- [
            "\n\n-----\nOpsCenter B-7",
            "\n\n---\u00A0\nOpsCenter B-7",
            "\n\n --- \n\nOpsCenter B-7\n",
            "\r\n\r\n---\r\nOpsCenter B-7\r\n",
            "\n\n---\n\n\nOpsCenter B-7 · superseded by B-9"
          ] do
        assert Footer.strip("Body" <> footer) == "Body", "not stripped: #{inspect(footer)}"
      end
    end

    test "a footer that is not at the end, or a rule without the footer, stays" do
      kept = "Body\n\n---\nOpsCenter B-7\n\nMore text after it."
      assert Footer.strip(kept) == kept

      rule_only = "Body\n\n-----\nnot a footer"
      assert Footer.strip(rule_only) == rule_only
    end
  end

  defp stub_jira do
    Req.Test.stub(@jira_stub, fn conn ->
      path = conn.request_path

      cond do
        conn.method == "POST" and path == "/rest/api/3/issue" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          issuetype = get_in(Jason.decode!(body), ["fields", "issuetype"])
          Application.put_env(:ops_center, :test_jira_issuetype, issuetype)

          if is_map(issuetype) and issuetype != %{} do
            Req.Test.json(conn, %{
              "id" => "10001",
              "key" => "ENG-7",
              "self" => "https://acme.atlassian.net/rest/api/3/issue/10001"
            })
          else
            conn
            |> Plug.Conn.put_status(400)
            |> Req.Test.json(%{
              "errorMessages" => [],
              "errors" => %{"issuetype" => "Specify an issue type"}
            })
          end

        conn.method == "GET" and String.ends_with?(path, "/transitions") ->
          Req.Test.json(conn, %{
            "transitions" => [
              %{"id" => "31", "name" => "Done", "to" => %{"name" => "Done"}},
              %{"id" => "21", "name" => "Closed", "to" => %{"name" => "Closed"}}
            ]
          })

        conn.method == "POST" and String.ends_with?(path, "/transitions") ->
          key = path |> String.split("/") |> Enum.at(5)
          Application.put_env(:ops_center, :test_jira_transitioned, key)
          conn |> Plug.Conn.put_status(204) |> Req.Test.json(%{})

        conn.method == "PUT" ->
          conn |> Plug.Conn.put_status(204) |> Req.Test.json(%{})

        conn.method == "POST" and String.ends_with?(path, "/comment") ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          text = body |> Jason.decode!() |> Map.fetch!("body") |> Jira.adf_to_text()
          Application.put_env(:ops_center, :test_last_comment_text, text)
          Req.Test.json(conn, %{"id" => "55"})

        conn.method == "GET" ->
          Req.Test.json(conn, %{
            "fields" => %{
              "summary" => "External title",
              "description" => Jira.text_to_adf("External body"),
              "status" => %{"name" => "In Progress"}
            }
          })

        true ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{})
      end
    end)
  end

  # B-83: Jira shows the account of the API token as the author of every copy,
  # so the copy itself has to say who wrote it and who is asked.
  describe "names in a comment copy" do
    setup do
      Factory.create!(:project, %{slug: "demo"})
      Application.delete_env(:ops_center, :test_last_comment_text)

      %{
        alice: Factory.create!(:admin, %{email: "alice@example.com"}),
        bob: Factory.create!(:admin, %{email: "bob@example.com"})
      }
    end

    defp pushed_item do
      item = create_item()
      assert :ok = perform(item)
      Ash.get!(BacklogItem, item.id, authorize?: false)
    end

    # Pushes the item's only comment and returns the text the tracker got.
    defp copied_text(item) do
      [activity] = Enum.filter(activity_list(item), &(&1.action == :commented))
      assert :ok = perform(item, %{"backlog_activity_id" => activity.id})
      Application.get_env(:ops_center, :test_last_comment_text)
    end

    test "a question in Jira says who asks whom", %{alice: alice, bob: bob} do
      stub_jira()
      put_jira_env()
      item = pushed_item()

      {:ok, _} =
        BacklogItem.comment_from_page(item, %{comment: "All right?", ask_user_id: bob.id}, actor: alice)

      assert copied_text(item) ==
               "#{item.number} via OpsCenter:\n\nalice@example.com asks bob@example.com:\n\nAll right?"
    end

    test "a plain comment in Jira says who it is from", %{alice: alice} do
      stub_jira()
      put_jira_env()
      item = pushed_item()
      {:ok, _} = BacklogItem.comment(item, %{summary: "Deployed."}, actor: alice)

      assert copied_text(item) ==
               "#{item.number} via OpsCenter:\n\nFrom alice@example.com:\n\nDeployed."
    end

    test "a question to an account that is gone still says who it is from", %{alice: alice} do
      stub_jira()
      put_jira_env()
      item = pushed_item()

      {:ok, _} =
        BacklogActivity.create(
          %{
            backlog_item_id: item.id,
            actor_id: alice.id,
            action: :commented,
            summary: "All right?",
            metadata: %{"via" => "page", "asked_user_id" => Ash.UUID.generate()}
          },
          authorize?: false
        )

      assert copied_text(item) =~ "\n\nFrom alice@example.com:\n\nAll right?"
    end

    test "a comment without a known writer is copied as it is" do
      stub_jira()
      put_jira_env()
      item = pushed_item()
      {:ok, _} = BacklogItem.comment(item, %{summary: "Imported."}, authorize?: false)

      assert copied_text(item) == "#{item.number} via OpsCenter:\n\nImported."
    end

    test "a GitHub copy carries no address, because the issue can be public", %{
      alice: alice,
      bob: bob
    } do
      Application.put_env(:ops_center, :ticket_provider, :github)
      Application.put_env(:ops_center, :ticketing_github_token, "test-token")
      Application.put_env(:ops_center, :ticketing_github_repos, %{"demo" => "acme/widgets"})
      item = pushed_item()

      {:ok, _} =
        BacklogItem.comment_from_page(item, %{comment: "All right?", ask_user_id: bob.id}, actor: alice)

      assert copied_text(item) == "#{item.number} via OpsCenter:\n\nAll right?"
    end
  end

  describe "inbound (webhook/poll) apply" do
    test "title/body/provider_status refresh; internal status untouched" do
      Factory.create!(:project, %{slug: "demo"})
      item = create_item()

      {:ok, _} =
        BacklogItem.apply_ticket_sync(
          item,
          %{ticket_provider: :github, external_key: "acme/widgets#42", sync_state: :synced},
          authorize?: false
        )

      assert :ok =
               Sync.apply_inbound(%{
                 external_key: "acme/widgets#42",
                 title: "Renamed externally",
                 body: "New body",
                 provider_status: "closed"
               })

      reloaded = Ash.get!(BacklogItem, item.id, authorize?: false)
      assert reloaded.title == "Renamed externally"
      assert reloaded.body == "New body"
      assert reloaded.provider_status == "closed"
      # External "closed" must NOT auto-ship the internal ticket.
      assert reloaded.status == :open
    end

    # B-32: an inbound refresh carries back the footer the outbound push
    # appended. Writing it into the body and pushing again grew one footer
    # per poll (15 min), and looped non-stop with a webhook.
    test "inbound strips the OpsCenter footer and does not push back out" do
      Factory.create!(:project, %{slug: "demo"})
      item = create_item(%{body: "## What\n\nThe widget breaks."})

      {:ok, item} =
        BacklogItem.apply_ticket_sync(
          item,
          %{ticket_provider: :jira, external_key: "ENG-7", sync_state: :synced},
          authorize?: false
        )

      Repo.delete_all(Oban.Job)

      echoed =
        Jira.adf_to_text(Jira.text_to_adf("#{item.body}\n\n---\nOpsCenter #{item.number}\n"))

      assert :ok = Sync.apply_inbound(%{external_key: "ENG-7", title: item.title, body: echoed})

      refute_enqueued(worker: TicketSyncWorker, args: %{backlog_item_id: item.id})
      reloaded = Ash.get!(BacklogItem, item.id, authorize?: false)
      assert reloaded.body == "## What\n\nThe widget breaks."
    end

    test "inbound strips footers that already piled up" do
      Factory.create!(:project, %{slug: "demo"})
      item = create_item(%{body: "Body"})

      {:ok, _} =
        BacklogItem.apply_ticket_sync(
          item,
          %{ticket_provider: :github, external_key: "acme/widgets#42", sync_state: :synced},
          authorize?: false
        )

      piled =
        "Body\n\n---\nOpsCenter #{item.number}\n\n\n---\nOpsCenter #{item.number} · superseded by B-9\n"

      assert :ok = Sync.apply_inbound(%{external_key: "acme/widgets#42", body: piled})
      assert Ash.get!(BacklogItem, item.id, authorize?: false).body == "Body"
    end

    test "a body that merely mentions OpsCenter keeps its text" do
      Factory.create!(:project, %{slug: "demo"})
      item = create_item(%{body: "Body"})

      {:ok, _} =
        BacklogItem.apply_ticket_sync(
          item,
          %{ticket_provider: :jira, external_key: "ENG-8", sync_state: :synced},
          authorize?: false
        )

      text = "See OpsCenter B-12 for context.\n\n---\nnot a footer"
      assert :ok = Sync.apply_inbound(%{external_key: "ENG-8", body: text})
      assert Ash.get!(BacklogItem, item.id, authorize?: false).body == text
    end

    test "unknown external key is ignored" do
      assert :ignore = Sync.apply_inbound(%{external_key: "nope/none#1", title: "x"})
    end

    test "webhook parsers extract keys from both providers" do
      assert {:ok, gh} =
               GitHub.parse_webhook("edited", %{
                 "repository" => %{"full_name" => "acme/widgets"},
                 "issue" => %{"number" => 9, "title" => "T", "body" => "B", "state" => "open"}
               })

      assert gh.external_key == "acme/widgets#9"

      assert {:ok, jira} =
               Jira.parse_webhook("jira:issue_updated", %{
                 "issue" => %{
                   "key" => "ENG-9",
                   "fields" => %{"summary" => "T2", "status" => %{"name" => "Done"}}
                 }
               })

      assert jira.external_key == "ENG-9"
      assert jira.provider_status == "Done"
      assert :ignore == GitHub.parse_webhook("push", %{})
    end
  end
end
