defmodule OpsCenterWeb.Labels do
  @moduledoc """
  The one place where stored values become words on a page (B-5402).

  Templates show `Labels.status(@vm.status)`, never `@vm.status` or
  `inspect(@vm.status)`. Each function takes an atom or a string. A value
  without its own label is humanised (`:some_value` becomes "Some value"), so
  a new enum value shows readable text before anyone adds a label for it.
  `nil` and `""` render as a dash.

  The words follow `docs/glossary.md`. They are drafts for the owner's review
  like any user-facing text.
  """

  @dash "—"

  @statuses %{
    "gc_eligible" => "Ready to clean up",
    "verify_failed" => "Verification failed",
    "rate_limited" => "Rate limited",
    "rolled_back" => "Rolled back",
    "in_progress" => "In progress",
    "ok" => "OK"
  }

  @roles %{"mission_user" => "Mission user"}

  @ownership %{
    "needs_human" => "Needs a person",
    "in_flight" => "Being worked on",
    "acked" => "Acknowledged",
    "unowned" => "Nobody yet"
  }

  @verdicts %{
    "true_positive" => "Real problem",
    "known" => "Known issue",
    "benign_change" => "Expected change"
  }

  @bands [
    {"P1", "Urgent"},
    {"P2", "High"},
    {"P3", "Medium"},
    {"P4", "Low"}
  ]

  @doc "A status (VM, build, deployment, server, check…)."
  @spec status(atom() | String.t() | nil) :: String.t()
  def status(value), do: lookup(@statuses, value)

  @doc "A platform role (`:admin`, `:user`, `:mission_user`) or a mission membership role."
  @spec role(atom() | String.t() | nil) :: String.t()
  def role(value), do: lookup(@roles, value)

  @doc "An environment of a mission (`:test`, `:live`)."
  @spec environment(atom() | String.t() | nil) :: String.t()
  def environment(value), do: lookup(%{}, value)

  @doc "Who is handling a situation (`needs_human`, `in_flight`, …)."
  @spec ownership(atom() | String.t() | nil) :: String.t()
  def ownership(value), do: lookup(@ownership, value)

  @doc "A verdict on a situation (`true_positive`, `noise`, …)."
  @spec verdict(atom() | String.t() | nil) :: String.t()
  def verdict(value), do: lookup(@verdicts, value)

  @doc ~S'A situation band with its word: "P1" becomes "P1 · Urgent".'
  @spec band(String.t() | atom() | nil) :: String.t()
  def band(nil), do: @dash

  def band(value) do
    code = value |> to_string() |> String.upcase()

    case List.keyfind(@bands, code, 0) do
      {^code, word} -> "#{code} · #{word}"
      nil -> code
    end
  end

  @doc "Every band with its word, most urgent first, for a legend."
  @spec band_legend() :: [{String.t(), String.t()}]
  def band_legend, do: @bands

  defp lookup(_labels, nil), do: @dash
  defp lookup(_labels, ""), do: @dash

  defp lookup(labels, value) do
    key = to_string(value)
    Map.get_lazy(labels, key, fn -> humanise(key) end)
  end

  defp humanise(key) do
    key
    |> String.replace("_", " ")
    |> String.trim()
    |> String.capitalize()
  end
end
