[
  parallel: true,
  skipped: true,
  tools: [
    {:formatter, enabled: false},
    {:compiler, "mix compile --warnings-as-errors"},
    {:deps_unlock, "mix deps.unlock --check-unused"},
    {:test, "mix test", env: %{"MIX_ENV" => "test"}},
    # Manifest §5.1 #18 enforcement — every BEAM-based project must have
    # `-heart` in rel/vm.args.eex. The 2026-05-03 OpsCenter outage was
    # caused by `-heart` missing from vm.args; this lint prevents
    # silent regression.
    {:lint_vm_args, "mix ops_center.lint_vm_args"},

    # Disable built-in tools that don't work with this umbrella setup
    # (child apps reference MyApp.Umbrella.MixProject.version/0
    #  and can't run standalone)
    {:ex_unit, false},

    # deps_unlock above covers this
    {:unused_deps, false},

    # Static analysis
    {:sobelow, false},
    {:mix_audit, "mix deps.audit"},

    # Optional tools — enabled when the dep is added
    {:dialyzer, false},
    {:doctor, false},
    {:gettext, false},

    # Not needed
    {:npm_test, false}
  ]
]
