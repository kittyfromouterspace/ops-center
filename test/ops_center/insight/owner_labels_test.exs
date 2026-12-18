defmodule OpsCenter.Insight.OwnerLabelsTest do
  @moduledoc """
  B-2620: the owner labels situations live (Mission Control, phone), and
  sage's shadow verdicts are compared against those labels.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Factory
  alias OpsCenter.Insight.CorrelateJob
  alias OpsCenter.Insight.DispositionAgreement
  alias OpsCenter.Insight.Dispositions
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Situation
  alias OpsCenter.Insight.SituationDisposition

  setup do
    graph = EntityGraph.build([{"blog", "server4"}])

    for {scope, slug} <- [
          {"blog/bandit@1.13.1", "blog"},
          {"ops_center/bandit@1.13.1", "ops_center"}
        ] do
      Alert.upsert_for_service!(
        %{
          service_name: scope,
          alert_type: :dep_vulnerable,
          severity: :warning,
          status: :active,
          message: "#{scope} has GHSA-M",
          metadata: %{"ghsa_id" => "GHSA-M", "project_slug" => slug}
        },
        authorize?: false
      )
    end

    {:ok, _} = CorrelateJob.run(graph: graph)

    %{
      situation: Situation.by_key!("same_advisory:advisory:GHSA-M", authorize?: false),
      graph: graph
    }
  end

  defp mission_user do
    :user
    |> Factory.create!()
    |> Ash.Changeset.for_update(:set_role, %{platform_role: :mission_user}, authorize?: false)
    |> Ash.update!()
  end

  describe "record_owner/5" do
    test "a live verdict cites the situation's own members and moves the status", %{
      situation: s,
      graph: g
    } do
      admin = Factory.create!(:admin)

      assert {:ok, %{mode: :live, verdict: :noise, status: :dismissed, disposition: "noise"}} =
               Dispositions.record_owner(s.id, "noise", "  known pin  ", admin, graph: g)

      [row] = SituationDisposition.for_situation!(s.id, authorize?: false)
      assert row.mode == :live
      assert row.note == "known pin"
      assert length(row.cited_signal_ids) == 2
      assert row.root_entity == "advisory:GHSA-M"
    end

    test "true_positive keeps the situation open as investigating", %{situation: s, graph: g} do
      assert {:ok, %{status: :investigating}} =
               Dispositions.record_owner(s.id, :true_positive, nil, Factory.create!(:admin), graph: g)
    end

    test "only an admin may label; an unknown verdict is refused", %{situation: s, graph: g} do
      assert {:error, _} = Dispositions.record_owner(s.id, "noise", nil, mission_user(), graph: g)

      assert {:error, _} =
               Dispositions.record_owner(s.id, "bogus", nil, Factory.create!(:admin), graph: g)

      assert SituationDisposition.for_situation!(s.id, authorize?: false) == []
    end
  end

  describe "Mission Control label flow" do
    test "the owner labels from the row; the label is recorded and the situation leaves the list",
         %{
           conn: conn,
           situation: s
         } do
      # Top situations lists P1-P3; the advisory fixture scores P4.
      OpsCenter.Repo.query!("UPDATE situations SET band = 'P2', score = 40 WHERE id = $1", [
        Ecto.UUID.dump!(s.id)
      ])

      admin = Factory.create!(:admin)
      {:ok, view, html} = conn |> log_in_user(admin) |> live(~p"/")
      assert html =~ ~s(id="label-#{s.id}")

      html =
        view
        |> form("#label-#{s.id}", %{"situation_id" => s.id, "note" => "upstream pin"})
        |> render_submit(%{"verdict" => "known"})

      assert html =~ "Labelled known"
      assert Ash.get!(Situation, s.id, authorize?: false).status == :dismissed
      refute html =~ ~s(id="label-#{s.id}")
    end
  end

  describe "phone API" do
    defp api_conn(conn, user) do
      key = ApiKey.create!(user.id, %{label: "label-test"}, authorize?: false)

      put_req_header(
        conn,
        "authorization",
        "Bearer #{Ash.Resource.get_metadata(key, :plaintext_api_key)}"
      )
    end

    test "admin labels; a mission user is 403; an unknown situation is 404", %{
      conn: conn,
      situation: s
    } do
      admin = Factory.create!(:admin)

      body =
        conn
        |> api_conn(admin)
        |> post("/api/v1/situations/#{s.id}/label", %{
          "verdict" => "true_positive",
          "note" => "real"
        })
        |> json_response(200)

      assert body["status"] == "investigating"
      assert body["disposition"] == "true_positive"

      assert build_conn()
             |> api_conn(mission_user())
             |> post("/api/v1/situations/#{s.id}/label", %{"verdict" => "noise"})
             |> json_response(403)

      assert build_conn()
             |> api_conn(admin)
             |> post("/api/v1/situations/#{Ecto.UUID.generate()}/label", %{"verdict" => "noise"})
             |> json_response(404)
    end
  end

  describe "agreement" do
    defp row(sid, mode, verdict, at, note \\ nil),
      do: %{
        situation_id: sid,
        situation_key: "k-#{sid}",
        mode: mode,
        verdict: verdict,
        note: note,
        recorded_by: to_string(mode),
        inserted_at: at
      }

    test "compare/2: latest of each mode per situation, totals per rule and per owner verdict" do
      t = fn m -> DateTime.shift(~U[2026-11-08 12:00:00Z], minute: m) end

      rows =
        Enum.sort_by(
          [
            # s1: sage changed its mind; the LATEST shadow (noise) agrees with the owner
            row("s1", :shadow, :true_positive, t.(1)),
            row("s1", :shadow, :noise, t.(2)),
            row("s1", :live, :noise, t.(3)),
            # s2: disagree
            row("s2", :shadow, :noise, t.(1), "looks like flapping"),
            row("s2", :live, :true_positive, t.(4), "it was real"),
            # s3: shadow only; s4: owner only
            row("s3", :shadow, :known, t.(1)),
            row("s4", :live, :duplicate, t.(1))
          ],
          & &1.inserted_at,
          {:desc, DateTime}
        )

      r =
        DispositionAgreement.compare(rows, %{
          "s1" => %{rule: "single", title: "one", key: "k1"},
          "s2" => %{rule: "host_fanout", title: "two", key: "k2"}
        })

      assert %{pairs: 2, agree: 1, rate: 0.5, owner_labels: 3, shadow_only: 1} = r

      assert r.by_rule == %{
               "single" => %{pairs: 1, agree: 1, rate: 1.0},
               "host_fanout" => %{pairs: 1, agree: 0, rate: 0.0}
             }

      assert r.by_verdict["true_positive"] == %{pairs: 1, agree: 0, sage_said: %{"noise" => 1}}

      assert [
               %{
                 situation_id: "s2",
                 title: "two",
                 shadow: %{note: "looks like flapping"},
                 live: %{note: "it was real"}
               }
             ] =
               r.disagreements
    end

    test "the MCP action reads the real rows", %{situation: s, graph: g} do
      {:ok, _} =
        Dispositions.record(
          %{
            situation_id: s.id,
            verdict: :noise,
            root_entity: "advisory:GHSA-M",
            cited_signal_ids: [
              (s.id
               |> OpsCenter.Insight.Queries.get_situation(graph: g)
               |> elem(1)
               |> Map.fetch!(:members)
               |> hd()).id
            ]
          },
          %{email: "sage@agent"},
          graph: g
        )

      {:ok, _} =
        Dispositions.record_owner(s.id, :true_positive, "real", Factory.create!(:admin), graph: g)

      {:ok, r} =
        SituationDisposition
        |> Ash.ActionInput.for_action(:disposition_agreement, %{days: 14})
        |> Ash.run_action(actor: Factory.create!(:admin))

      assert %{pairs: 1, agree: 0, disagreements: [%{rule: "same_advisory"}]} = r
    end
  end
end
