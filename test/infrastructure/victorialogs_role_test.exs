defmodule OpsCenter.Infrastructure.VictoriaLogsRoleTest do
  @moduledoc """
  Static checks on the victorialogs role's syslog plumbing.
  """
  use ExUnit.Case, async: true

  @tasks Path.expand("../../infrastructure/roles/victorialogs/tasks/main.yml", __DIR__)

  defp tasks, do: YamlElixir.read_from_file!(@tasks)

  defp whens(task), do: task |> Map.get("when", []) |> List.wrap() |> Enum.map(&to_string/1)

  # A dry run (--check) on a host without rsyslog only simulates the install;
  # every task that needs rsyslog's files or unit then failed ("Destination
  # /etc/rsyslog.conf does not exist", seen on a fresh db voter).
  test "tasks that need rsyslog are skipped in check mode while its install is only simulated" do
    install = Enum.find(tasks(), &(&1["name"] == "Ensure rsyslog is installed"))
    assert install["register"] == "_rsyslog_pkg"

    needs_rsyslog =
      Enum.filter(tasks(), fn t ->
        dest = get_in(t, ["template", "dest"]) || get_in(t, ["lineinfile", "path"]) || ""
        String.starts_with?(dest, "/etc/rsyslog") or get_in(t, ["systemd", "name"]) == "rsyslog"
      end)

    assert length(needs_rsyslog) >= 6

    for t <- needs_rsyslog do
      assert "not (ansible_check_mode and _rsyslog_pkg is changed)" in whens(t),
             "#{t["name"]} is not guarded"
    end
  end

  # The version check only reads; skipped in --check it left an empty stdout,
  # which the download condition read as "wrong version", and the dry run
  # failed extracting a tarball it never downloaded.
  test "the installed-version check runs in check mode too" do
    block = Enum.find(tasks(), &(&1["name"] == "VictoriaLogs local daemon + local forward"))
    check = Enum.find(block["block"], &(&1["name"] == "Check installed version"))
    assert check["check_mode"] == false
  end
end
