#!/usr/bin/env elixir

# Script to create release_cookie secret for roamember without full app startup

# Load the OTP app and compile dependencies
Application.load(:ops_center)

# Start only the minimum dependencies needed
Application.ensure_all_started(:postgrex)
Application.ensure_all_started(:ecto)
Application.ensure_all_started(:cloak)

# Import and call the function
alias OpsCenter.Domain.Secret

Secret.set_secret!(
  "roamember",
  "release_cookie",
  "AhgaNXi8/Bd7PgI47CFlE9yRH2mxgGcUFryUQ72Ifsf0gK84rghCG1C0IhxlSWGZ",
  "Erlang distribution cookie",
  authorize?: false
)

IO.puts("Secret created successfully!")
