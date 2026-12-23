defmodule OpsCenter.Infrastructure.NextjsShimTest do
  @moduledoc """
  The Next.js reference shim must run in the guest the builder's `:nextjs`
  profile produces: Alpine with `nodejs` (no npm, so no `npx`), the
  standalone tree at /opt/app, the Prisma CLI under node_modules when the
  app uses Prisma, and an optional bundled worker at dist/queue-worker.js.
  """
  use ExUnit.Case, async: true

  @shim Path.expand(
          "../../infrastructure/firecracker_image/files/shim-examples/nextjs.sh",
          __DIR__
        )

  test "the shim is valid sh" do
    assert {_, 0} = System.cmd("sh", ["-n", @shim], stderr_to_stdout: true)
  end

  test "migrate runs the shipped Prisma CLI with node, never npx" do
    body = File.read!(@shim)
    refute body =~ ~r/^[^#]*\bnpx\b/m
    assert body =~ "node node_modules/prisma/build/index.js migrate deploy"
  end

  test "an app without Prisma migrates as a no-op" do
    assert File.read!(@shim) =~ ~r/\[ -f prisma\/schema\.prisma \] \|\| exit 0/
  end

  test "the bundled queue worker is started when the artifact has one, and stopped" do
    body = File.read!(@shim)
    assert body =~ "dist/queue-worker.js"
    assert body =~ "/run/worker.pid"
    assert body =~ ~r/stop\).*\/run\/worker\.pid/s
  end

  # B-12: run the real shim against a fake /opt/app tree in a temp dir.
  @tag :tmp_dir
  test "migrate and daemon/stop behave as described", %{tmp_dir: dir} do
    if System.find_executable("node") == nil do
      IO.puts("node not installed: nextjs shim run skipped")
    else
      app = Path.join(dir, "app")
      run = Path.join(dir, "run")
      File.mkdir_p!(Path.join(app, "node_modules/prisma/build"))
      File.mkdir_p!(Path.join(app, "prisma"))
      File.mkdir_p!(Path.join(app, "dist"))
      File.mkdir_p!(run)
      File.write!(Path.join(app, "prisma/schema.prisma"), "x")
      marker = Path.join(dir, "migrated")

      File.write!(
        Path.join(app, "node_modules/prisma/build/index.js"),
        "require('fs').writeFileSync(#{inspect(marker)}, process.argv.slice(2).join(' '))"
      )

      # Like a running app draining requests (B-29): it installs its SIGTERM
      # handler, says so, and exits 500 ms after TERM. The test stops it only
      # once both processes are up, so `stop` meets real shutdown, not boot.
      fake = fn name ->
        ready = Path.join(dir, "#{name}.ready")

        {ready,
         "setInterval(() => {}, 1000); " <>
           "process.on('SIGTERM', () => setTimeout(() => process.exit(0), 500)); " <>
           "require('fs').writeFileSync(#{inspect(ready)}, 'up')"}
      end

      {app_ready, app_js} = fake.("app")
      {worker_ready, worker_js} = fake.("worker")
      File.write!(Path.join(app, "server.js"), app_js)
      File.write!(Path.join(app, "dist/queue-worker.js"), worker_js)

      shim =
        @shim
        |> File.read!()
        |> String.replace("/opt/app", app)
        |> String.replace("/run/", run <> "/")
        |> String.replace("/var/log/", dir <> "/")
        |> String.replace("/etc/app.env", Path.join(dir, "app.env"))

      script = Path.join(dir, "shim.sh")
      File.write!(script, shim)

      assert {_, 0} = System.cmd("sh", [script, "migrate"], stderr_to_stdout: true)
      assert File.read!(marker) == "migrate deploy"

      assert {_, 0} = System.cmd("sh", [script, "daemon"], stderr_to_stdout: true)

      pids =
        for f <- ["app.pid", "worker.pid"],
            do: run |> Path.join(f) |> File.read!() |> String.trim()

      Enum.each(pids, fn pid -> assert {_, 0} = System.cmd("kill", ["-0", pid]) end)
      assert eventually(fn -> File.exists?(app_ready) and File.exists?(worker_ready) end)

      assert {_, 0} = System.cmd("sh", [script, "stop"], stderr_to_stdout: true)
      # `stop` sends TERM and returns; the processes exit (and are reaped)
      # afterwards. Wait for that with a deadline instead of a fixed sleep.
      Enum.each(pids, fn pid ->
        assert eventually(fn ->
                 not match?({_, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))
               end),
               "pid #{pid} still alive 5 s after stop"
      end)
    end
  end

  # Poll `fun` every 50 ms until it returns true or `timeout_ms` passes (B-29):
  # process start and exit are asynchronous, so fixed sleeps race under load.
  defp eventually(fun, timeout_ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    cond do
      fun.() -> true
      System.monotonic_time(:millisecond) >= deadline -> false
      true -> Process.sleep(50) && poll(fun, deadline)
    end
  end
end
