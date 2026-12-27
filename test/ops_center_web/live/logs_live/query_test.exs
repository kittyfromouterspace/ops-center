defmodule OpsCenterWeb.LogsLive.QueryTest do
  @moduledoc """
  B-5398 parity: a member-scoped user's log queries stay inside their
  missions' services, whatever they type into the LogsQL search, the
  service or the host filter.
  """

  use ExUnit.Case, async: true

  alias OpsCenterWeb.LogsLive.Query

  @base %{level: "all", service: "all", host: "all", search: ""}
  @scope "((service:demo OR app_name:demo))"

  defp build(filters, allowed), do: Query.build(Map.merge(@base, filters), allowed)

  describe "a fleet operator (:all)" do
    test "gets the query as typed" do
      assert build(%{}, :all) == {:ok, "*"}
      assert build(%{search: "error OR panic"}, :all) == {:ok, "error OR panic"}
      assert build(%{search: "* | stats count()"}, :all) == {:ok, "* | stats count()"}
    end
  end

  describe "a scoped user" do
    test "with no filters sees only their services" do
      assert build(%{}, ["demo"]) == {:ok, @scope}
    end

    test "with no services sees nothing rather than everything" do
      assert {:error, _} = build(%{}, [])
    end

    test "an OR in the search cannot leave the scope" do
      assert {:ok, q} = build(%{search: "x OR service:other"}, ["demo"])
      assert q == "#{@scope} AND (x OR service:other)"
    end

    test "a closing bracket cannot leave the scope" do
      assert {:error, msg} = build(%{search: "x) OR (service:other"}, ["demo"])
      assert msg =~ "bracket"
      assert {:error, _} = build(%{search: "x)"}, ["demo"])
    end

    test "a pipe is refused, a quoted one is fine" do
      assert {:error, msg} = build(%{search: "* | union (service:other)"}, ["demo"])
      assert msg =~ "|"
      assert {:ok, _} = build(%{search: ~S["a | b"]}, ["demo"])
    end

    test "quotes are honoured, escapes included" do
      assert {:ok, _} = build(%{search: ~S|"x) OR (y"|}, ["demo"])
      assert {:error, _} = build(%{search: ~S|"x\") OR (service:other"|}, ["demo"])
      assert {:error, _} = build(%{search: ~S|"unterminated|}, ["demo"])
    end

    test "a service outside their list is refused" do
      assert {:error, _} = build(%{service: "other"}, ["demo"])

      assert build(%{service: "demo"}, ["demo"]) ==
               {:ok, "#{@scope} AND ((service:demo OR app_name:demo))"}
    end

    test "a forged host value cannot leave the scope" do
      assert {:error, _} = build(%{host: "x) OR (service:other"}, ["demo"])
      assert {:ok, q} = build(%{host: "server1"}, ["demo"])
      assert String.starts_with?(q, @scope <> " AND (")
    end

    test "a forged level is refused" do
      assert {:error, _} = build(%{level: "info OR service:other"}, ["demo"])
      assert {:ok, _} = build(%{level: "error"}, ["demo"])
    end
  end
end
