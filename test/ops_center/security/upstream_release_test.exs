defmodule OpsCenter.Security.UpstreamReleaseTest do
  @moduledoc """
  B-1483 — version comparison for the vendor-artifact layer.

  Every pair below is a real (pin, upstream tag) combination measured on
  2026-09-10, so the shapes are the ones the job will actually meet rather than
  invented ones. The pins and tags disagree on form in three different ways —
  `1.8.0` vs `v1.16.1`, `v1.12` vs `v1.53.2`, `1.19.5-otp-28` vs `v1.19.5` —
  and each way is a chance to return a confident wrong answer.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Security.UpstreamRelease

  describe "compare/2 — real pin vs real upstream tag" do
    test "firecracker 1.8.0 is behind v1.16.1" do
      assert UpstreamRelease.compare("1.8.0", "v1.16.1") == :behind
    end

    test "meilisearch v1.12 is behind v1.53.2 despite having only two components" do
      # The trap: a naive string compare puts "v1.12" after "v1.53.2"
      # lexicographically, and a naive semver parse rejects it outright.
      assert UpstreamRelease.compare("v1.12", "v1.53.2") == :behind
    end

    test "victorialogs 1.47.0 is behind v1.52.0" do
      assert UpstreamRelease.compare("1.47.0", "v1.52.0") == :behind
    end

    test "a matching version is current regardless of the v prefix" do
      assert UpstreamRelease.compare("1.8.0", "v1.8.0") == :current
      assert UpstreamRelease.compare("v1.8.0", "1.8.0") == :current
      assert UpstreamRelease.compare("1.12", "v1.12.0") == :current
    end

    test "a newer local pin reports ahead rather than current" do
      # Happens transiently when we pin a release candidate ahead of /latest.
      assert UpstreamRelease.compare("1.17.0", "v1.16.1") == :ahead
    end
  end

  describe "compare/2 — the two fleet-specific shapes" do
    # Both are deterministic restatements of a version, not guesses. Leaving
    # them :incomparable meant erlang and elixir — the runtime and compiler that
    # build every release we ship — reported UNKNOWN every day forever, which is
    # a finding nobody reads rather than caution.

    test "OTP tags are read as versions" do
      # erlang/otp tags releases `OTP-29.0.6`; our pin is a plain `28.3.2`.
      assert UpstreamRelease.compare("28.3.2", "OTP-29.0.6") == :behind
      assert UpstreamRelease.compare("29.0.6", "OTP-29.0.6") == :current
      assert UpstreamRelease.compare("30.0.0", "OTP-29.0.6") == :ahead
    end

    test "asdf's <version>-otp-<major> pin compares against a plain upstream tag" do
      # The OTP major in `1.19.5-otp-28` is a BUILD TARGET, not part of the
      # Elixir version — upstream tags the same release plain `v1.19.5`.
      assert UpstreamRelease.compare("1.19.5-otp-28", "v1.19.5") == :current
      assert UpstreamRelease.compare("1.19.5-otp-28", "v1.20.4") == :behind
      assert UpstreamRelease.compare("1.19.5-otp-27", "v1.19.4") == :ahead
    end

    test "the OTP major does not leak into the comparison" do
      # Same Elixir version built for two different OTP majors must compare
      # identically — otherwise a rebuild against a new OTP would read as a
      # version change.
      assert UpstreamRelease.compare("1.19.5-otp-27", "v1.19.5") == :current
      assert UpstreamRelease.compare("1.19.5-otp-28", "v1.19.5") == :current
    end
  end

  describe "compare/2 — refusing to guess" do
    test "a genuine semver pre-release is still incomparable" do
      # `-rc1` sorts BELOW its release, so comparing it against a matching
      # upstream would report `:behind` for something that is arguably ahead.
      # Only the two known-deterministic shapes above are normalised.
      assert UpstreamRelease.compare("1.0.0-rc1", "v1.0.0") == :incomparable
      assert UpstreamRelease.compare("2.0.0-beta.1", "v2.0.0") == :incomparable
    end

    test "an OTP-prefixed string that is not a version is refused" do
      assert UpstreamRelease.compare("1.0.0", "OTP-main") == :incomparable
      assert UpstreamRelease.compare("OTP-latest", "v1.0.0") == :incomparable
    end

    test "garbage on either side is incomparable" do
      assert UpstreamRelease.compare("not-a-version", "v1.0.0") == :incomparable
      assert UpstreamRelease.compare("1.0.0", "latest") == :incomparable
      assert UpstreamRelease.compare("", "v1.0.0") == :incomparable
    end

    test "non-binary input does not raise" do
      assert UpstreamRelease.compare(nil, "v1.0.0") == :incomparable
      assert UpstreamRelease.compare("1.0.0", nil) == :incomparable
    end
  end

  describe "compare/2 — ordering sanity" do
    test "minor and patch bumps order correctly" do
      assert UpstreamRelease.compare("1.8.0", "v1.8.1") == :behind
      assert UpstreamRelease.compare("1.8.9", "v1.9.0") == :behind
      assert UpstreamRelease.compare("1.9.0", "v2.0.0") == :behind
    end

    test "double-digit components are compared numerically, not lexically" do
      # "1.9" > "1.12" as strings; 1.9.0 < 1.12.0 as versions.
      assert UpstreamRelease.compare("1.9.0", "v1.12.0") == :behind
      assert UpstreamRelease.compare("v1.53.2", "v1.9.0") == :ahead
    end
  end

  describe "patched_for?/2 — real advisories vs real pins (2026-09-30)" do
    # Every patched list below is verbatim from the GitHub advisory API.

    test "erlang: the fix on our own 28.5.0.x line clears it" do
      # GHSA-rgxr-4g4w-j875 (critical), range ">= 22.2" — read literally, every OTP.
      assert UpstreamRelease.patched_for?("28.5.0.7", ["29.1.1, 28.5.0.7, 27.3.4.18"])
      refute UpstreamRelease.patched_for?("28.5.0.6", ["29.1.1, 28.5.0.7, 27.3.4.18"])
    end

    test "four components are compared in full, not truncated to three" do
      refute UpstreamRelease.patched_for?("28.5.0.4", ["28.5.0.7"])
      assert UpstreamRelease.patched_for?("28.5.0.7", ["28.5.0.4"])
    end

    test "a fix on an earlier minor of our major carries forward" do
      # GHSA-28jg-mw9x-hpm5: patched on 28.4 before 28.5 existed.
      assert UpstreamRelease.patched_for?("28.5.0.7", ["28.4.3, 27.3.4.11, 26.2.5.20"])
    end

    test "a fix only on older majors carries forward into ours" do
      # GHSA-3rrc-f8wp-rx4j: fixed in 23.2.3, years before OTP 28.
      assert UpstreamRelease.patched_for?("28.5.0.7", ["23.2.3"])
      refute UpstreamRelease.patched_for?("22.3.4", ["23.2.3"])
    end

    test "elixir: the fix on our minor line clears it; a later-only fix does not" do
      # GHSA-jf5q-v438-665c: one entry per line.
      assert UpstreamRelease.patched_for?("1.19.6-otp-28", ["1.18.5", "1.19.6", "1.20.4"])
      # GHSA-w2h8-8x3g-278p: only fixed from 1.20.1.
      refute UpstreamRelease.patched_for?("1.19.6-otp-28", [">= 1.20.1"])
    end

    test "firecracker 1.8.0 is still reported — its fixes are all later" do
      refute UpstreamRelease.patched_for?("1.8.0", ["1.14.4, 1.15.1"])
      refute UpstreamRelease.patched_for?("1.8.0", ["v1.13.2", "v1.14.1"])
    end

    test "a tie between lines resolves to the higher one" do
      # Neighbouring majors patched, ours not listed — maybe never patched.
      refute UpstreamRelease.patched_for?("28.5.0.7", ["29.0.2, 27.3.4.13"])
    end

    test "doubt stays reported" do
      refute UpstreamRelease.patched_for?("28.5.0.7", [])
      refute UpstreamRelease.patched_for?("28.5.0.7", ["28.5.0.4, see notes"])
      refute UpstreamRelease.patched_for?("1.0.0-rc1", ["0.9.0"])
      refute UpstreamRelease.patched_for?(nil, ["1.0.0"])
    end
  end
end
