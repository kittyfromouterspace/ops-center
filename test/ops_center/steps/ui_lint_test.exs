defmodule OpsCenter.Steps.UiLintTest do
  @moduledoc """
  B-5403: the ui_lint ratchet. Pages use the shared components; raw tables,
  buttons, badges, `Calendar.strftime` and text below 12px may only go down.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Steps.UiLint

  @moduletag :tmp_dir

  defp setup_repo(dir, files, allow) do
    for {path, body} <- files do
      full = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, body)
    end

    if allow, do: File.write!(Path.join(dir, ".ui-lint-allow"), allow)
    [cwd: dir, roots: ["lib/web"]]
  end

  @page """
  <table class="table"><tr><td>x</td></tr></table>
  <button class="btn btn-sm">Go</button>
  <span class="badge badge-info">info</span>
  <span class="text-[0.55rem]">tiny</span>
  <span class="text-[10px]">tiny</span>
  {Calendar.strftime(@at, "%H:%M")}
  """

  test "counts each rule per file", %{tmp_dir: dir} do
    opts = setup_repo(dir, %{"lib/web/page.ex" => @page}, nil)

    assert UiLint.counts(opts) == %{
             {"lib/web/page.ex", "raw_table"} => 1,
             {"lib/web/page.ex", "raw_button"} => 1,
             {"lib/web/page.ex", "raw_badge"} => 1,
             {"lib/web/page.ex", "small_text"} => 2,
             {"lib/web/page.ex", "strftime"} => 1
           }
  end

  test "a new file must start clean", %{tmp_dir: dir} do
    opts = setup_repo(dir, %{"lib/web/new.ex" => ~s(<table class="x"></table>)}, "")

    assert %{status: :error, output: out} = UiLint.run(opts)
    assert out =~ "lib/web/new.ex"
    assert out =~ "raw_table"
  end

  test "a count above the allowance fails", %{tmp_dir: dir} do
    allow = "lib/web/page.ex raw_table 0\nlib/web/page.ex raw_button 1\n"
    page = ~s(<table></table>\n<button class="btn">a</button>)
    opts = setup_repo(dir, %{"lib/web/page.ex" => page}, allow)

    assert %{status: :error, output: out} = UiLint.run(opts)
    assert out =~ "lib/web/page.ex raw_table: 1 (allowed 0)"
  end

  test "an equal or lower count passes and says what to lower", %{tmp_dir: dir} do
    allow = "lib/web/page.ex raw_table 3\n"
    opts = setup_repo(dir, %{"lib/web/page.ex" => "<table></table>"}, allow)

    assert %{status: :ok, output: out} = UiLint.run(opts)
    assert out =~ "lower"
    assert out =~ "lib/web/page.ex raw_table 3 -> 1"
  end

  test "fix lowers the allowance to the current counts, never raises it", %{tmp_dir: dir} do
    allow = "lib/web/page.ex raw_table 3\nlib/web/page.ex raw_button 0\n"
    page = ~s(<table></table>\n<button class="btn">a</button>)
    opts = setup_repo(dir, %{"lib/web/page.ex" => page}, allow)

    UiLint.fix(opts)

    allow = File.read!(Path.join(dir, ".ui-lint-allow"))
    assert allow =~ "lib/web/page.ex raw_table 1"
    # raw_button stays at 0 (a zero line is dropped), it is not raised to 1.
    refute allow =~ "raw_button"
    assert %{status: :error} = UiLint.run(opts)
  end

  test "fix keeps the comment lines at the top of the file", %{tmp_dir: dir} do
    allow =
      "# ui_lint ratchet: counts may only go down.\n# second line\nlib/web/page.ex raw_table 3\n"

    opts = setup_repo(dir, %{"lib/web/page.ex" => "<table></table>"}, allow)

    UiLint.fix(opts)

    assert File.read!(Path.join(dir, ".ui-lint-allow")) ==
             "# ui_lint ratchet: counts may only go down.\n# second line\nlib/web/page.ex raw_table 1\n"
  end

  test "the real allowance matches the tree", _ctx do
    assert %{status: :ok} = UiLint.run(cwd: File.cwd!())
  end
end
