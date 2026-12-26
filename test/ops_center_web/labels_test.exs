defmodule OpsCenterWeb.LabelsTest do
  @moduledoc """
  B-5402: atoms become words in one place. Every value a template shows has a
  label, and an unknown value falls back to a humanised string, never to
  `inspect/1` output.
  """
  use ExUnit.Case, async: true

  alias OpsCenterWeb.Labels

  describe "role/1" do
    test "platform and membership roles" do
      assert Labels.role(:admin) == "Admin"
      assert Labels.role(:user) == "User"
      assert Labels.role(:mission_user) == "Mission user"
      assert Labels.role(:owner) == "Owner"
      assert Labels.role("viewer") == "Viewer"
    end
  end

  describe "environment/1" do
    test "test and live" do
      assert Labels.environment(:test) == "Test"
      assert Labels.environment(:live) == "Live"
      assert Labels.environment("live") == "Live"
    end
  end

  describe "band/1 and band_legend/0" do
    test "a band keeps its code and gains a word" do
      assert Labels.band("P1") == "P1 · Urgent"
      assert Labels.band("P2") == "P2 · High"
      assert Labels.band("P3") == "P3 · Medium"
      assert Labels.band("P4") == "P4 · Low"
    end

    test "the legend lists every band once, in order" do
      assert Enum.map(Labels.band_legend(), &elem(&1, 0)) == ~w(P1 P2 P3 P4)
    end
  end

  describe "ownership/1" do
    test "situation ownership states" do
      assert Labels.ownership("needs_human") == "Needs a person"
      assert Labels.ownership(:in_flight) == "Being worked on"
      assert Labels.ownership("stalled") == "Stalled"
      assert Labels.ownership("acked") == "Acknowledged"
      assert Labels.ownership("deferred") == "Deferred"
      assert Labels.ownership("unowned") == "Nobody yet"
    end
  end

  describe "verdict/1" do
    test "every situation verdict" do
      assert Labels.verdict("true_positive") == "Real problem"
      assert Labels.verdict("noise") == "Noise"
      assert Labels.verdict("duplicate") == "Duplicate"
      assert Labels.verdict("known") == "Known issue"
      assert Labels.verdict("benign_change") == "Expected change"
    end
  end

  describe "status/1" do
    test "statuses that need more than humanising" do
      assert Labels.status(:gc_eligible) == "Ready to clean up"
      assert Labels.status(:verify_failed) == "Verification failed"
      assert Labels.status(:rolled_back) == "Rolled back"
      assert Labels.status(:in_progress) == "In progress"
    end

    test "plain statuses are humanised" do
      assert Labels.status(:running) == "Running"
      assert Labels.status("draining") == "Draining"
    end
  end

  describe "fallback" do
    test "unknown values are humanised, never inspected" do
      for fun <- [:status, :role, :environment, :ownership, :verdict] do
        assert apply(Labels, fun, [:some_new_value]) == "Some new value"
        assert apply(Labels, fun, ["another_one"]) == "Another one"
      end

      assert Labels.band("P9") == "P9"
    end

    test "nil and empty values render as a dash" do
      assert Labels.status(nil) == "—"
      assert Labels.role("") == "—"
    end
  end
end
