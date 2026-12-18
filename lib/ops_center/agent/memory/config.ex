defmodule OpsCenter.Agent.Memory.Config do
  @moduledoc false

  @embedding_dimensions 1536
  @default_embedding_model "openai/text-embedding-3-small"

  def embedding_dimensions, do: @embedding_dimensions
  def default_embedding_model, do: @default_embedding_model
end
