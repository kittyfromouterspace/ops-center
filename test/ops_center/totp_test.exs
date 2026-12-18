defmodule OpsCenter.Accounts.TOTPTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Accounts.TOTP

  describe "generate_secret/0" do
    test "returns a binary secret" do
      secret = TOTP.generate_secret()

      assert is_binary(secret)
      assert byte_size(secret) > 0
    end

    test "generates unique secrets" do
      secret1 = TOTP.generate_secret()
      secret2 = TOTP.generate_secret()

      refute secret1 == secret2
    end
  end

  describe "otpauth_uri/2" do
    test "returns an otpauth URI with issuer and email" do
      secret = TOTP.generate_secret()
      uri = TOTP.otpauth_uri(secret, "user@example.com")

      assert String.starts_with?(uri, "otpauth://totp/")
      assert uri =~ "OpsCenter"
      assert uri =~ "user%40example.com" or uri =~ "user@example.com"
    end
  end

  describe "generate_qr_svg/2" do
    test "returns an SVG string" do
      secret = TOTP.generate_secret()
      svg = TOTP.generate_qr_svg(secret, "user@example.com")

      assert is_binary(svg)
      assert svg =~ "<svg"
      assert svg =~ "</svg>"
    end
  end

  describe "valid_code?/2" do
    test "validates a correct TOTP code" do
      secret = TOTP.generate_secret()
      code = NimbleTOTP.verification_code(secret)

      assert TOTP.valid_code?(secret, code)
    end

    test "rejects an incorrect TOTP code" do
      secret = TOTP.generate_secret()

      refute TOTP.valid_code?(secret, "000000")
    end
  end

  describe "generate_backup_codes/1" do
    test "generates the default number of backup codes" do
      codes = TOTP.generate_backup_codes()

      assert length(codes) == 10
      assert Enum.all?(codes, &is_binary/1)
      assert Enum.all?(codes, &(String.length(&1) > 0))
    end

    test "generates a custom number of backup codes" do
      codes = TOTP.generate_backup_codes(5)

      assert length(codes) == 5
    end

    test "generates unique codes" do
      codes = TOTP.generate_backup_codes(10)

      assert length(Enum.uniq(codes)) == 10
    end
  end

  describe "hash_backup_code/1 and verify_backup_code/2" do
    test "hashing a code produces a hex string" do
      hash = TOTP.hash_backup_code("testcode")

      assert is_binary(hash)
      assert Regex.match?(~r/^[0-9a-f]+$/, hash)
    end

    test "verify_backup_code returns true for matching code" do
      code = "testcode123"
      hash = TOTP.hash_backup_code(code)

      assert TOTP.verify_backup_code(code, hash)
    end

    test "verify_backup_code returns false for non-matching code" do
      hash = TOTP.hash_backup_code("correct-code")

      refute TOTP.verify_backup_code("wrong-code", hash)
    end
  end
end
