defmodule OpsCenter.Infrastructure.LaravelShimTest do
  @moduledoc """
  The Laravel reference shim must match what the host agent actually calls
  (Fusebox `generic_restart_cmd`): `bin/<app> stop|daemon`, a separate
  executable `bin/prestart`, `sh bin/migrate`, a live pid in /run/app.pid.
  """
  use ExUnit.Case, async: true

  @dir Path.expand("../../infrastructure/firecracker_image/files/shim-examples", __DIR__)
  @shim Path.join(@dir, "laravel.sh")
  @prestart Path.join(@dir, "laravel-prestart.sh")
  @migrate Path.join(@dir, "laravel-migrate.sh")

  test "the shim and its helper files are valid sh" do
    for file <- [@shim, @prestart, @migrate] do
      assert {_, 0} = System.cmd("sh", ["-n", file], stderr_to_stdout: true),
             "#{file} does not parse"
    end
  end

  test "bin/prestart and bin/migrate helpers hand over to the shim" do
    for {file, sub} <- [{@prestart, "prestart"}, {@migrate, "migrate"}] do
      body = File.read!(file)
      assert body =~ ~r/^#!\/bin\/sh/
      assert body =~ ~r/^APP=\w+$/m
      assert body =~ ~r/exec \/opt\/app\/bin\/"\$APP" #{sub}/
      refute body =~ ~r/^[^#]*</m
    end
  end

  test "daemon re-enters under the runtime so every process gets the bundle once" do
    body = File.read!(@shim)
    assert body =~ "vendor/bin/opscenter-runtime-exec"
    assert body =~ ~r/opscenter-runtime-exec sh "\$0" services/
  end

  test "fpm uses the project's pool config (clear_env = no lives there)" do
    assert File.read!(@shim) =~ "php-fpm --nodaemonize --fpm-config /opt/app/php-fpm.conf"
  end

  # B-5158: the guest's PHP follows the project's .tool-versions pin; fusebox
  # links php-fpm to the installed php-fpmNN.
  test "fpm is started without a version suffix" do
    refute File.read!(@shim) =~ ~r/php-fpm\d/
  end

  test "heartbeat and metrics run next to the workers" do
    body = File.read!(@shim)
    assert body =~ "artisan opscenter:heartbeat"
    assert body =~ "artisan opscenter:metrics"
  end

  test "no config:cache: it would write every secret to disk" do
    refute File.read!(@shim) =~ ~r/^[^#]*config:cache/m
  end

  test "stop ends every loop the shim starts" do
    body = File.read!(@shim)
    started = ~r/keep_running (\/run\/[\w.-]+\.pid)/ |> Regex.scan(body) |> Enum.map(&List.last/1)
    assert length(started) >= 4

    [_, stop] = String.split(body, ~r/^  stop\)$/m, parts: 2)
    for pidfile <- started, do: assert(stop =~ pidfile, "stop does not end #{pidfile}")
  end
end
