defmodule OpsCenter.Domain.SecretShapeTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Domain.SecretShape

  describe "secret_shaped/2" do
    test "plain behaviour config is safe" do
      assert SecretShape.secret_shaped("APP_CAPS", "parse") == false
      assert SecretShape.secret_shaped("APP_RUN_USER", "app") == false
      assert SecretShape.secret_shaped("SESSION_COOKIE_NAME", "_lf_key") == false
    end

    test "a secret-named key is secret-shaped, whatever its case" do
      assert {:key, _} = SecretShape.secret_shaped("webhook_secret", "x")
      assert {:key, _} = SecretShape.secret_shaped("POSTMARK_API_KEY", "x")
    end

    test "a webhook URL is secret-shaped by value (its path carries the token)" do
      assert {:value, "webhook URL" <> _} =
               SecretShape.secret_shaped(
                 "NOTIFY_URL",
                 "https://discord.com/api/webhooks/123/abcDEF"
               )
    end

    test "a credentialed URL and a high-entropy token are secret-shaped by value" do
      assert {:value, _} = SecretShape.secret_shaped("UPSTREAM", "postgres://u:p@db:5432/x")
      assert {:value, _} = SecretShape.secret_shaped("THING", "a1B2c3D4e5F6g7H8i9J0k1L2m3")
    end
  end

  describe "redact_config/1" do
    test "redacts secret-shaped values and keeps the keys and safe values" do
      # Arrange
      config = %{"APP_RUN_USER" => "app", "webhook_secret" => "0fefa3226953208a96af"}

      # Act
      redacted = SecretShape.redact_config(config)

      # Assert
      assert redacted["APP_RUN_USER"] == "app"
      assert redacted["webhook_secret"] =~ "<redacted: name reads as a secret"
      refute inspect(redacted) =~ "0fefa3226953208a96af"
    end

    test "nil config is an empty map" do
      assert SecretShape.redact_config(nil) == %{}
    end
  end
end
