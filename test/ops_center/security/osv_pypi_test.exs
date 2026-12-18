defmodule OpsCenter.Security.OsvPypiTest do
  @moduledoc """
  B-1478 — PyPI advisories for the pip stack under /usr/local.

  The normalisation tests use the four real distributions on server4 whose
  on-disk spelling differs from their PyPI name. Those four are a quarter of
  that host's pip stack, and querying the on-disk form returns `{"vulns": []}`
  for every one — not because they are clean, but because no such project
  exists on PyPI. Skipping this step would report a permanently clean quarter
  of the Patroni runtime with total confidence.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Security.OsvPypi

  describe "normalize_name/1 — PEP 503" do
    test "the four real cases from server4 that actually differ" do
      assert OsvPypi.normalize_name("charset_normalizer") == "charset-normalizer"
      assert OsvPypi.normalize_name("psycopg2_binary") == "psycopg2-binary"
      assert OsvPypi.normalize_name("py_consul") == "py-consul"
      assert OsvPypi.normalize_name("python_dateutil") == "python-dateutil"
    end

    test "names already normalised are unchanged" do
      for name <- ~w(urllib3 patroni requests certifi psutil pysyncobj six wcwidth ydiff idna) do
        assert OsvPypi.normalize_name(name) == name
      end
    end

    test "runs of separators collapse to a single hyphen" do
      assert OsvPypi.normalize_name("ruamel.yaml.clib") == "ruamel-yaml-clib"
      assert OsvPypi.normalize_name("foo__bar") == "foo-bar"
      assert OsvPypi.normalize_name("a-_.b") == "a-b"
    end

    test "case is folded" do
      assert OsvPypi.normalize_name("PyYAML") == "pyyaml"
      assert OsvPypi.normalize_name("Jinja2") == "jinja2"
    end
  end

  describe "collect_hits/2 — positional zip" do
    test "keeps only affected distributions, preserving both name forms" do
      chunk = [{"urllib3", "2.7.0"}, {"psycopg2_binary", "2.9.12"}]

      results = [
        %{"vulns" => []},
        %{"vulns" => [%{"id" => "GHSA-aaaa-bbbb-cccc"}, %{"id" => "PYSEC-2026-1"}]}
      ]

      assert [hit] = OsvPypi.collect_hits(chunk, results)
      assert hit.name == "psycopg2_binary"
      assert hit.normalized_name == "psycopg2-binary"
      assert hit.version == "2.9.12"
      assert hit.advisory_ids == ["GHSA-aaaa-bbbb-cccc", "PYSEC-2026-1"]
    end

    test "the zip does not drift — advisories stay with their own package" do
      # A one-off drift attributes a package's advisories to its neighbour: a
      # wrong answer that still looks entirely plausible.
      chunk = [{"a", "1.0"}, {"b", "2.0"}, {"c", "3.0"}]

      results = [
        %{"vulns" => []},
        %{"vulns" => [%{"id" => "B-ONLY"}]},
        %{"vulns" => []}
      ]

      assert [hit] = OsvPypi.collect_hits(chunk, results)
      assert hit.name == "b"
      assert hit.version == "2.0"
      assert hit.advisory_ids == ["B-ONLY"]
    end

    test "a missing vulns key is treated as clean, not as a crash" do
      assert OsvPypi.collect_hits([{"a", "1.0"}], [%{}]) == []
    end

    test "advisory entries without an id are dropped rather than nil-filled" do
      chunk = [{"a", "1.0"}]
      results = [%{"vulns" => [%{"id" => "REAL"}, %{"no_id" => true}]}]

      assert [hit] = OsvPypi.collect_hits(chunk, results)
      assert hit.advisory_ids == ["REAL"]
    end

    test "an all-clean batch produces no hits" do
      chunk = [{"a", "1.0"}, {"b", "2.0"}]
      results = [%{"vulns" => []}, %{"vulns" => []}]
      assert OsvPypi.collect_hits(chunk, results) == []
    end
  end

  describe "advisories/1" do
    test "an empty inventory needs no network call" do
      assert OsvPypi.advisories([]) == {:ok, []}
    end
  end
end
