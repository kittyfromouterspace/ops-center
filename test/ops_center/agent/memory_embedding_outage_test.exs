defmodule OpsCenter.Agent.MemoryEmbeddingOutageTest do
  @moduledoc """
  B-56: an embedding-provider outage (402 insufficient credits, 429, timeout)
  must not take memory search down with it. Recollect 1.0.1 raised a
  MatchError from `Recollect.Search.search/2`, and `OpsCenter.Agent.Memory`
  doesn't rescue; 1.0.3 degrades to keyword search.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.Memory

  defmodule FailingProvider do
    @moduledoc false
    @behaviour Recollect.EmbeddingProvider

    @impl true
    def dimensions(_opts), do: 1536

    @impl true
    def generate(_texts, _opts), do: {:error, {:http, 402, "Insufficient credits"}}

    @impl true
    def embed(_text, _opts), do: {:error, {:http, 402, "Insufficient credits"}}

    @impl true
    def model_id(_opts), do: "failing-test-embedding"
  end

  setup do
    original = Application.get_env(:recollect, :embedding)

    Application.put_env(
      :recollect,
      :embedding,
      Keyword.put(original, :provider, FailingProvider)
    )

    on_exit(fn -> Application.put_env(:recollect, :embedding, original) end)
  end

  test "search returns a context pack instead of raising" do
    assert {:ok, pack} = Memory.search("firecracker instance ids")
    assert is_map(pack)
  end

  test "project search returns a merged context pack instead of raising" do
    OpsCenter.Factory.create!(:project, %{slug: "demo"})

    assert {:ok, pack} = Memory.search_for_project("firecracker instance ids", "demo")
    assert is_map(pack)
  end
end
