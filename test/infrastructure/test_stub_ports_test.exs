defmodule OpsCenter.Infrastructure.TestStubPortsTest do
  @moduledoc """
  B-53: Ansible test playbooks start HTTP stubs. A stub on a fixed port
  collides with the same stub in another quality gate on the same machine,
  so every stub binds port 0 and the playbook reads the port back.
  """
  use ExUnit.Case, async: true

  @dir Path.expand("../../infrastructure/tests", __DIR__)

  test "no test stub binds a fixed port" do
    offenders =
      for file <- Path.wildcard(Path.join(@dir, "*.yml")),
          line <- String.split(File.read!(file), "\n"),
          Regex.match?(~r/HTTPServer\(\(\s*"[^"]*",\s*[1-9]\d*\s*\)/, line) or
            Regex.match?(~r/127\.0\.0\.1:\d{4,5}\b/, line),
          do: "#{Path.basename(file)}: #{String.trim(line)}"

    assert offenders == [], "fixed stub ports:\n" <> Enum.join(offenders, "\n")
  end
end
