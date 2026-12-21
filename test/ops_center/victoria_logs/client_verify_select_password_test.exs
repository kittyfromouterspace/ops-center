defmodule OpsCenter.VictoriaLogs.ClientVerifySelectPasswordTest do
  @moduledoc "B-5113: a select password is checked against the store's authenticated listener."
  use ExUnit.Case, async: false

  alias OpsCenter.VictoriaLogs.Client

  setup do
    prev = Application.get_env(:ops_center, :victorialogs_http_opts)
    Application.put_env(:ops_center, :victorialogs_http_opts, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :victorialogs_http_opts, prev),
        else: Application.delete_env(:ops_center, :victorialogs_http_opts)
    end)
  end

  test "the store accepting the password is :ok, and the request used basic auth on a select path" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert ["Basic " <> creds] = Plug.Conn.get_req_header(conn, "authorization")
      assert Base.decode64!(creds) == "ops_center:good-pw"
      assert String.starts_with?(conn.request_path, "/select/")
      Plug.Conn.send_resp(conn, 200, "")
    end)

    assert Client.verify_select_password("good-pw") == :ok
  end

  test "401 from the store is :rejected" do
    Req.Test.stub(__MODULE__, fn conn -> Plug.Conn.send_resp(conn, 401, "Unauthorized") end)
    assert Client.verify_select_password("bad-pw") == {:error, :rejected}
  end

  test "anything else is reported as the store being unavailable" do
    Req.Test.stub(__MODULE__, fn conn -> Plug.Conn.send_resp(conn, 503, "busy") end)
    assert {:error, {:store_unavailable, 503}} = Client.verify_select_password("pw")
  end
end
