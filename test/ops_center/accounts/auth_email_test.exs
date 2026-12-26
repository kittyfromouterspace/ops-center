defmodule OpsCenter.Accounts.AuthEmailTest do
  @moduledoc """
  B-5407: the four sign-in mails (password reset, sign-in link, confirmation,
  invitation) share one template, sent through every provider.

  Not async: one test swaps the mailer adapter.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Accounts.User.Senders.AuthEmail

  @templates ~w(password-reset magic-link email-confirmation invitation)
  @url "https://ops.example.org/password-reset/a.b-c_d"

  defp build(template, url \\ @url) do
    AuthEmail.build("person@example.org", template, %{action_url: url, valid_for: "3 days"})
  end

  defp html(email), do: LazyHTML.from_document(email.html_body)

  defp count(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.count()

  for template <- @templates do
    test "#{template} has a subject, a text part and an HTML part with the link in both" do
      email = build(unquote(template))

      assert email.subject =~ "OpsCenter"
      assert email.text_body =~ @url
      assert email.provider_options == %{}

      doc = html(email)
      # The button and the link written out.
      assert count(doc, "a[href='#{@url}']") == 2

      assert doc |> LazyHTML.query("#mail-header") |> LazyHTML.text() |> String.trim() ==
               "OpsCenter"

      # No remote content: mail programs block it, and an instance is often
      # not reachable from where the mail is read.
      assert count(doc, "img") == 0
      assert count(doc, "link") == 0
      assert count(doc, "script") == 0
    end

    test "#{template} names the address of this instance, taken from the link" do
      email = build(unquote(template))

      assert email.text_body =~ "\nhttps://ops.example.org\n"
      refute email.text_body =~ "ops-center.example.org"

      footer = email |> html() |> LazyHTML.query("#mail-footer") |> LazyHTML.text()
      assert footer =~ "https://ops.example.org"
      refute footer =~ "ops-center.example.org"
    end

    test "#{template} says the same in the text part as in the HTML part" do
      email = build(unquote(template))
      shown = email |> html() |> LazyHTML.query("body") |> LazyHTML.text()

      for line <- String.split(email.text_body, "\n", trim: true), line not in ["--", @url] do
        assert shown =~ line
      end
    end
  end

  test "the address of an instance on another port is kept" do
    email = build("magic-link", "http://localhost:4000/magic_link/token")
    assert email.text_body =~ "\nhttp://localhost:4000\n"
  end

  test "nothing from the link reaches the HTML unescaped" do
    url = ~s|https://ops.example.org/password-reset/x"><script>alert(1)</script>|
    email = build("password-reset", url)

    refute email.html_body =~ "<script>"
    assert count(html(email), "script") == 0
  end

  test "a Postmark deployment sends the same template, not one stored in its account" do
    config = Application.fetch_env!(:ops_center, OpsCenter.Mailer)
    Application.put_env(:ops_center, OpsCenter.Mailer, adapter: Swoosh.Adapters.Postmark)
    on_exit(fn -> Application.put_env(:ops_center, OpsCenter.Mailer, config) end)

    for template <- @templates do
      email = build(template)

      assert email.provider_options == %{}
      assert email.subject =~ "OpsCenter"
      assert email.html_body =~ @url
    end
  end
end
