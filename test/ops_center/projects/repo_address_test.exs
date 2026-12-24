defmodule OpsCenter.Projects.RepoAddressTest do
  @moduledoc "B-30: the repo addresses an admin may set, and the ones refused without echo."
  use ExUnit.Case, async: true

  alias OpsCenter.Projects.RepoAddress

  test "accepts the forms the builder clones" do
    for a <- [
          "owner/repo",
          "my-org/my.repo_1",
          "git@github.com:owner/repo.git",
          "git@github.com:owner/repo",
          "https://github.com/owner/repo.git",
          "https://git.example.org/team/sub/repo"
        ] do
      assert {:ok, ^a} = RepoAddress.validate(a), a
    end

    assert {:ok, "owner/repo"} = RepoAddress.validate("  owner/repo \n")
  end

  test "refuses a login or token without echoing it" do
    for a <- [
          "https://ghp_abcdef123456@github.com/owner/repo.git",
          "https://user:s3cret@github.com/owner/repo.git",
          "https://x-access-token:gho_zzz@github.com/owner/repo"
        ] do
      assert {:error, msg} = RepoAddress.validate(a)
      refute msg =~ "ghp_"
      refute msg =~ "s3cret"
      refute msg =~ "gho_"
      assert msg =~ "login or token"
    end
  end

  test "refuses other shapes" do
    for a <- [
          "",
          "repo",
          "owner/repo extra",
          "https://github.com/owner/repo?x=1",
          "https://github.com/owner/repo#frag",
          "owner/../repo",
          "file:///etc/passwd",
          "ext::sh -c id",
          "-uowner/repo",
          "http://github.com/owner/repo"
        ] do
      assert {:error, _} = RepoAddress.validate(a), inspect(a)
    end
  end

  test "branch names" do
    for b <- ["main", "release/1.2", "feat_x-y.z"],
        do: assert({:ok, ^b} = RepoAddress.validate_branch(b))

    for b <- [
          "",
          "-main",
          "a..b",
          "a b",
          "a~1",
          "x^",
          "a:b",
          "a\\b",
          "trailing/",
          "x.lock",
          "@{u}"
        ],
        do: assert({:error, _} = RepoAddress.validate_branch(b), inspect(b))
  end
end
