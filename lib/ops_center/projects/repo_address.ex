defmodule OpsCenter.Projects.RepoAddress do
  @moduledoc """
  B-30: the repo addresses and branch names an admin may set on a project.

  Accepted: `owner/repo` (GitHub shorthand), `git@host:owner/repo(.git)` and
  `https://host/owner/repo(.git)`. Refused: anything carrying a login or token
  (`https://user:token@…`, `https://token@…`), whitespace, a query or fragment,
  `..`, a leading `-`, and other schemes. A refusal message never repeats the
  input: a pasted address may hold a token.
  """

  @segment "[A-Za-z0-9][A-Za-z0-9._-]{0,99}"
  @shorthand ~r/\A#{@segment}\/#{@segment}\z/
  @ssh ~r/\Agit@[A-Za-z0-9.-]+:#{@segment}(?:\/#{@segment})*\z/
  @https ~r/\Ahttps:\/\/[A-Za-z0-9.-]+(?::[0-9]{1,5})?(?:\/#{@segment}){2,}\z/

  @spec validate(String.t() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def validate(address) when is_binary(address) do
    a = String.trim(address)

    cond do
      a == "" ->
        {:error, "enter a repo address"}

      a =~ ~r{\Ahttps?://[^/]*@} ->
        {:error, "the address carries a login or token; use the address without it (the deploy key gives access)"}

      String.contains?(a, "..") ->
        {:error, "the address is not a repo address"}

      a =~ @shorthand or a =~ @ssh or a =~ @https ->
        {:ok, a}

      true ->
        {:error, "use owner/repo, git@host:owner/repo.git or https://host/owner/repo"}
    end
  end

  def validate(_), do: {:error, "enter a repo address"}

  @doc "A plain git branch name (git check-ref-format, without the exotic cases)."
  @spec validate_branch(String.t() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def validate_branch(branch) when is_binary(branch) do
    b = String.trim(branch)

    if b =~ ~r"\A[A-Za-z0-9_][A-Za-z0-9._/-]{0,199}\z" and not String.contains?(b, "..") and
         not String.ends_with?(b, ["/", ".", ".lock"]) and not String.contains?(b, "//"),
       do: {:ok, b},
       else: {:error, "not a valid branch name"}
  end

  def validate_branch(_), do: {:error, "not a valid branch name"}
end
