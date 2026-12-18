defmodule OpsCenter.Security.DebianVersionTest do
  @moduledoc """
  B-1434 — Debian version ordering, per Debian Policy §5.6.12.

  This comparison decides whether an installed package is vulnerable, so a
  subtly wrong ordering mis-reports security state in both directions: a
  false "patched" hides a real CVE, a false "vulnerable" trains people to
  ignore the board. The cases below are the ones where a naive string or
  numeric compare gets it wrong.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Security.DebianVersion

  describe "the basics" do
    test "equal versions" do
      assert DebianVersion.compare("1.0", "1.0") == :eq
      assert DebianVersion.compare("0.11.3-1ubuntu2", "0.11.3-1ubuntu2") == :eq
    end

    test "ordinary ordering" do
      assert DebianVersion.compare("1.0", "1.1") == :lt
      assert DebianVersion.compare("1.1", "1.0") == :gt
    end

    test "a revision makes it newer than the bare upstream" do
      assert DebianVersion.compare("1.0", "1.0-1") == :lt
      assert DebianVersion.compare("1.0-1", "1.0-2") == :lt
      assert DebianVersion.compare("0.11.3-1ubuntu1", "0.11.3-1ubuntu2") == :lt
    end
  end

  describe "numeric runs are compared as numbers" do
    test "10 is greater than 9, which lexicographic ordering gets backwards" do
      assert DebianVersion.compare("1.9", "1.10") == :lt
      assert DebianVersion.compare("1.10", "1.9") == :gt
    end

    test "leading zeroes are insignificant" do
      assert DebianVersion.compare("1.007", "1.7") == :eq
      assert DebianVersion.compare("1.007", "1.8") == :lt
    end

    test "a long number beats a short one" do
      assert DebianVersion.compare("1.100", "1.99") == :gt
    end
  end

  describe "tilde sorts before everything, including end-of-string" do
    test "a pre-release is OLDER than the release it precedes" do
      # The case that matters most: without this, 1.0~rc1 reads as NEWER than
      # 1.0, so a host on a release candidate looks patched when it is not.
      assert DebianVersion.compare("1.0~rc1", "1.0") == :lt
      assert DebianVersion.compare("1.0", "1.0~rc1") == :gt
    end

    test "tilde beats the empty string" do
      assert DebianVersion.compare("1.0~", "1.0") == :lt
    end

    test "successive pre-releases order among themselves" do
      assert DebianVersion.compare("1.0~beta1", "1.0~rc1") == :lt
    end
  end

  describe "epochs dominate everything" do
    test "a higher epoch wins even against a much larger upstream" do
      assert DebianVersion.compare("2:1.0", "1:9.9") == :gt
      assert DebianVersion.compare("1:1.0", "2.0") == :gt
    end

    test "an absent epoch is zero" do
      assert DebianVersion.compare("0:1.0", "1.0") == :eq
    end

    test "a colon that is not an epoch is not treated as one" do
      # Only a numeric prefix is an epoch; anything else is upstream text.
      assert DebianVersion.compare("a:1.0", "a:1.0") == :eq
    end
  end

  describe "letters sort before non-letters" do
    test "alphabetic ordering within a run" do
      assert DebianVersion.compare("1.0a", "1.0b") == :lt
    end

    test "a letter sorts before punctuation" do
      assert DebianVersion.compare("1.0a", "1.0+") == :lt
    end
  end

  describe "older?/2 answers the question the caller is actually asking" do
    test "installed below fixed is vulnerable" do
      assert DebianVersion.older?("0.11.3-1ubuntu1", "0.11.3-1ubuntu2")
    end

    test "installed at the fix is not vulnerable" do
      refute DebianVersion.older?("0.11.3-1ubuntu2", "0.11.3-1ubuntu2")
    end

    test "installed beyond the fix is not vulnerable" do
      refute DebianVersion.older?("0.11.3-1ubuntu3", "0.11.3-1ubuntu2")
    end

    test "a pre-release of the fix is still vulnerable" do
      assert DebianVersion.older?("1.0~rc1", "1.0")
    end
  end

  describe "shapes seen in the real resolute feed" do
    test "ubuntu revisions with embedded hyphens in upstream" do
      assert DebianVersion.compare("1.2.3-4-5ubuntu1", "1.2.3-4-5ubuntu2") == :lt
    end

    test "dfsg and build suffixes" do
      assert DebianVersion.compare("2.4.1+dfsg-1", "2.4.1+dfsg-2") == :lt
      assert DebianVersion.compare("1.1.0-1build1", "1.1.0-1build2") == :lt
    end

    test "security revisions" do
      assert DebianVersion.compare("8.2p1-3ubuntu13.5", "8.2p1-3ubuntu13.13") == :lt
    end
  end
end
