defmodule OpsCenter.Domain.ActiveBuildsTest do
  @moduledoc """
  B-803: `active_builds` returned every `failed` row ever recorded, because the
  2-hour bound applied only to the other side of an OR. Measured on prod
  2026-07-29: 70 failed rows back to April, nothing prunes `build_queue`.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.FleetStatus
  alias OpsCenter.Repo

  defp run(args \\ %{}) do
    FleetStatus
    |> Ash.ActionInput.for_action(:active_builds, args, authorize?: false)
    |> Ash.run_action()
  end

  defp queue!(project, status, opts) do
    Repo.query!(
      """
      INSERT INTO build_queue (id, project_id, source_ref, status, error_message, inserted_at, updated_at)
      VALUES (gen_random_uuid(), $1, $2, $3, $4, now() - ($5 || ' seconds')::interval, now())
      """,
      [
        Ecto.UUID.dump!(project.id),
        Keyword.get(opts, :ref, "aaaaaaaaaaaa"),
        status,
        Keyword.get(opts, :error),
        to_string(Keyword.fetch!(opts, :age_seconds))
      ]
    )
  end

  setup do
    %{project: OpsCenter.Factory.create!(:project, %{slug: "ops_center"})}
  end

  describe "the time bound" do
    test "an old failure is NOT returned by default", %{project: project} do
      queue!(project, "failed", age_seconds: 60 * 60 * 24 * 90, error: "ancient compile error")

      assert {:ok, rows} = run()
      assert rows == []
    end

    test "a recent failure IS returned", %{project: project} do
      queue!(project, "failed", age_seconds: 600, error: "todays compile error")

      assert {:ok, [row]} = run()
      assert row["status"] == "failed"
      assert row["error"] == "todays compile error"
    end

    test "since widens the window deliberately", %{project: project} do
      queue!(project, "failed", age_seconds: 60 * 60 * 24 * 3, error: "three days ago")

      assert {:ok, []} = run()
      assert {:ok, [row]} = run(%{since: "7d"})
      assert row["error"] == "three days ago"
    end

    test "an in-flight build is returned regardless of age — a stuck build must stay visible", %{
      project: project
    } do
      queue!(project, "building", age_seconds: 60 * 60 * 24 * 30)

      assert {:ok, [row]} = run()
      assert row["status"] == "building"
    end

    test "old failures can no longer consume the row budget", %{project: project} do
      for i <- 1..40 do
        queue!(project, "failed", age_seconds: 60 * 60 * 24 * (30 + i), error: "old #{i}")
      end

      queue!(project, "building", age_seconds: 30, ref: "bbbbbbbbbbbb")

      assert {:ok, rows} = run()
      assert Enum.map(rows, & &1["source_ref"]) == ["bbbbbbbbbbbb"]
    end
  end

  describe "error truncation" do
    test "a long error is clipped and says how much was dropped", %{project: project} do
      queue!(project, "failed", age_seconds: 60, error: String.duplicate("x", 1000))

      assert {:ok, [row]} = run()
      assert String.length(row["error"]) == 400
      assert row["error_truncated_bytes"] == 600
    end

    test "a short error is untouched and reports nothing dropped", %{project: project} do
      queue!(project, "failed", age_seconds: 60, error: "short")

      assert {:ok, [row]} = run()
      assert row["error"] == "short"
      assert row["error_truncated_bytes"] == 0
    end

    test "a build with no error reports nothing dropped", %{project: project} do
      queue!(project, "done", age_seconds: 60)

      assert {:ok, [row]} = run()
      assert row["error_truncated_bytes"] == 0
    end
  end

  describe "since parsing" do
    test "accepts m/h/d/w", %{project: project} do
      queue!(project, "failed", age_seconds: 60 * 60 * 5, error: "five hours ago")

      assert {:ok, []} = run(%{since: "30m"})
      assert {:ok, [_]} = run(%{since: "6h"})
      assert {:ok, [_]} = run(%{since: "1d"})
      assert {:ok, [_]} = run(%{since: "2w"})
    end

    test "a nonsense window is a legible error, not a silent default" do
      # Silently falling back would be the same class of bug as the one being
      # fixed: a bounded answer that looks like a complete one.
      assert {:error, error} = run(%{since: "yesterday"})
      assert Exception.message(error) =~ "could not parse since"
    end
  end
end
