defmodule OpsCenterWeb.FirstRun do
  @moduledoc """
  What a new installation still needs, and where each step is done (B-5395).

    * `steps/1` reads what exists (a server, a mission, a GitHub connection,
      the user's two-step sign-in) and returns the checklist as data.
    * `checklist/1` renders it.
    * `doc_url/1` links to the setup guides in the public repository.

  The words are drafts for the owner's review, like any user-facing text.
  """
  use Phoenix.Component

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Server
  alias OpsCenter.Infrastructure.GitHubProvisioner

  require Ash.Query

  @docs "https://github.com/kittyfromouterspace/ops-center/blob/main/docs/"

  @type step :: %{
          id: atom(),
          title: String.t(),
          detail: String.t(),
          done?: boolean(),
          href: String.t(),
          link: String.t()
        }

  @doc "The address of a setup guide."
  @spec doc_url(:servers | :missions | :github) :: String.t()
  def doc_url(:servers), do: @docs <> "infrastructure.md#servers"
  def doc_url(:missions), do: @docs <> "profiles.md"
  def doc_url(:github), do: @docs <> "github-app.md"

  @doc """
  The checklist for `user`, in the order the steps are best done: two-step
  sign-in comes first because adding a mission asks for a code.
  """
  @spec steps(map()) :: [step()]
  def steps(user) do
    [
      %{
        id: :two_factor,
        title: "Turn on two-step sign-in",
        detail: "Adding a mission and changing secrets, users or API keys ask for a code from your authenticator app.",
        done?: Map.get(user, :totp_enabled) == true,
        href: "/security?tab=security",
        link: "Set it up on Account"
      },
      %{
        id: :server,
        title: "Add a server",
        detail:
          "A server runs the host agent and your missions' VMs. Set one up with the host setup guide; it then shows on Servers.",
        done?: any?(Server),
        href: doc_url(:servers),
        link: "Open the host setup guide"
      },
      %{
        id: :github,
        title: "Connect GitHub",
        detail:
          "OpsCenter then adds a deploy key and a push webhook to a mission's repository, so a push starts a build.",
        done?: github_connected?(),
        href: "/settings",
        link: "Connect it on System settings"
      },
      %{
        id: :mission,
        title: "Add a mission",
        detail: "A mission is one application: its repository, its stack and the servers it runs on.",
        done?: any?(Ash.Query.filter(Project, system == false)),
        href: "/missions?new=1",
        link: "Add a mission"
      }
    ]
  end

  @doc "True while the installation has no server or no mission."
  @spec first_run?([step()]) :: boolean()
  def first_run?(steps), do: Enum.any?(steps, &(&1.id in [:server, :mission] and not &1.done?))

  # authz: existence only (a yes or no), never a row; the checklist is shown
  # to admins.
  defp any?(query) do
    case Ash.exists(query, authorize?: false) do
      {:ok, exists?} -> exists?
      _ -> false
    end
  end

  defp github_connected? do
    GitHubProvisioner.github_connected?()
  rescue
    _ -> false
  end

  # ── Checklist ─────────────────────────────────────────────────────────

  attr :steps, :list, required: true
  attr :id, :string, default: "first-run"

  def checklist(assigns) do
    assigns = assign(assigns, :done, Enum.count(assigns.steps, & &1.done?))

    ~H"""
    <section id={@id} class="cyber-card p-5" aria-labelledby={"#{@id}-title"}>
      <h2 id={"#{@id}-title"} class="text-base font-bold tracking-wider text-primary">
        Getting started
      </h2>
      <p class="text-sm text-base-content/70 mt-1">
        A new installation needs these steps before a mission can run. {@done} of {length(@steps)} done.
      </p>

      <ol class="mt-4 space-y-3">
        <li
          :for={{step, i} <- Enum.with_index(@steps, 1)}
          id={"#{@id}-#{step.id}"}
          data-done={to_string(step.done?)}
          class="flex gap-3 items-start"
        >
          <span
            class={[
              "mt-0.5 size-6 shrink-0 rounded-full border flex items-center justify-center text-xs font-mono",
              if(step.done?,
                do: "border-success/60 text-success",
                else: "border-primary/40 text-primary/80"
              )
            ]}
            aria-hidden="true"
          >
            <span :if={step.done?} class="hero-check-micro size-4" />
            <span :if={!step.done?}>{i}</span>
          </span>
          <div class="min-w-0">
            <p class="text-sm font-semibold">
              {step.title}
              <span :if={step.done?} class="badge badge-success badge-outline badge-sm ml-2">
                Done
              </span>
            </p>
            <p class="text-sm text-base-content/70">{step.detail}</p>
            <.step_link :if={!step.done?} step={step} />
          </div>
        </li>
      </ol>
    </section>
    """
  end

  attr :step, :map, required: true

  defp step_link(%{step: %{href: "https://" <> _}} = assigns) do
    ~H"""
    <a href={@step.href} target="_blank" rel="noopener" class="link link-primary text-sm">
      {@step.link}
    </a>
    """
  end

  defp step_link(assigns) do
    ~H"""
    <.link navigate={@step.href} class="link link-primary text-sm">{@step.link}</.link>
    """
  end
end
