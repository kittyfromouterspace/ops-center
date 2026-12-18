defmodule OpsCenter.Support.RecollectNoopEmbeddingProvider do
  @moduledoc false
  @behaviour Recollect.EmbeddingProvider

  alias OpsCenter.Agent.Memory.Config

  @impl true
  def dimensions(_opts), do: Config.embedding_dimensions()

  @impl true
  def generate(_texts, _opts), do: {:error, :embedding_skipped}

  @impl true
  def embed(_text, _opts), do: {:error, :embedding_skipped}

  @impl true
  def model_id(_opts), do: "ops-center-test-noop-embedding"
end
