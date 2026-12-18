defmodule OpsCenter.Support.RecollectEmbeddingProvider do
  @moduledoc false
  @behaviour Recollect.EmbeddingProvider

  alias OpsCenter.Agent.Memory.Config

  @impl true
  def dimensions(_opts), do: Config.embedding_dimensions()

  @impl true
  def generate(texts, _opts) when is_list(texts) do
    {:ok, Enum.map(texts, &embedding/1)}
  end

  @impl true
  def embed(text, _opts) when is_binary(text) do
    {:ok, embedding(text)}
  end

  @impl true
  def model_id(_opts), do: "ops-center-test-embedding-1536"

  defp embedding(text) do
    seed = :erlang.phash2(text, 10_000)

    for index <- 1..Config.embedding_dimensions() do
      :erlang.phash2({seed, index}, 10_000) / 10_000 * 2.0 - 1.0
    end
  end
end
