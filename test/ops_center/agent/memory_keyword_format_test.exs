defmodule OpsCenter.Agent.MemoryKeywordFormatTest do
  @moduledoc """
  B-59: keyword-fallback results must format. Recollect 1.0.3 returned the
  Postgres keyword score as a `Decimal`, and `ContextFormatter.format/1`
  raised `ArithmeticError` on it, so every keyword-only search (no or failing
  embedding provider) crashed `search_memory`. 1.0.4 returns a float.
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

  test "a keyword-only search result formats instead of raising" do
    content = "Firecracker instance ids are written to the zebrafinch ledger"
    assert {:ok, _} = Memory.remember(content)

    assert {:ok, pack} = Memory.search("zebrafinch ledger")
    formatted = Memory.format_context(pack)

    assert is_binary(formatted)
    assert formatted =~ "zebrafinch"
  end
end
