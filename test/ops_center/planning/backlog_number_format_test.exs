defmodule OpsCenter.Planning.BacklogNumberFormatTest do
  @moduledoc """
  B-5396: the new-ticket form accepted "not-a-number" as a ticket number. A
  number typed by a person must look like B-123; leaving it out still lets
  the server allocate the next one.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Planning.BacklogItem

  @admin %{platform_role: :admin, id: "11111111-1111-1111-1111-111111111111"}

  defp file(attrs), do: OpsCenter.Factory.create_ticket(Map.merge(%{title: "t"}, attrs), actor: @admin)

  test "refuses a number that is not B-<digits>" do
    for number <- ["not-a-number", "B-", "B-12a", "b-12", "12", "B-1 2", "OC-7"] do
      assert {:error, error} = file(%{number: number})

      assert Enum.any?(
               error.errors,
               &(&1.field == :number and &1.message == "must look like B-123")
             ),
             "#{number} was not refused"
    end
  end

  test "accepts B-<digits> and still allocates when the number is left out" do
    assert {:ok, %{number: "B-700"}} = file(%{number: "B-700"})
    assert {:ok, %{number: "B-701"}} = file(%{})
  end
end
