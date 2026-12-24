defmodule OpsCenter.Environments.Plan do
  @moduledoc """
  B-5261: what going live (or adding a test environment) would create, derived
  from the existing project. Pure: no reads, no writes. The wizard edits it,
  `check/2` validates it, and the approved proposal carries it as `tool_args`
  (`to_args/1` / `from_args/1`), so what a person approved is exactly what
  `GoLiveWorker` creates.

  Design decisions (B-5259): live gets new secrets (platform secrets from
  provisioning, every app secret entered by a person; a shared service is kept
  only when ticked), test's config copied with test domains rewritten, an empty
  database, test's servers and sizing as the default.
  """

  @platform_secrets ~w(DB_PASSWORD SECRET_KEY_BASE TOKEN_SIGNING_SECRET CLOAK_KEY RELEASE_COOKIE)
  @slug ~r/\A[a-z][a-z0-9_-]{0,62}\z/

  @derive Jason.Encoder
  defstruct [
    :kind,
    :source_slug,
    :slug,
    :name,
    :repo,
    :branch,
    :stack,
    :port,
    :domain,
    :memory_mb,
    :cpu_units,
    :environment_of,
    :live_slug,
    domains: [],
    target_servers: [],
    config: %{},
    rewritten_config: [],
    platform_secrets: [],
    bindings: []
  ]

  @type binding :: %{
          env_var_name: String.t(),
          secret_service: String.t(),
          secret_key: String.t(),
          mode: :new | :shared
        }
  @type t :: %__MODULE__{}

  @doc "Platform-generated secrets: provisioning creates fresh ones for every project."
  @spec platform_secrets() :: [String.t()]
  def platform_secrets, do: @platform_secrets

  @doc """
  Live setup from a test project and its bindings. Options override defaults:
  `slug`, `name`, `domain`, `domains`, `target_servers`, `memory_mb`,
  `cpu_units`, `config` (merged over the rewritten copy) and `keep_shared`
  (env var names whose shared-service binding live keeps).
  """
  @spec go_live(map(), [map()], keyword()) :: t()
  def go_live(test, bindings, opts \\ []) do
    slug = opts[:slug] || live_slug(test.slug)
    domain = Keyword.get(opts, :domain, strip_test(test.domain))
    domains = Keyword.get(opts, :domains, Enum.map(test.domains || [], &strip_test/1))
    mapping = Enum.zip([test.domain | test.domains || []], [domain | domains])

    {config, rewritten} = rewrite_config(test.config || %{}, mapping)

    %__MODULE__{
      kind: :go_live,
      source_slug: test.slug,
      slug: slug,
      name: opts[:name] || live_name(test.name),
      environment_of: test.slug
    }
    |> common(test, opts)
    |> Map.merge(%{
      domain: domain,
      domains: domains,
      target_servers: Keyword.get(opts, :target_servers, test.target_servers || []),
      config: Map.merge(config, opts[:config] || %{}),
      rewritten_config: rewritten,
      bindings: plan_bindings(bindings, test.slug, slug, opts[:keep_shared] || [])
    })
  end

  @doc "Test setup for a live-only project: `test.` names, one instance, new secrets."
  @spec add_test(map(), [map()], keyword()) :: t()
  def add_test(live, bindings, opts \\ []) do
    slug = opts[:slug] || test_slug(live.slug)
    domain = Keyword.get(opts, :domain, "test." <> live.domain)
    domains = Keyword.get(opts, :domains, Enum.map(live.domains || [], &("test." <> &1)))
    mapping = Enum.zip([live.domain | live.domains || []], [domain | domains])

    {config, rewritten} = rewrite_config(live.config || %{}, mapping)

    %__MODULE__{
      kind: :add_test,
      source_slug: live.slug,
      slug: slug,
      name: opts[:name] || "#{live.name} test",
      live_slug: live.slug
    }
    |> common(live, opts)
    |> Map.merge(%{
      domain: domain,
      domains: domains,
      target_servers: Keyword.get(opts, :target_servers, Enum.take(live.target_servers || [], 1)),
      config: Map.merge(config, opts[:config] || %{}),
      rewritten_config: rewritten,
      bindings: plan_bindings(bindings, live.slug, slug, opts[:keep_shared] || [])
    })
  end

  @doc """
  `{problems, warnings}`. A problem blocks the request; a warning is shown.
  `existing_slugs` are the slugs already taken, `test_domains` the names the
  source project serves.
  """
  @spec check(t(), keyword()) :: {[String.t()], [String.t()]}
  def check(%__MODULE__{} = plan, opts) do
    taken = MapSet.new(opts[:existing_slugs] || [])
    served = MapSet.new(opts[:test_domains] || [])
    names = Enum.reject([plan.domain | plan.domains], &(&1 in [nil, ""]))

    problems =
      [
        !Regex.match?(@slug, plan.slug || "") &&
          "slug #{inspect(plan.slug)}: lowercase letters, digits, - or _ (max 63)",
        MapSet.member?(taken, plan.slug) && "slug #{plan.slug} is taken",
        plan.target_servers == [] && "choose at least one server",
        plan.domain in [nil, ""] && "a domain is required"
      ] ++
        for(
          name <- names,
          MapSet.member?(served, name),
          do: "#{name} is already served by #{plan.source_slug}"
        ) ++
        for(name <- names -- Enum.uniq(names), do: "#{name} is listed twice")

    warnings = [
      (length(plan.target_servers) == 1 and plan.kind == :go_live) &&
        "both instances would run on one server; choose two for live"
    ]

    {Enum.filter(problems, &is_binary/1), Enum.filter(warnings, &is_binary/1)}
  end

  @doc "JSON-safe map for a proposal's tool_args."
  @spec to_args(t()) :: map()
  def to_args(%__MODULE__{} = plan), do: plan |> Map.from_struct() |> Map.new(fn {k, v} -> {to_string(k), v} end)

  @doc "The plan back from tool_args (string keys, as stored)."
  @spec from_args(map()) :: t()
  def from_args(args) do
    fields = __MODULE__ |> struct() |> Map.from_struct() |> Map.keys()

    base =
      for f <- fields,
          Map.has_key?(args, to_string(f)),
          into: %{},
          do: {f, Map.fetch!(args, to_string(f))}

    struct(
      __MODULE__,
      Map.merge(base, %{
        kind: to_atom(base[:kind], [:go_live, :add_test]),
        stack: base[:stack] && String.to_existing_atom(to_string(base[:stack])),
        bindings: Enum.map(base[:bindings] || [], &binding_from_args/1)
      })
    )
  end

  # --- derivation ------------------------------------------------------------

  defp common(plan, source, opts) do
    %{
      plan
      | repo: source.repo,
        branch: source.branch,
        stack: source.stack,
        port: source.port,
        memory_mb: opts[:memory_mb] || source.memory_mb,
        cpu_units: opts[:cpu_units] || source.cpu_units,
        platform_secrets: @platform_secrets
    }
  end

  defp live_slug(slug) do
    case Regex.run(~r/\A(.+)[_-]test\z/, slug) do
      [_, base] -> base
      nil -> slug <> "_live"
    end
  end

  defp test_slug(slug) do
    case Regex.run(~r/\A(.+)[_-]live\z/, slug) do
      [_, base] -> base <> "_test"
      nil -> slug <> "_test"
    end
  end

  defp live_name(name), do: name |> String.replace(~r/[\s_-]+test\z/i, "") |> String.trim()

  defp strip_test("test." <> rest), do: rest
  defp strip_test(name), do: name

  # Each test name in a value becomes its live name; longest first, so
  # test.www.x is not half-replaced by test.x.
  defp rewrite_config(config, mapping) do
    pairs =
      mapping
      |> Enum.reject(fn {from, to} -> from == to end)
      |> Enum.sort_by(&(-String.length(elem(&1, 0))))

    config
    |> Enum.reduce({%{}, []}, fn {k, v}, {acc, changed} ->
      new = if is_binary(v), do: replace_all(v, pairs), else: v
      {Map.put(acc, k, new), if(new == v, do: changed, else: [k | changed])}
    end)
    |> then(fn {c, changed} -> {c, Enum.sort(changed)} end)
  end

  defp replace_all(value, pairs) do
    # Placeholders first, so a replacement is never replaced again.
    {marked, _} =
      Enum.reduce(pairs, {value, 0}, fn {from, _to}, {v, i} ->
        {String.replace(v, from, "\u0000#{i}\u0000"), i + 1}
      end)

    pairs
    |> Enum.with_index()
    |> Enum.reduce(marked, fn {{_from, to}, i}, v -> String.replace(v, "\u0000#{i}\u0000", to) end)
  end

  defp plan_bindings(bindings, source_slug, slug, keep_shared) do
    for_result =
      for b <- bindings, b.env_var_name not in @platform_secrets do
        if b.secret_service != source_slug and b.env_var_name in keep_shared do
          %{
            env_var_name: b.env_var_name,
            secret_service: b.secret_service,
            secret_key: b.secret_key,
            mode: :shared
          }
        else
          %{
            env_var_name: b.env_var_name,
            secret_service: slug,
            secret_key: b.secret_key,
            mode: :new
          }
        end
      end

    Enum.sort_by(for_result, & &1.env_var_name)
  end

  defp binding_from_args(b) do
    %{
      env_var_name: b["env_var_name"],
      secret_service: b["secret_service"],
      secret_key: b["secret_key"],
      mode: to_atom(b["mode"], [:new, :shared])
    }
  end

  defp to_atom(v, allowed) when is_atom(v), do: if(v in allowed, do: v, else: raise(ArgumentError, inspect(v)))

  defp to_atom(v, allowed) when is_binary(v) do
    case Enum.find(allowed, &(Atom.to_string(&1) == v)) do
      nil -> raise ArgumentError, "unexpected #{inspect(v)}"
      atom -> atom
    end
  end
end
