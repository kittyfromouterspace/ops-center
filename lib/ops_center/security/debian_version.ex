defmodule OpsCenter.Security.DebianVersion do
  @moduledoc """
  B-1434: Debian/Ubuntu version comparison, per Debian Policy §5.6.12.

  This decides whether an installed package is vulnerable, so a subtly wrong
  ordering silently mis-reports security state in BOTH directions. It is
  implemented here rather than shelled out to `dpkg --compare-versions` because
  the comparison happens centrally, against an inventory collected from four
  hosts — shelling out would mean a round trip per package per advisory.

  ## The format

      [epoch:]upstream_version[-debian_revision]

  Compared in that order: epoch numerically (absent means 0), then upstream,
  then revision (absent means "0"). Upstream and revision use the same
  algorithm.

  ## The part that trips people up

  Within upstream/revision, the string is walked in alternating runs:

    * a non-digit run, compared CHARACTER BY CHARACTER under a modified
      ordering — not plain lexicographic;
    * a digit run, compared NUMERICALLY, so "10" > "9" and leading zeroes are
      insignificant.

  The modified ordering is what makes `~` work:

      ~ sorts BEFORE end-of-string, which sorts before everything else,
      letters sort before non-letters.

  So `1.0~rc1 < 1.0`, which is the whole point of `~` and the reason a naive
  string compare marks pre-releases as newer than the release they precede.
  """

  @doc """
  Compare two Debian version strings.

  Returns `:lt`, `:eq` or `:gt`, in the same shape as `Version.compare/2`.
  """
  @spec compare(String.t(), String.t()) :: :lt | :eq | :gt
  def compare(a, b) when is_binary(a) and is_binary(b) do
    {ea, ua, ra} = split(a)
    {eb, ub, rb} = split(b)

    with :eq <- cmp_int(ea, eb),
         :eq <- cmp_part(ua, ub) do
      cmp_part(ra, rb)
    end
  end

  @doc """
  `true` when `installed` is strictly older than `fixed` — i.e. vulnerable.

  Named for the question actually being asked, so call sites read as intent
  rather than as an ordering puzzle.
  """
  @spec older?(String.t(), String.t()) :: boolean()
  def older?(installed, fixed), do: compare(installed, fixed) == :lt

  # [epoch:]upstream[-revision]. The revision is everything after the LAST
  # hyphen, because an upstream version may itself contain hyphens.
  defp split(version) do
    {epoch, rest} =
      case String.split(version, ":", parts: 2) do
        [e, r] -> if numeric?(e), do: {String.to_integer(e), r}, else: {0, version}
        [r] -> {0, r}
      end

    {upstream, revision} =
      case String.split(rest, "-") do
        [only] -> {only, "0"}
        parts -> {parts |> Enum.drop(-1) |> Enum.join("-"), List.last(parts)}
      end

    {epoch, upstream, revision}
  end

  defp numeric?(s), do: s != "" and String.match?(s, ~r/^\d+$/)

  defp cmp_int(a, b) when a < b, do: :lt
  defp cmp_int(a, b) when a > b, do: :gt
  defp cmp_int(_, _), do: :eq

  defp cmp_part(a, b), do: do_cmp(String.to_charlist(a), String.to_charlist(b))

  defp do_cmp([], []), do: :eq

  defp do_cmp(a, b) do
    {non_a, rest_a} = Enum.split_while(a, &(not digit?(&1)))
    {non_b, rest_b} = Enum.split_while(b, &(not digit?(&1)))

    case cmp_non_digit(non_a, non_b) do
      :eq ->
        {dig_a, tail_a} = Enum.split_while(rest_a, &digit?/1)
        {dig_b, tail_b} = Enum.split_while(rest_b, &digit?/1)

        case cmp_digits(dig_a, dig_b) do
          :eq -> do_cmp(tail_a, tail_b)
          other -> other
        end

      other ->
        other
    end
  end

  # Character-by-character under the modified ordering. Note `~` must be able to
  # beat END OF STRING, which is why an exhausted side is compared as order 0
  # rather than short-circuiting to :lt.
  defp cmp_non_digit([], []), do: :eq

  defp cmp_non_digit([ha | ta], [hb | tb]) do
    case cmp_int(order(ha), order(hb)) do
      :eq -> cmp_non_digit(ta, tb)
      other -> other
    end
  end

  defp cmp_non_digit([ha | _], []), do: cmp_int(order(ha), 0)
  defp cmp_non_digit([], [hb | _]), do: cmp_int(0, order(hb))

  # Leading zeroes are insignificant, so strip before comparing lengths.
  defp cmp_digits(a, b) do
    a = Enum.drop_while(a, &(&1 == ?0))
    b = Enum.drop_while(b, &(&1 == ?0))

    cond do
      length(a) > length(b) -> :gt
      length(a) < length(b) -> :lt
      true -> cmp_int_list(a, b)
    end
  end

  defp cmp_int_list([], []), do: :eq

  defp cmp_int_list([ha | ta], [hb | tb]) do
    case cmp_int(ha, hb) do
      :eq -> cmp_int_list(ta, tb)
      other -> other
    end
  end

  defp digit?(c), do: c >= ?0 and c <= ?9

  # `~` before everything including end-of-string (0); letters next; then all
  # other characters, offset above the letter range so they always sort after.
  defp order(?~), do: -1
  defp order(c) when (c >= ?a and c <= ?z) or (c >= ?A and c <= ?Z), do: c
  defp order(c), do: c + 256
end
