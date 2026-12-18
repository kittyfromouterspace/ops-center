defmodule OpsCenter.Planning.Seed do
  @moduledoc """
  Prod-runnable backfill for planning documents (B-295 deploy path).

  The mix importer reads markdown from disk — but a prod OTP release has
  neither `mix` nor the repo files. So this module **compile-bakes** the
  `DocAllowlist` document corpus into the release (the `DocumentSync`
  pattern: `@external_resource` + `File.read!` at build time, where the
  build VM has the checkout). At runtime it upserts `Document` rows — no
  filesystem, no mix.

  Backlog tickets are NOT seeded from markdown: the DB-backed backlog
  (B-287) superseded the file tier, and the markdown import/export
  subsystem was deleted in B-4728. Tickets are filed over MCP/UI only.

  Trigger it in prod via the leader:

      bin/ops_center rpc 'OpsCenter.Planning.Seed.seed_docs() |> inspect() |> IO.puts()'

  or by enqueuing `OpsCenter.Planning.SeedWorker` (e.g. the admin
  "Backfill" button on /backlog). Idempotent (upsert on path); each upsert
  enqueues the live memory sync (B-295), so this also backfills
  `ops-center-docs`.
  """

  alias OpsCenter.Agent.Memory.DocAllowlist
  alias OpsCenter.Planning.Document

  require Logger

  @repo_root File.cwd!()

  # --- compile-baked content (built on the build VM, shipped in the release) ---

  @doc_paths DocAllowlist.patterns()
             |> Enum.flat_map(&Path.wildcard(Path.join(@repo_root, &1)))
             |> Enum.map(&Path.relative_to(&1, @repo_root))
             |> Enum.filter(&DocAllowlist.allowed?/1)
             |> Enum.uniq()
             |> Enum.sort()

  for path <- @doc_paths, do: @external_resource(Path.join(@repo_root, path))

  @baked_docs Map.new(@doc_paths, fn rel -> {rel, File.read!(Path.join(@repo_root, rel))} end)

  @doc "Seed documents. Returns a summary map."
  def seed_all do
    %{documents: seed_docs()}
  end

  @doc "Upsert every baked document into `Planning.Document`. Idempotent."
  def seed_docs do
    {ok, failed} =
      @baked_docs
      |> Enum.map(fn {path, contents} ->
        Document.upsert(
          path,
          %{
            path: path,
            category: DocAllowlist.category(path),
            title: doc_title(contents, path),
            body: contents,
            repo: "ops_center"
          },
          authorize?: false
        )
      end)
      |> Enum.split_with(&match?({:ok, _}, &1))

    summary = %{seeded: length(ok), failed: length(failed)}
    Logger.info("Planning.Seed docs: #{inspect(summary)}")
    summary
  end

  @doc "Repo-relative document paths baked into this release (for inspection/tests)."
  def baked_doc_paths, do: Map.keys(@baked_docs)

  @doc false
  def doc_title(body, path) do
    case Regex.run(~r/^#\s+(.+)$/m, body) do
      [_, heading] -> String.trim(heading)
      _ -> Path.basename(path, ".md")
    end
  end
end
