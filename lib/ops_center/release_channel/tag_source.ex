defmodule OpsCenter.ReleaseChannel.TagSource do
  @moduledoc """
  B-4874: where the release channel looks for tags. Discovery only: it says
  which tags exist and which commit each names. Whether a tag is signed by a
  trusted key is decided by the builder with `git verify-tag`, never from
  anything this returns.

  The default reads GitHub's REST API (the platform repos are public, so no
  token is needed; a stored GitHub token is used when present, for the rate
  limit). Set `config :ops_center, :release_tag_source, Module` to replace it.
  """

  @callback list(owner_repo :: String.t()) ::
              {:ok, %{String.t() => term()}} | {:error, term()}
  @callback peel(owner_repo :: String.t(), tag :: String.t()) ::
              {:ok, %{commit: String.t(), message: String.t() | nil}} | {:error, term()}

  @doc "The configured source."
  def impl, do: Application.get_env(:ops_center, :release_tag_source, __MODULE__.GitHub)

  @doc "`owner/repo` from a project's repo URL (https or ssh form)."
  @spec owner_repo(String.t() | nil) :: String.t() | nil
  def owner_repo(nil), do: nil

  def owner_repo(repo) do
    repo
    |> String.replace(~r/^git@[^:]+:/, "")
    |> String.replace(~r|^https?://github\.com/|, "")
    |> String.replace_suffix(".git", "")
  end

  defmodule GitHub do
    @moduledoc false
    @behaviour OpsCenter.ReleaseChannel.TagSource

    @api "https://api.github.com"

    @impl true
    def list(owner_repo) do
      case get("/repos/#{owner_repo}/git/matching-refs/tags/v") do
        {:ok, refs} when is_list(refs) ->
          {:ok,
           Map.new(refs, fn %{"ref" => "refs/tags/" <> tag, "object" => object} ->
             {tag, object}
           end)}

        {:ok, other} ->
          {:error, {:unexpected_shape, other}}

        error ->
          error
      end
    end

    @impl true
    def peel(owner_repo, tag) do
      with {:ok, %{"object" => object}} <- get("/repos/#{owner_repo}/git/ref/tags/#{tag}") do
        case object do
          %{"type" => "tag", "sha" => sha} ->
            with {:ok, %{"object" => %{"type" => "commit", "sha" => commit}} = body} <-
                   get("/repos/#{owner_repo}/git/tags/#{sha}") do
              {:ok, %{commit: commit, message: body["message"]}}
            end

          %{"type" => "commit", "sha" => commit} ->
            # a lightweight tag: the builder will refuse it as unsigned
            {:ok, %{commit: commit, message: nil}}

          other ->
            {:error, {:unexpected_object, other}}
        end
      end
    end

    defp get(path) do
      opts =
        Keyword.merge(
          [url: @api <> path, headers: headers(), retry: false],
          Application.get_env(:ops_center, :release_tag_req_options, [])
        )

      case Req.get(opts) do
        {:ok, %{status: 200, body: body}} -> {:ok, body}
        {:ok, %{status: status}} -> {:error, {:http, status}}
        {:error, reason} -> {:error, reason}
      end
    end

    defp headers do
      base = [
        {"accept", "application/vnd.github+json"},
        {"user-agent", "opscenter-release-channel"}
      ]

      case token() do
        nil -> base
        token -> [{"authorization", "Bearer #{token}"} | base]
      end
    end

    defp token do
      case OpsCenter.Domain.Secret.get_by_service_and_key("github", "access_token",
             authorize?: false,
             not_found_error?: false
           ) do
        {:ok, %{encrypted_value: enc, is_active: true}} when not is_nil(enc) ->
          OpsCenter.Vault.decrypt!(enc)

        _ ->
          nil
      end
    rescue
      _ -> nil
    end
  end
end
