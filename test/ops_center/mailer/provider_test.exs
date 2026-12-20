defmodule OpsCenter.Mailer.ProviderTest do
  @moduledoc """
  The mail provider is chosen from the environment at boot. No provider key
  means mail is off (not a boot failure); a key that cannot work (Brevo
  without a verified sender, two providers with no choice) fails boot loudly.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Mailer.DisabledAdapter
  alias OpsCenter.Mailer.Provider
  alias OpsCenter.Mailer.SecretStoreAdapter
  alias Swoosh.Adapters.Brevo
  alias Swoosh.Adapters.Postmark

  describe "provider selection" do
    test "no provider key reads the secret store" do
      assert %{mailer: [adapter: SecretStoreAdapter], from: nil} = Provider.from_env(%{})
    end

    test "empty values count as unset" do
      env = %{"BREVO_API_KEY" => "", "POSTMARK_SERVER_TOKEN" => "", "MAIL_FROM_ADDRESS" => ""}
      assert %{mailer: [adapter: SecretStoreAdapter], from: nil} = Provider.from_env(env)
    end

    test "a Postmark token selects Postmark" do
      assert %{mailer: mailer} = Provider.from_env(%{"POSTMARK_SERVER_TOKEN" => "pm-test"})
      assert mailer[:adapter] == Postmark
      assert mailer[:api_key] == "pm-test"
    end

    test "a Brevo key with a sender selects Brevo" do
      env = %{"BREVO_API_KEY" => "brevo-test", "MAIL_FROM_ADDRESS" => "ops@example.org"}

      assert %{mailer: mailer, from: {"OpsCenter", "ops@example.org"}} = Provider.from_env(env)
      assert mailer[:adapter] == Brevo
      assert mailer[:api_key] == "brevo-test"
    end

    test "Brevo without a sender address fails with a clear message" do
      error =
        assert_raise ArgumentError, fn ->
          Provider.from_env(%{"BREVO_API_KEY" => "brevo-test"})
        end

      assert error.message =~ "MAIL_FROM_ADDRESS"
      refute error.message =~ "brevo-test"
    end

    test "two provider keys need MAIL_PROVIDER" do
      env = %{
        "BREVO_API_KEY" => "brevo-test",
        "POSTMARK_SERVER_TOKEN" => "pm-test",
        "MAIL_FROM_ADDRESS" => "ops@example.org"
      }

      error = assert_raise ArgumentError, fn -> Provider.from_env(env) end
      assert error.message =~ "MAIL_PROVIDER"
      refute error.message =~ "brevo-test"
      refute error.message =~ "pm-test"

      assert %{mailer: mailer} = Provider.from_env(Map.put(env, "MAIL_PROVIDER", "brevo"))
      assert mailer[:adapter] == Brevo

      assert %{mailer: mailer} = Provider.from_env(Map.put(env, "MAIL_PROVIDER", "postmark"))
      assert mailer[:adapter] == Postmark
    end

    test "MAIL_PROVIDER=none turns mail off even with a key" do
      env = %{"POSTMARK_SERVER_TOKEN" => "pm-test", "MAIL_PROVIDER" => "none"}
      assert %{mailer: [adapter: DisabledAdapter]} = Provider.from_env(env)
    end

    test "MAIL_PROVIDER naming a provider without its key fails" do
      error =
        assert_raise ArgumentError, fn ->
          Provider.from_env(%{
            "MAIL_PROVIDER" => "brevo",
            "MAIL_FROM_ADDRESS" => "ops@example.org"
          })
        end

      assert error.message =~ "BREVO_API_KEY"
    end

    test "an unknown MAIL_PROVIDER fails" do
      error =
        assert_raise ArgumentError, fn -> Provider.from_env(%{"MAIL_PROVIDER" => "smtp"}) end

      assert error.message =~ "brevo, postmark, none"
    end

    test "MAIL_PROVIDER is case-insensitive" do
      env = %{
        "BREVO_API_KEY" => "brevo-test",
        "MAIL_FROM_ADDRESS" => "ops@example.org",
        "MAIL_PROVIDER" => "Brevo"
      }

      assert %{mailer: mailer} = Provider.from_env(env)
      assert mailer[:adapter] == Brevo
    end
  end

  describe "sender" do
    test "MAIL_FROM_NAME sets the display name" do
      env = %{"MAIL_FROM_ADDRESS" => "ops@example.org", "MAIL_FROM_NAME" => "Example Ops"}
      assert %{from: {"Example Ops", "ops@example.org"}} = Provider.from_env(env)
    end

    test "a From address applies with any provider, and alone" do
      assert %{from: {"OpsCenter", "ops@example.org"}} =
               Provider.from_env(%{"MAIL_FROM_ADDRESS" => "ops@example.org"})

      assert %{from: {"OpsCenter", "ops@example.org"}} =
               Provider.from_env(%{
                 "POSTMARK_SERVER_TOKEN" => "pm-test",
                 "MAIL_FROM_ADDRESS" => "ops@example.org"
               })
    end

    test "a From address that is not an address fails" do
      error =
        assert_raise ArgumentError, fn ->
          Provider.from_env(%{"MAIL_FROM_ADDRESS" => "not an address"})
        end

      assert error.message =~ "MAIL_FROM_ADDRESS"
    end
  end

  test "runtime.exs chooses the provider through Provider.from_env/1" do
    runtime = File.read!(Path.expand("../../../config/runtime.exs", __DIR__))

    assert runtime =~ "OpsCenter.Mailer.Provider.from_env(System.get_env())"
    assert runtime =~ "mailer_from:"
    refute runtime =~ ~s|System.get_env("POSTMARK_SERVER_TOKEN")|
  end
end
