defmodule Mix.Tasks.OpsCenter.Planning.IssueKey do
  @shortdoc "Issue a collaborator a planning-store API key (B-292)."

  @moduledoc """
  Operator tool to onboard an external collaborator onto the planning store:
  find-or-create their User, set the platform role, and mint an API key. Prints
  the plaintext key (shown once) plus the one-liner they run to set up.

      mix ops_center.planning.issue_key alice@example.com
      mix ops_center.planning.issue_key bob@example.com --role admin --label "Bob laptop"

  Role defaults to `user` (read-only over MCP). Use `--role admin` for write
  access. Hand the printed key to the collaborator over a secure channel; it is
  not recoverable afterwards (only its hash is stored).
  """

  use Mix.Task

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Accounts.User

  require Ash.Query

  @impl Mix.Task
  def run(argv) do
    {opts, args, _} = OptionParser.parse(argv, strict: [role: :string, label: :string])
    Mix.Task.run("app.start")

    email = List.first(args)

    if !email do
      Mix.shell().error("usage: mix ops_center.planning.issue_key <email> [--role user|admin] [--label ...]")

      exit({:shutdown, 1})
    end

    role = parse_role(Keyword.get(opts, :role, "user"))
    label = Keyword.get(opts, :label, "planning-store")

    user = upsert_user(email, role)
    key = mint_key(user, label)

    Mix.shell().info("""

    Issued #{role} planning-store key for #{email}:

        #{key}

    Give them this (secure channel — shown once):
      1. The key above.
      2. Run, from any repo with the bundle:  tools/ops-planning/setup.sh
         (or:  OPS_API_KEY=#{key} ./setup.sh)
      3. Restart Claude Code.
    """)
  end

  defp parse_role("admin"), do: :admin
  defp parse_role("user"), do: :user
  defp parse_role("mission_user"), do: :mission_user

  defp parse_role(other) do
    Mix.shell().error("invalid --role #{inspect(other)} (use user|admin|mission_user)")
    exit({:shutdown, 1})
  end

  defp upsert_user(email, role) do
    case find_user(email) do
      nil ->
        # Collaborators authenticate by API key, not password — register with a
        # random one (mirrors the test factory), activate, then set the role.
        pw = Base.url_encode64(:crypto.strong_rand_bytes(24))

        User
        |> Ash.Changeset.for_create(
          :register_with_password,
          %{email: email, password: pw, password_confirmation: pw},
          authorize?: false
        )
        |> Ash.create!()
        |> approve()
        |> set_role(role)

      user ->
        set_role(user, role)
    end
  end

  defp find_user(email) do
    User
    |> Ash.Query.filter(email == ^email)
    |> Ash.read_one!(authorize?: false)
  end

  defp approve(user) do
    user
    |> Ash.Changeset.for_update(:approve_user, %{}, authorize?: false)
    |> Ash.update!()
  end

  defp set_role(user, role) do
    user
    |> Ash.Changeset.for_update(:set_role, %{platform_role: role}, authorize?: false)
    |> Ash.update!()
  end

  defp mint_key(user, label) do
    {:ok, key} = ApiKey.create(user.id, %{label: label}, authorize?: false)
    key.__metadata__.plaintext_api_key
  end
end
