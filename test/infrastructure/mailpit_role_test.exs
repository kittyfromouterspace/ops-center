defmodule OpsCenter.Infrastructure.MailpitRoleTest do
  @moduledoc """
  B-25: static checks on the Mailpit host service (test-mail catcher for
  guests) and its wiring into site.yml.
  """
  use ExUnit.Case, async: true

  @role Path.expand("../../infrastructure/roles/mailpit", __DIR__)
  @defaults Path.join(@role, "defaults/main.yml")
  @tasks Path.join(@role, "tasks/main.yml")
  @retire Path.join(@role, "tasks/retire.yml")
  @handlers Path.join(@role, "handlers/main.yml")
  @quadlet Path.join(@role, "templates/mailpit.container.j2")
  @frontend Path.join(@role, "templates/mailpit-haproxy.cfg.j2")
  @site Path.expand("../../infrastructure/playbooks/site.yml", __DIR__)

  defp defaults, do: YamlElixir.read_from_file!(@defaults)
  defp quadlet, do: File.read!(@quadlet)
  defp frontend, do: File.read!(@frontend)

  defp task(file, name) do
    file |> YamlElixir.read_from_file!() |> Enum.find(&(&1["name"] == name))
  end

  test "opt-in: off unless the inventory enables it" do
    assert defaults()["mailpit_enabled"] == false
  end

  # A moving tag would change what runs on the next role run, unreviewed.
  test "the image is pinned by tag and digest" do
    assert defaults()["mailpit_image"] =~
             ~r|^docker\.io/axllent/mailpit:v\d+\.\d+\.\d+@sha256:[0-9a-f]{64}$|
  end

  test "retention: 1000 messages, 7 days" do
    assert defaults()["mailpit_max_messages"] == 1000
    assert defaults()["mailpit_max_age"] == "7d"
    assert quadlet() =~ "MP_MAX_MESSAGES={{ mailpit_max_messages }}"
    assert quadlet() =~ "MP_MAX_AGE={{ mailpit_max_age }}"
  end

  # Guests reach SMTP through the HAProxy frontend; the container itself only
  # listens on the bridge gateway's direct port. The UI is loopback only: it
  # shows every caught mail and has no sign-in of its own by default.
  test "SMTP on the bridge direct port, UI and API on loopback only" do
    assert quadlet() =~ "MP_SMTP_BIND_ADDR={{ fc_bridge_ip }}:{{ mailpit_direct_smtp_port }}"
    assert quadlet() =~ "MP_UI_BIND_ADDR=127.0.0.1:{{ mailpit_ui_port }}"
    refute quadlet() =~ "0.0.0.0"
    refute quadlet() =~ "[::]"
    assert defaults()["mailpit_direct_smtp_port"] == 1026
    assert defaults()["mailpit_smtp_port"] == 1025
  end

  test "apps keep their SMTP credentials: any login is accepted" do
    assert quadlet() =~ "MP_SMTP_AUTH_ACCEPT_ANY=true"
    assert quadlet() =~ "MP_SMTP_AUTH_ALLOW_INSECURE=true"
  end

  test "the container uses the host network and keeps its database" do
    assert quadlet() =~ ~r/^Network=host$/m
    assert quadlet() =~ "Volume={{ mailpit_data_dir }}:/data:Z"
    assert quadlet() =~ "MP_DATABASE=/data/mailpit.db"
  end

  test "only the Mailpit host runs the container; every compute host gets the frontend" do
    assert defaults()["mailpit_host"] == "{{ groups['compute'] | first }}"

    for name <- ["Pull the Mailpit image", "Create the Mailpit quadlet", "Start Mailpit"] do
      t = task(@tasks, name)
      assert t, "missing task #{name}"
      assert t["when"] == "inventory_hostname == mailpit_host"
    end

    t = task(@tasks, "Deploy the Mailpit SMTP frontend")
    assert t["ansible.builtin.template"]["dest"] == "/etc/haproxy/services.d/mailpit.cfg"
    refute Map.has_key?(t, "when")
    assert t["notify"] == "Reassemble and reload haproxy"
  end

  test "the frontend binds the local gateway and targets the Mailpit host's direct port" do
    assert frontend() =~ "bind {{ fc_bridge_ip }}:{{ mailpit_smtp_port }}"
    assert frontend() =~ "mode tcp"

    assert frontend() =~
             "server mailpit {{ hostvars[mailpit_host]['fc_bridge_ip'] }}:{{ mailpit_direct_smtp_port }} check"
  end

  test "haproxy reloads through fusebox's reassembly" do
    h =
      @handlers
      |> YamlElixir.read_from_file!()
      |> Enum.find(&(&1["name"] == "Reassemble and reload haproxy"))

    assert h["ansible.builtin.command"] =~ "Fusebox.HAProxy.assemble_and_reload()"
  end

  test "retirement removes the unit and the frontend and keeps the mail" do
    retire = File.read!(@retire)
    assert retire =~ "/etc/containers/systemd/{{ mailpit_container_name }}.container"
    assert retire =~ "/etc/haproxy/services.d/mailpit.cfg"
    refute retire =~ "mailpit_data_dir"
    assert task(@tasks, "Retire Mailpit on this host")["when"] == "not (mailpit_enabled | bool)"
  end

  test "site.yml runs the role on compute hosts with tag mailpit" do
    play =
      @site
      |> YamlElixir.read_from_file!()
      |> Enum.find(fn p -> "mailpit" in List.wrap(p["roles"]) end)

    assert play, "no play applies the mailpit role"
    assert play["hosts"] == "compute"
    assert "mailpit" in play["tags"]
  end
end
