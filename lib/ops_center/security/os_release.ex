defmodule OpsCenter.Security.OsRelease do
  @moduledoc """
  B-2728: the one place a host's `/etc/os-release` becomes a distro.

  Hosts report their release in two shapes: string keys from
  `host_facts_reporter` (`"codename"`, `"version_id"`, optionally `"id"` or
  `"name"`) and atom keys from the fusebox RPC (`:codename`, `:version_id`,
  optionally `:distro`). This module turns either into

      %{"name" => "debian" | "ubuntu", "version_id" => ..., "codename" => ...}

  and the host scan routes advisory feeds on `"name"`.

  ## Fails closed

  Two failure modes here would produce a confidently clean host:

    * an unknown distro silently checked against the wrong feed, and
    * a missing codename "defaulted" to some release.

  Both are errors. A report without a name is inferred ONLY from a codename
  this module knows (older reporters and fusebox versions sent no name, and the
  existing fleet must keep scanning across the upgrade).
  """

  @supported ~w(debian ubuntu)

  # Codenames a nameless report may be inferred from. Adding a release here is a
  # deliberate act; anything else is `:unknown_distro`.
  @ubuntu_codenames ~w(jammy noble oracular plucky questing resolute)
  @debian_codenames ~w(bookworm trixie forky)

  @type normalized :: %{String.t() => String.t() | nil}

  @doc "Normalise a reported os_release map. See the moduledoc."
  @spec normalize(map() | nil) :: {:ok, normalized()} | {:error, term()}
  def normalize(raw) when is_map(raw) do
    name = pick(raw, ["id", "ID", "distro", "name"], [:distro, :id, :name])
    codename = pick(raw, ["codename", "VERSION_CODENAME", "version_codename"], [:codename])
    version_id = pick(raw, ["version_id", "VERSION_ID"], [:version_id])

    with {:ok, distro} <- distro(downcase(name), codename) do
      {:ok, %{"name" => distro, "version_id" => version_id, "codename" => codename}}
    end
  end

  def normalize(_), do: {:error, :no_codename}

  @doc """
  The value stored on `HostFact.os_release` at ingest: normalised when it
  resolves, otherwise exactly what the host sent, so the scan can still refuse
  it with a specific reason instead of the column quietly going empty.
  """
  @spec normalize_for_storage(map()) :: map()
  def normalize_for_storage(raw) when is_map(raw) do
    case normalize(raw) do
      {:ok, normalized} -> normalized
      {:error, _} -> raw
    end
  end

  @doc """
  The OSV ecosystem for a normalised release. Ubuntu keys on the full
  `VERSION_ID` ("Ubuntu:26.04" — the codename form returns nothing, B-1477);
  Debian on the major release ("Debian:13").
  """
  @spec osv_ecosystem(normalized()) :: {:ok, String.t()} | {:error, term()}
  def osv_ecosystem(%{"version_id" => v}) when v in [nil, ""], do: {:error, :no_version_id}

  def osv_ecosystem(%{"name" => "ubuntu", "version_id" => v}) when is_binary(v), do: {:ok, "Ubuntu:#{v}"}

  def osv_ecosystem(%{"name" => "debian", "version_id" => v}) when is_binary(v),
    do: {:ok, "Debian:#{v |> String.split(".") |> hd()}"}

  def osv_ecosystem(%{"name" => name}), do: {:error, {:unsupported_distro, name}}
  def osv_ecosystem(_), do: {:error, :no_version_id}

  # ── internals ──────────────────────────────────────────────────────────────

  defp distro(name, codename) when is_binary(name) do
    cond do
      name not in @supported -> {:error, {:unsupported_distro, name}}
      not present?(codename) -> {:error, :no_codename}
      true -> {:ok, name}
    end
  end

  defp distro(nil, codename) do
    cond do
      not present?(codename) -> {:error, :no_codename}
      codename in @ubuntu_codenames -> {:ok, "ubuntu"}
      codename in @debian_codenames -> {:ok, "debian"}
      true -> {:error, :unknown_distro}
    end
  end

  defp pick(raw, string_keys, atom_keys) do
    Enum.find_value(string_keys ++ atom_keys, fn k ->
      case Map.get(raw, k) do
        v when is_binary(v) and v != "" -> v
        _ -> nil
      end
    end)
  end

  defp present?(v), do: is_binary(v) and v != ""

  defp downcase(nil), do: nil
  # `NAME` is "Debian GNU/Linux" where `ID` is "debian": the first word is the id.
  defp downcase(s), do: s |> String.trim() |> String.downcase() |> String.split() |> hd()
end
