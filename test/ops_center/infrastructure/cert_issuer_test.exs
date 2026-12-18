defmodule OpsCenter.Infrastructure.CertIssuerTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Infrastructure.CertIssuer

  describe "normalize_domain/1" do
    test "strips scheme, path, port, www prefix and case" do
      for input <- [
            "Community-Example.org",
            " https://community-example.org ",
            "https://community-example.org/some/path",
            "community-example.org:8443",
            "www.community-example.org",
            "community-example.org."
          ] do
        assert {:ok, "community-example.org"} = CertIssuer.normalize_domain(input)
      end
    end

    test "accepts multi-label hosts with inner hyphens" do
      assert {:ok, "my-community.co.uk"} = CertIssuer.normalize_domain("my-community.co.uk")
      assert {:ok, "a-b.c-d.e"} = CertIssuer.normalize_domain("a-b.c-d.e")
    end

    test "rejects wildcards and DNS-helper names (http-01 cannot validate them)" do
      assert {:error, :http01_cannot_validate} = CertIssuer.normalize_domain("*.example.com")

      assert {:error, :http01_cannot_validate} =
               CertIssuer.normalize_domain("_acme-challenge.example.com")
    end

    test "rejects non-hosts" do
      for bad <- [
            nil,
            "",
            "   ",
            "example",
            "-lead.example.com",
            "trail-.example.com",
            "exa mple.com",
            "exa;mple.com",
            "exa\nmple.com",
            "$example.com",
            42
          ] do
        assert {:error, reason} = CertIssuer.normalize_domain(bad)
        assert reason in [:invalid_domain, :http01_cannot_validate]
      end
    end

    test "valid_domain?/1 mirrors the {:ok, _} match" do
      assert CertIssuer.valid_domain?("community-example.org")
      refute CertIssuer.valid_domain?("*.example.com")
      refute CertIssuer.valid_domain?(nil)
    end
  end

  describe "normalize_host/1" do
    # B-1495. `issue/1` used normalize_domain/1, which strips `www.`, so every
    # `www.<apex>` issuance re-issued the APEX cert and returned :ok — the
    # controller's [apex, "www." <> apex] pair policy defeated one layer down,
    # with a CertificateStatus success row for a name that had no certificate.
    # Measured on www.fertil.pt 2026-09-11: :ok, and no www.fertil.pt lineage.
    test "keeps the www. prefix — a www host is its OWN certificate" do
      assert {:ok, "www.fertil.pt"} = CertIssuer.normalize_host("www.fertil.pt")
      assert {:ok, "fertil.pt"} = CertIssuer.normalize_host("fertil.pt")
    end

    test "still strips the things that are not part of the name" do
      for input <- [
            "WWW.Fertil.pt",
            " https://www.fertil.pt ",
            "https://www.fertil.pt/some/path",
            "www.fertil.pt:8443",
            "www.fertil.pt."
          ] do
        assert {:ok, "www.fertil.pt"} = CertIssuer.normalize_host(input)
      end
    end

    test "applies the same http-01 fence as normalize_domain/1" do
      assert {:error, :http01_cannot_validate} = CertIssuer.normalize_host("*.example.com")

      assert {:error, :http01_cannot_validate} =
               CertIssuer.normalize_host("_acme-challenge.example.com")

      for bad <- [nil, "", "   ", "example", "exa mple.com", "exa;mple.com", 42] do
        assert {:error, _} = CertIssuer.normalize_host(bad)
      end
    end

    test "normalize_domain/1 keeps stripping www. — it reads user INPUT" do
      # The two exist precisely because the same string means different things
      # at the two layers: an admin typing www.x means the site at x, but a name
      # handed to certbot is an exact host.
      assert {:ok, "fertil.pt"} = CertIssuer.normalize_domain("www.fertil.pt")
      assert {:ok, "www.fertil.pt"} = CertIssuer.normalize_host("www.fertil.pt")
    end

    test "valid_domain?/1 gates on the exact host, since that is what gets issued" do
      assert CertIssuer.valid_domain?("www.fertil.pt")
    end
  end
end
