defmodule OpsCenterWeb.FirstRunTest do
  @moduledoc """
  B-5395: the first-run checklist says what a new installation still needs
  and where each step is done, and an empty list can carry a next step.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.GitHubToken
  alias OpsCenterWeb.FirstRun

  setup do
    GitHubToken.reset_cache()
    on_exit(fn -> GitHubToken.reset_cache() end)
  end

  defp done(steps), do: for(s <- steps, s.done?, do: s.id)

  describe "steps/1" do
    test "a blank installation has every step open, each with a place to go" do
      steps = FirstRun.steps(create_admin())

      assert Enum.map(steps, & &1.id) == [:two_factor, :server, :github, :mission]
      assert done(steps) == []

      for step <- steps do
        assert step.title != "" and step.detail != "" and step.link != ""
        assert String.starts_with?(step.href, "/") or String.starts_with?(step.href, "https://")
      end

      assert FirstRun.first_run?(steps)
    end

    test "each step is done from what exists" do
      admin = create_admin()

      Factory.create!(:server)
      assert done(FirstRun.steps(admin)) == [:server]

      Factory.create!(:project)
      assert done(FirstRun.steps(admin)) == [:server, :mission]
      refute FirstRun.first_run?(FirstRun.steps(admin))

      :ok =
        Secret.set_secret("github", "access_token", "gho_placeholder", "test", authorize?: false)

      GitHubToken.reset_cache()
      assert done(FirstRun.steps(admin)) == [:server, :github, :mission]

      admin =
        admin
        |> Ash.Changeset.for_update(:enable_totp, %{totp_secret: NimbleTOTP.secret()}, authorize?: false)
        |> Ash.update!(authorize?: false)

      assert done(FirstRun.steps(admin)) == [:two_factor, :server, :github, :mission]
    end

    test "OpsCenter's own parts are not a mission" do
      Factory.create!(:project, %{system: true})

      refute :mission in done(FirstRun.steps(create_admin()))
    end
  end

  describe "checklist/1" do
    test "lists the steps with a link for each open one and a word for each done one" do
      steps = [
        %{
          id: :server,
          title: "Add a server",
          detail: "d",
          done?: true,
          href: "/servers",
          link: "Servers"
        },
        %{
          id: :mission,
          title: "Add a mission",
          detail: "d",
          done?: false,
          href: "/missions?new=1",
          link: "Add a mission"
        }
      ]

      html = render_component(&FirstRun.checklist/1, steps: steps)
      doc = LazyHTML.from_fragment(html)

      assert doc |> LazyHTML.query("#first-run") |> Enum.count() == 1

      assert doc |> LazyHTML.query("#first-run-server[data-done=true]") |> LazyHTML.text() =~
               "Done"

      assert doc
             |> LazyHTML.query(~s(#first-run-mission[data-done=false] a[href="/missions?new=1"]))
             |> Enum.count() == 1

      # A done step needs no link.
      assert doc |> LazyHTML.query("#first-run-server a") |> Enum.count() == 0
      assert LazyHTML.text(doc) =~ "1 of 2 done"
    end
  end

  describe "empty_guide/1" do
    test "shows one sentence as written and the next step" do
      html =
        render_component(
          fn assigns ->
            ~H"""
            <FirstRun.empty_guide id="things-empty" message="No things yet.">
              <:action><a href="/things/new">Add a thing</a></:action>
            </FirstRun.empty_guide>
            """
          end,
          %{}
        )

      doc = LazyHTML.from_fragment(html)
      assert doc |> LazyHTML.query("#things-empty p") |> LazyHTML.text() == "No things yet."
      assert doc |> LazyHTML.query(~s(#things-empty a[href="/things/new"])) |> Enum.count() == 1
      # Sentence case in the markup too: no CSS upcasing.
      refute html =~ "uppercase"
    end
  end

  test "guide links point at the public documentation" do
    for topic <- [:servers, :missions, :github] do
      assert FirstRun.doc_url(topic) =~
               ~r{\Ahttps://github\.com/kittyfromouterspace/ops-center/blob/main/docs/[a-z-]+\.md}
    end
  end
end
