defmodule Mix.Tasks.OpsCenter.ProjectQuery.RoCredential do
  @shortdoc "Generate and store a project's read-only query role password"

  @moduledoc """
  B-4852: give `<slug>_ro` its own password.

      mix ops_center.project_query.ro_credential <project_slug>

  Stores a fresh random password as an encrypted Secret and prints the
  `ALTER ROLE` statement once. Run it as the database owner, then the query
  broker uses the new value. In a release:

      bin/ops_center eval 'OpsCenter.Infrastructure.ProjectQuery.generate_ro_credential("<slug>") |> elem(1) |> IO.puts()'

  The printed statement contains the password: run it directly, and do not
  paste it into tickets, chat or logs.
  """
  use Mix.Task

  @requirements ["app.start"]

  @impl true
  def run([slug]) do
    case OpsCenter.Infrastructure.ProjectQuery.generate_ro_credential(slug) do
      {:ok, statement} ->
        Mix.shell().info("Stored. Apply as the database owner:\n\n" <> statement)

      {:error, reason} ->
        Mix.raise("could not store the credential: #{inspect(reason)}")
    end
  end

  def run(_), do: Mix.raise("usage: mix ops_center.project_query.ro_credential <project_slug>")
end
