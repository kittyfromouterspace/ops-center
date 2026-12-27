defmodule OpsCenterWeb.Can do
  @moduledoc """
  B-5398: one answer to "may this user see or do this?", for the sidebar, the
  page guards and the templates alike, so a link never leads to a page that
  sends the user away and a button never shows for an action that is refused.

  Abilities, over `OpsCenter.Access` (B-4846):

    * `:admin`: a platform admin. Admin-only pages and actions.
    * `:fleet`: a fleet operator (an admin, or a `:user` when the install sets
      `USER_ROLE_SCOPE=fleet`). Infrastructure pages.
    * `:staff`: anyone but a mission user. Pages that filter their rows to
      the user's missions (Deployments, Logs).

  Hiding is not the guard: event handlers and Ash policies still check.
  """

  alias OpsCenter.Access

  @type ability :: :admin | :fleet | :staff

  @spec can?(term(), ability()) :: boolean()
  def can?(user, :admin), do: Access.admin?(user)
  def can?(user, :fleet), do: Access.fleet_operator?(user)

  def can?(%{platform_role: role}, :staff) when role in [:admin, :user], do: true
  def can?(_user, :staff), do: false
end
