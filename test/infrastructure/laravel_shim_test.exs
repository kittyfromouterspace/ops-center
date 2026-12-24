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
  @nginx Path.join(@dir, "laravel-nginx.conf")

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

  test "app workers are declared background processes, not shim loops (B-46)" do
    body = File.read!(@shim)
    refute body =~ ~r/^[^#]*keep_running[^\n]*(horizon|queue:work|schedule:work)/m
    refute body =~ ~r/^[^#]*horizon:terminate/m
    assert body =~ "set_process"
  end

  test "stop ends every loop the shim starts" do
    body = File.read!(@shim)
    started = ~r/keep_running (\/run\/[\w.-]+\.pid)/ |> Regex.scan(body) |> Enum.map(&List.last/1)
    # B-46: only the runtime loops (heartbeat, metrics) stay in the shim; app
    # workers are declared background processes.
    assert length(started) >= 2

    [_, stop] = String.split(body, ~r/^  stop\)$/m, parts: 2)
    for pidfile <- started, do: assert(stop =~ pidfile, "stop does not end #{pidfile}")
  end

  test "the scheduler is a command cron, not a loop in every replica (B-44)" do
    body = File.read!(@shim)
    refute body =~ "schedule:work"
    assert body =~ "schedule:run"
  end

  describe "reference nginx.conf (B-5175)" do
    test "tells PHP every request is https, after the fastcgi_params include" do
      body = File.read!(@nginx)
      [_, after_include] = String.split(body, "include /etc/nginx/fastcgi_params;", parts: 2)
      assert after_include =~ ~r/^\s*fastcgi_param HTTPS on;/m
    end

    test "takes the client address from X-Forwarded-For, only from the internal ranges" do
      body = File.read!(@nginx)
      trusted = Regex.scan(~r/^\s*set_real_ip_from\s+(\S+);/m, body, capture: :all_but_first)

      assert List.flatten(trusted) == ["172.20.0.0/16", "10.80.0.0/16"]
      assert body =~ ~r/^\s*real_ip_header X-Forwarded-For;/m
      assert body =~ ~r/^\s*real_ip_recursive on;/m
    end

    test "matches the shim: project port, public root, fpm on 127.0.0.1:9000, dotfiles denied" do
      body = File.read!(@nginx)
      assert body =~ "listen 0.0.0.0:8080"
      assert body =~ "root /opt/app/public;"
      assert body =~ "fastcgi_pass 127.0.0.1:9000;"
      assert body =~ ~r/location ~ \/\\\.\(\?!well-known\)/
    end

    test "the shim header points to it" do
      assert File.read!(@shim) =~ "laravel-nginx.conf"
    end

    @tag :nginx
    test "nginx accepts it" do
      case System.find_executable("nginx") do
        nil ->
          :ok

        nginx ->
          tmp = Path.join(System.tmp_dir!(), "b5175-#{System.unique_integer([:positive])}")
          File.mkdir_p!(tmp)

          conf =
            @nginx
            |> File.read!()
            |> String.replace("/run/nginx.pid", Path.join(tmp, "nginx.pid"))

          path = Path.join(tmp, "nginx.conf")
          File.write!(path, conf)
          {out, code} = System.cmd(nginx, ["-t", "-c", path, "-p", tmp], stderr_to_stdout: true)
          File.rm_rf!(tmp)
          if code != 0 and not (out =~ "Permission denied"), do: flunk(out)
      end
    end
  end
end
