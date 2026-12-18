defmodule OpsCenter.Edge.CloudflareRanges do
  @moduledoc """
  B-2203: the pure half of keeping HAProxy's Cloudflare edge list current.

  B-2176 made `ft_https` delete `CF-Connecting-IP` unless the TCP peer is in
  the list file. The list is only right while it matches what Cloudflare
  publishes. A range Cloudflare adds and we do not list fails SAFE for security
  (the header is dropped) but not for users: example_app then sees the edge
  address as the client, so everyone behind that edge shares one rate-limit
  bucket. `OpsCenter.Jobs.CloudflareRangesRefresh` fetches the published list
  and applies it. Everything here decides, and nothing here touches a host.

  ## The guards, and which direction each one protects

  An ADDED range is the risky direction for security: it lets that range claim
  any client address. A REMOVED range is the risky direction for users: real
  Cloudflare traffic from it loses the header. So the published list is refused
  when:

    * the API does not report `success`, or an entry is not a CIDR;
    * a prefix is broader than any Cloudflare range could be (IPv4 shorter than
      /8, IPv6 shorter than /16). `0.0.0.0/0` would trust everyone;
    * there are fewer than 5 IPv4 or 3 IPv6 ranges, or more than 100 in
      total. A truncated or garbage response looks like this;
    * it would remove more than max(2, 25%) of the ranges in force now.

  A refusal changes nothing, and the job raises it again on every run until a
  run succeeds.
  """

  import Bitwise

  @api_url "https://api.cloudflare.com/client/v4/ips"

  @min_v4_prefix 8
  @min_v6_prefix 16
  @min_v4 5
  @min_v6 3
  @max_total 100
  @min_removal_allowance 2

  @typedoc "A range as written, e.g. \"173.245.48.0/20\"."
  @type cidr :: String.t()

  @doc "Where Cloudflare publishes its edge ranges (JSON, no auth)."
  @spec api_url() :: String.t()
  def api_url, do: @api_url

  @doc """
  The ranges in a decoded `/client/v4/ips` response, validated as one list.

  IPv4 first, then IPv6, each in the order published.
  """
  @spec from_api(term()) :: {:ok, [cidr()]} | {:error, term()}
  def from_api(%{"success" => true, "result" => %{"ipv4_cidrs" => v4, "ipv6_cidrs" => v6}})
      when is_list(v4) and is_list(v6) do
    with {:ok, v4} <- normalise_all(v4, :inet),
         {:ok, v6} <- normalise_all(v6, :inet6),
         :ok <- check_counts(v4, v6) do
      {:ok, v4 ++ v6}
    end
  end

  def from_api(%{"success" => false} = body), do: {:error, {:api_failed, Map.get(body, "errors")}}
  def from_api(_body), do: {:error, :unexpected_response}

  @doc """
  The ranges in a list file as HAProxy reads it: one per line; blank lines and
  `#` comments ignored. Any other line that is not a range makes the whole file
  unreadable, because guessing what a host enforces is how a guard is bypassed.
  """
  @spec parse_list_file(String.t()) :: {:ok, [cidr()]} | {:error, term()}
  def parse_list_file(content) when is_binary(content) do
    content
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
    |> normalise_all(:any)
  end

  @doc """
  The entries of one ACL as `show acl <file>` prints them: `0x<ref> <value>`
  per line.
  """
  @spec parse_show_acl_entries(String.t()) :: {:ok, [cidr()]} | {:error, term()}
  def parse_show_acl_entries(output) when is_binary(output) do
    output
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce_while({:ok, []}, fn line, {:ok, acc} ->
      case String.split(line, " ", parts: 2) do
        ["0x" <> _ref, value] -> {:cont, {:ok, [String.trim(value) | acc]}}
        _ -> {:halt, {:error, {:unexpected_acl_line, line}}}
      end
    end)
    |> case do
      {:ok, values} -> values |> Enum.reverse() |> normalise_all(:any)
      error -> error
    end
  end

  @doc """
  The file path of the Cloudflare list as this host's HAProxy loaded it, from
  `show acl` (no argument). `nil` when no loaded ACL file is named
  `basename`, meaning this host does not enforce the list and is not ours to
  update. Inferred from the running process rather than declared (§38): a
  build host's proxy and a host that has not had B-2176 applied both answer
  `nil`.
  """
  @spec loaded_path(String.t(), String.t()) :: String.t() | nil
  def loaded_path(show_acl_output, basename \\ "cloudflare-ips.lst") do
    ~r/^\d+ \(([^)]+)\)/m
    |> Regex.scan(show_acl_output, capture: :all_but_first)
    |> List.flatten()
    |> Enum.find(&(Path.basename(&1) == basename))
  end

  @doc """
  What to do with a host whose ACL holds `current` (what it enforces now), given
  the validated `published` list.

  Ranges compare as networks, not strings, so `2400:CB00::/32` and
  `2400:cb00::/32` are the same range.
  """
  @spec decide([cidr()], [cidr()]) ::
          :unchanged
          | {:apply, %{added: [cidr()], removed: [cidr()]}}
          | {:refuse, {:too_many_removed, [cidr()], non_neg_integer()}}
  def decide(current, published) do
    current_keys = MapSet.new(current, &key!/1)
    published_keys = MapSet.new(published, &key!/1)

    added = Enum.reject(published, &MapSet.member?(current_keys, key!(&1)))
    removed = Enum.reject(current, &MapSet.member?(published_keys, key!(&1)))
    allowance = removal_allowance(length(current))

    cond do
      added == [] and removed == [] -> :unchanged
      length(removed) > allowance -> {:refuse, {:too_many_removed, removed, allowance}}
      true -> {:apply, %{added: added, removed: removed}}
    end
  end

  @doc "How many ranges one run may remove from a list of `n`: max(2, 25%)."
  @spec removal_allowance(non_neg_integer()) :: non_neg_integer()
  def removal_allowance(n), do: max(@min_removal_allowance, div(n, 4))

  @doc "Whether two lists hold the same networks, order and case aside."
  @spec same?([cidr()], [cidr()]) :: boolean()
  def same?(a, b), do: MapSet.new(a, &key!/1) == MapSet.new(b, &key!/1)

  @doc "The list file's content: one range per line."
  @spec render([cidr()]) :: String.t()
  def render(cidrs), do: Enum.map_join(cidrs, "", &(&1 <> "\n"))

  @doc """
  Whether an IPv4 address falls inside any of the given ranges.

  B-3225: used as a guard so an edge_scan can never name a Cloudflare edge as
  `source_ip` when the client header is missing. A malformed range or address
  is simply not a match — a guard must fail closed, not raise.
  """
  @spec contains?([cidr()], String.t()) :: boolean()
  def contains?(cidrs, ip) when is_binary(ip) do
    case :inet.parse_address(String.to_charlist(ip)) do
      {:ok, addr} -> Enum.any?(cidrs, &in_range?(addr, &1))
      _ -> false
    end
  end

  def contains?(_, _), do: false

  defp in_range?({a, b, c, d}, cidr) when is_binary(cidr) do
    with [base, len] <- String.split(cidr, "/", parts: 2),
         {:ok, {w, x, y, z}} <- :inet.parse_address(String.to_charlist(base)),
         {bits, ""} <- Integer.parse(len),
         true <- bits in 0..32 do
      value = a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d
      network = w <<< 24 ||| x <<< 16 ||| y <<< 8 ||| z
      mask = if bits == 0, do: 0, else: 0xFFFFFFFF <<< (32 - bits) &&& 0xFFFFFFFF
      (value &&& mask) == (network &&& mask)
    else
      _ -> false
    end
  end

  defp in_range?(_, _), do: false

  # ── CIDR handling ─────────────────────────────────────────────────────────

  defp normalise_all(entries, family) do
    entries
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case normalise(entry, family) do
        {:ok, cidr} -> {:cont, {:ok, [cidr | acc]}}
        {:error, reason} -> {:halt, {:error, {:invalid_range, entry, reason}}}
      end
    end)
    |> case do
      {:ok, cidrs} -> {:ok, Enum.reverse(cidrs)}
      error -> error
    end
  end

  # A range is kept as written (trimmed, lowercased) once it parses, has a
  # prefix length that fits its family, no host bits set, and is not broader
  # than the family's floor.
  defp normalise(entry, family) when is_binary(entry) do
    cidr = entry |> String.trim() |> String.downcase()

    with [addr, len] <- String.split(cidr, "/", parts: 2),
         {len, ""} <- Integer.parse(len),
         {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(addr)),
         :ok <- check_family(ip, family),
         :ok <- check_prefix(ip, len),
         :ok <- check_network(ip, len) do
      {:ok, cidr}
    else
      {:error, reason} when is_atom(reason) or is_tuple(reason) -> {:error, reason}
      _ -> {:error, :not_a_cidr}
    end
  end

  defp normalise(_entry, _family), do: {:error, :not_a_string}

  defp check_family(ip, :inet) when tuple_size(ip) == 4, do: :ok
  defp check_family(ip, :inet6) when tuple_size(ip) == 8, do: :ok
  defp check_family(_ip, :any), do: :ok
  defp check_family(_ip, _family), do: {:error, :wrong_family}

  defp check_prefix(ip, len) when tuple_size(ip) == 4 and len in @min_v4_prefix..32, do: :ok
  defp check_prefix(ip, len) when tuple_size(ip) == 8 and len in @min_v6_prefix..128, do: :ok
  defp check_prefix(_ip, _len), do: {:error, :prefix_too_broad_or_invalid}

  defp check_network(ip, len) do
    bits = if tuple_size(ip) == 4, do: 32, else: 128
    host_mask = (1 <<< (bits - len)) - 1
    if band(to_integer(ip), host_mask) == 0, do: :ok, else: {:error, :host_bits_set}
  end

  defp check_counts(v4, v6) do
    cond do
      length(v4) < @min_v4 -> {:error, {:too_few, :ipv4, length(v4)}}
      length(v6) < @min_v6 -> {:error, {:too_few, :ipv6, length(v6)}}
      length(v4) + length(v6) > @max_total -> {:error, {:too_many, length(v4) + length(v6)}}
      true -> :ok
    end
  end

  # The network a range denotes, for comparison: {family_size, integer, len}.
  defp key!(cidr) do
    [addr, len] = String.split(cidr, "/", parts: 2)
    {:ok, ip} = :inet.parse_strict_address(String.to_charlist(addr))
    {tuple_size(ip), to_integer(ip), String.to_integer(len)}
  end

  defp to_integer({a, b, c, d}), do: (a <<< 24) + (b <<< 16) + (c <<< 8) + d

  defp to_integer(ip) when tuple_size(ip) == 8 do
    ip |> Tuple.to_list() |> Enum.reduce(0, fn part, acc -> (acc <<< 16) + part end)
  end
end
