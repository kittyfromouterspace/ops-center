defmodule OpsCenter.Scripts.GateClaimTest do
  @moduledoc """
  B-54: scripts/gate-claim submits a commit to the agent harness's gate and
  waits for its verdict. curl is a fake on PATH: no network.
  """
  use ExUnit.Case, async: true

  @script Path.expand("../../scripts/gate-claim", __DIR__)

  # the script needs jq (as on a developer's machine); skip where it's absent
  if is_nil(System.find_executable("jq")), do: @moduletag(skip: "jq not installed")

  setup do
    dir = Path.join(System.tmp_dir!(), "gate-claim-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)

    origin = Path.join(dir, "widgets.git")
    work = Path.join(dir, "work")
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    git!(dir, ["init", "-q", "--bare", "-b", "main", origin])
    git!(dir, ["clone", "-q", origin, work])
    File.write!(Path.join(work, "a.txt"), "a\n")
    git!(work, ["add", "a.txt"])
    git!(work, ["commit", "-qm", "a"])
    git!(work, ["push", "-q", "origin", "HEAD:main"])
    git!(work, ["remote", "set-head", "origin", "main"])
    git!(work, ["checkout", "-q", "-b", "feat/x"])
    File.write!(Path.join(work, "b.txt"), "b\n")
    git!(work, ["add", "b.txt"])
    git!(work, ["commit", "-qm", "b"])
    git!(work, ["push", "-q", "-u", "origin", "feat/x"])

    {:ok, dir: dir, work: work, bin: bin, sha: String.trim(git!(work, ["rev-parse", "HEAD"]))}
  end

  defp git!(cwd, args) do
    {out, 0} =
      System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@example.test" | args],
        cd: cwd,
        stderr_to_stdout: true
      )

    out
  end

  # A fake curl: records each call (args, then the -d body) and answers the
  # POST with `post` and every GET with `get` (each "body\nstatus").
  defp fake_curl(%{bin: bin, dir: dir}, post, get) do
    File.write!(Path.join(dir, "post"), post)
    File.write!(Path.join(dir, "get"), get)

    File.write!(Path.join(bin, "curl"), """
    #!/usr/bin/env bash
    printf '%s\\n' "$*" >> #{dir}/calls
    for ((i = 1; i <= $#; i++)); do
      if [ "${!i}" = "-d" ]; then j=$((i + 1)); printf '%s\\n' "${!j}" > #{dir}/body; fi
    done
    case "$*" in
      *"-X POST"*) cat #{dir}/post ;;
      *) b="$(head -1 #{dir}/get)"; case "$*" in *"%{http_code}"*) cat #{dir}/get ;; *) echo "$b" ;; esac ;;
    esac
    """)

    File.chmod!(Path.join(bin, "curl"), 0o755)
  end

  defp run(%{work: work, bin: bin}, args, env \\ []) do
    env =
      [
        {"PATH", bin <> ":" <> System.get_env("PATH")},
        {"OPS_CENTER_AGENT_URL", "https://agent.example.test"},
        {"OPS_API_KEY", "secret-key-value"},
        {"GATE_CLAIM_POLL_S", "0"},
        {"HOME", work}
      ] ++ env

    System.cmd("bash", [@script | args], cd: work, env: env, stderr_to_stdout: true)
  end

  defp done(status, extra \\ %{}),
    do: Jason.encode!(%{"claim" => Map.merge(%{"state" => "done", "harness_status" => status}, extra)})

  test "--harness-only claims the pushed HEAD with no local gate and waits for green", ctx do
    fake_curl(
      ctx,
      ~s({"claim":{"state":"queued"}}\n202),
      done("ok", %{"harness_test_count" => 42})
    )

    {out, code} = run(ctx, ["--harness-only"])

    assert code == 0, out
    assert out =~ "harness gate green"
    refute out =~ "secret-key-value"

    body = ctx.dir |> Path.join("body") |> File.read!() |> Jason.decode!()

    assert body == %{
             "project" => "widgets",
             "sha" => ctx.sha,
             "branch" => "feat/x",
             "local_status" => "none"
           }

    calls = File.read!(Path.join(ctx.dir, "calls"))
    assert calls =~ "https://agent.example.test/api/gate_claims"
    assert calls =~ "x-opscenter-key: secret-key-value"
    assert calls =~ "https://agent.example.test/api/gate_claims/widgets/#{ctx.sha}"
  end

  test "--project names the agent's project", ctx do
    fake_curl(ctx, ~s({"claim":{}}\n202), done("ok"))
    {_, 0} = run(ctx, ["--harness-only", "--project", "fusebox"])

    assert %{"project" => "fusebox"} =
             ctx.dir |> Path.join("body") |> File.read!() |> Jason.decode!()
  end

  test "--no-wait returns after the claim", ctx do
    fake_curl(ctx, ~s({"claim":{}}\n202), "unused")
    {out, 0} = run(ctx, ["--harness-only", "--no-wait"])

    assert out =~ "claimed"
    refute File.read!(Path.join(ctx.dir, "calls")) =~ "/api/gate_claims/widgets/"
  end

  test "a red harness verdict exits 1 with the reason", ctx do
    fake_curl(ctx, ~s({"claim":{}}\n202), done("failed", %{"reason" => "test: 3 failures"}))
    {out, 1} = run(ctx, ["--harness-only"])

    assert out =~ "harness gate failed"
    assert out =~ "test: 3 failures"
  end

  test "a refused claim exits 1 with the agent's error", ctx do
    fake_curl(ctx, ~s({"error":"repo_not_registered"}\n422), "unused")
    {out, 1} = run(ctx, ["--harness-only"])

    assert out =~ "claim refused (422): repo_not_registered"
  end

  test "an unpushed HEAD is refused before any request", ctx do
    fake_curl(ctx, "unused", "unused")
    File.write!(Path.join(ctx.work, "c.txt"), "c\n")
    git!(ctx.work, ["add", "c.txt"])
    git!(ctx.work, ["commit", "-qm", "c"])

    {out, 1} = run(ctx, ["--harness-only"])
    assert out =~ "is not pushed"
    refute File.exists?(Path.join(ctx.dir, "calls"))
  end

  test "a dirty tree is refused", ctx do
    fake_curl(ctx, "unused", "unused")
    File.write!(Path.join(ctx.work, "a.txt"), "changed\n")

    {out, 1} = run(ctx, ["--harness-only"])
    assert out =~ "uncommitted changes"
  end

  test "without the agent URL or a key it says what to set", ctx do
    fake_curl(ctx, "unused", "unused")

    {out, 1} = run(ctx, ["--harness-only"], [{"OPS_CENTER_AGENT_URL", ""}])
    assert out =~ "OPS_CENTER_AGENT_URL"

    {out, 1} = run(ctx, ["--harness-only"], [{"OPS_API_KEY", ""}])
    assert out =~ "OPS_API_KEY"
  end
end
