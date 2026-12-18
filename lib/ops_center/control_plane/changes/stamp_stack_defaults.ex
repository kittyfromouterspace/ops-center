defmodule OpsCenter.ControlPlane.Changes.StampStackDefaults do
  @moduledoc """
  Fill stack-canonical port defaults at project creation (B-4732).

  The `port` attribute defaults to 4000 (the Phoenix convention, and
  the right default for every pre-profile project). Frameworks with a
  different canonical port get it stamped when the caller left the
  default untouched — an explicitly given port always wins:

      :nextjs     → 3000 (next start)
      :flask      → 8000 (gunicorn convention)
      :laravel    → 8080 (guest nginx/frankenphp listener)
      :php_plain  → 8080
      :static     → 8080 (guest static server)

  `:phoenix`/`:otp`/`:custom` keep 4000 / the caller's value.
  """

  use Ash.Resource.Change

  @profile_ports %{
    nextjs: 3000,
    flask: 8000,
    laravel: 8080,
    php_plain: 8080,
    static: 8080
  }

  @impl true
  def change(changeset, _opts, _context) do
    stack = Ash.Changeset.get_attribute(changeset, :stack) || :phoenix
    port = Ash.Changeset.get_attribute(changeset, :port)

    if port in [nil, 4000] do
      case @profile_ports[stack] do
        nil -> changeset
        profile_port -> Ash.Changeset.force_change_attribute(changeset, :port, profile_port)
      end
    else
      changeset
    end
  end
end
