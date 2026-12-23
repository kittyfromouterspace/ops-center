defmodule OpsCenter.Environments.Checklist do
  @moduledoc """
  B-5261: what an environment still needs before it counts as ready (the
  go-live checklist of the B-5259 design). Read-only.

    * provisioned (database, network, platform secrets);
    * every binding has a value and is active (a new environment's app
      secrets are staged inactive until a person sets them);
    * every domain resolves and has a valid certificate (the latest
      `CertificateStatus` row without an error and not expired);
    * one healthy instance per target server.

  `resolves` and `healthy` can be injected (tests); by default DNS is asked
  through `CertIssuer.dns_ready?/1` and health is the project's live replica
  count.
  """

  alias OpsCenter.Domain.CertificateStatus
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Infrastructure.CertIssuer

  require Ash.Query

  @type item :: %{id: term(), label: String.t(), ok?: boolean(), detail: String.t()}

  @spec for_project(map(), keyword()) :: %{items: [item()], complete?: boolean()}
  def for_project(project, opts \\ []) do
    resolves = Keyword.get(opts, :resolves, &CertIssuer.dns_ready?/1)
    healthy = Keyword.get(opts, :healthy, &healthy_count/1)

    items =
      [provisioned(project)] ++
        secrets(project) ++
        domains(project, resolves) ++
        [instances(project, healthy)]

    %{items: items, complete?: Enum.all?(items, & &1.ok?)}
  end

  defp provisioned(p) do
    if p.provisioned,
      do:
        item(
          :provisioned,
          "Provisioned",
          true,
          "database, network and platform secrets are in place"
        ),
      else:
        item(
          :provisioned,
          "Provisioned",
          false,
          "not yet: provision it inside a break-glass window"
        )
  end

  defp secrets(p) do
    ContainerBinding
    |> Ash.Query.filter(project_slug == ^p.slug)
    |> Ash.Query.sort(:env_var_name)
    |> Ash.read!(authorize?: false)
    |> Enum.map(fn b ->
      {ok?, detail} =
        case {value_set?(b), b.is_active} do
          {true, true} ->
            {true, "set"}

          {true, false} ->
            {false, "value set; activate the binding"}

          {false, _} ->
            {false, "no value yet: set #{b.secret_service}/#{b.secret_key} on Settings → Secrets"}
        end

      item({:secret, b.env_var_name}, b.env_var_name, ok?, detail)
    end)
  end

  defp value_set?(b) do
    case Secret.get_by_service_and_key(b.secret_service, b.secret_key,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %{encrypted_value: v}} when not is_nil(v) -> true
      _ -> false
    end
  end

  defp domains(p, resolves) do
    names = Enum.reject([p.domain | p.domains || []], &(&1 in [nil, ""]))

    certs =
      CertificateStatus
      |> Ash.Query.filter(domain in ^names)
      |> Ash.read!(authorize?: false)
      |> Map.new(&{&1.domain, &1})

    now = DateTime.utc_now()

    for name <- names do
      {ok?, detail} =
        cond do
          not resolves.(name) -> {false, "does not resolve yet: point its DNS at the edges"}
          valid_cert?(Map.get(certs, name), now) -> {true, "resolves, certificate valid"}
          true -> {false, "resolves; certificate not issued yet"}
        end

      item({:domain, name}, name, ok?, detail)
    end
  end

  defp valid_cert?(%{error: nil, not_after: %DateTime{} = na}, now), do: DateTime.after?(na, now)

  defp valid_cert?(_, _), do: false

  defp instances(p, healthy) do
    want = length(p.target_servers || [])
    have = healthy.(p)
    item(:instances, "Instances", want > 0 and have >= want, "#{have} of #{want} healthy")
  end

  defp healthy_count(p) do
    p
    |> Ash.load!(:live_replica_count, authorize?: false)
    |> Map.get(:live_replica_count)
    |> Kernel.||(0)
  end

  defp item(id, label, ok?, detail), do: %{id: id, label: label, ok?: ok?, detail: detail}
end
