defmodule OpsCenter.Domain.AutoMembership do
  @moduledoc """
  Automatically adds users from the configured auto-join domain to all
  projects as members (B-4729 scrub: the domain is per-install config,
  `config :ops_center, :auto_join_domain, ".example.org"` — unset means
  the feature is OFF, which is the correct default for a fresh install;
  no organisation's domain is baked in).

  Called from two places:
  - When an auto-join user is approved/invited → joins all existing projects
  - When a new project is created → all active auto-join users join it
  """

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectMembership

  @doc """
  Add a user to all existing projects if their email matches the auto-join domain.
  """
  def join_all_projects(user) do
    if auto_join_user?(user) do
      projects = Ash.read!(Project, authorize?: false)
      existing = existing_project_ids(user)

      for project <- projects, project.id not in existing do
        ProjectMembership.add_member!(
          %{project_id: project.id, user_id: user.id, role: :member},
          authorize?: false
        )
      end
    end

    :ok
  end

  @doc """
  Add all active auto-join users to a newly created project.
  Skips users who are already members (e.g. the creator).
  """
  def add_auto_join_users(project) do
    users = auto_join_users()
    existing = existing_user_ids(project)

    for user <- users, user.id not in existing do
      ProjectMembership.add_member!(
        %{project_id: project.id, user_id: user.id, role: :member},
        authorize?: false
      )
    end

    :ok
  end

  defp auto_join_user?(%{email: email}) do
    email_str = to_string(email)

    case Application.get_env(:ops_center, :auto_join_domain) do
      domain when is_binary(domain) and domain != "" ->
        bare = String.trim_leading(domain, ".")

        String.ends_with?(email_str, domain) or
          String.ends_with?(email_str, "@" <> bare)

      _ ->
        false
    end
  end

  defp auto_join_user?(_), do: false

  defp auto_join_users do
    OpsCenter.Accounts.User
    |> Ash.read!(authorize?: false)
    |> Enum.filter(fn user ->
      user.status == :active and auto_join_user?(user)
    end)
  end

  defp existing_project_ids(user) do
    ProjectMembership
    |> Ash.read!(authorize?: false)
    |> Enum.filter(&(&1.user_id == user.id))
    |> MapSet.new(& &1.project_id)
  end

  defp existing_user_ids(project) do
    ProjectMembership
    |> Ash.read!(authorize?: false)
    |> Enum.filter(&(&1.project_id == project.id))
    |> MapSet.new(& &1.user_id)
  end
end
