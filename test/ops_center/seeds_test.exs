defmodule OpsCenter.SeedsTest do
  @moduledoc """
  B-5396: on a blank install the seed script printed "already exists,
  skipping" and created nothing, because a lookup that finds nothing returns
  `{:ok, nil}`.
  """
  use OpsCenter.DataCase, async: false

  import ExUnit.CaptureIO

  alias OpsCenter.Domain.Project

  @seeds Path.expand("../../priv/repo/seeds.exs", __DIR__)

  defp demo, do: Project.by_slug("demo", authorize?: false, not_found_error?: false)

  test "creates the Demo mission when there is none, and skips it the second time" do
    assert {:ok, nil} = demo()

    assert capture_io(fn -> Code.eval_file(@seeds) end) =~ "Created project demo"
    assert {:ok, %Project{slug: "demo", name: "Demo"}} = demo()

    assert capture_io(fn -> Code.eval_file(@seeds) end) =~ "already exists"
    assert [_one] = Enum.filter(Ash.read!(Project, authorize?: false), &(&1.slug == "demo"))
  end
end
