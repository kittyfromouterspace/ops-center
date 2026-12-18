defmodule OpsCenter.CostAllocation.Period do
  @moduledoc """
  B-671 (epic B-668): billing-month window math. A period is the half-open
  interval `[first-of-month, first-of-next-month)` in UTC.
  """

  @type t :: %{
          start_date: Date.t(),
          end_date: Date.t(),
          start_dt: DateTime.t(),
          end_dt: DateTime.t(),
          label: String.t()
        }

  @doc """
  Resolve a month spec to a period. `nil` (or `"previous"`) → the previous full
  calendar month (the default the monthly rollup bills). A `"YYYY-MM"` string →
  that month. `"current"` → the in-progress month.
  """
  @spec resolve(String.t() | nil) :: {:ok, t()} | {:error, String.t()}
  def resolve(spec) when spec in [nil, "", "previous"], do: {:ok, of_date(prev_month_anchor())}
  def resolve("current"), do: {:ok, of_date(beginning_of_month(Date.utc_today()))}

  def resolve(<<y::binary-size(4), "-", m::binary-size(2)>>) do
    with {year, ""} <- Integer.parse(y),
         {month, ""} <- Integer.parse(m),
         {:ok, date} <- Date.new(year, month, 1) do
      {:ok, of_date(date)}
    else
      _ -> {:error, "invalid month #{inspect(y <> "-" <> m)}; expected YYYY-MM"}
    end
  end

  def resolve(other), do: {:error, "invalid month spec #{inspect(other)}; expected YYYY-MM"}

  @doc "Build a period from a first-of-month `Date`."
  @spec of_date(Date.t()) :: t()
  def of_date(%Date{} = start_date) do
    end_date = start_date |> Date.end_of_month() |> Date.add(1)

    %{
      start_date: start_date,
      end_date: end_date,
      start_dt: to_dt(start_date),
      end_dt: to_dt(end_date),
      label: Calendar.strftime(start_date, "%Y-%m")
    }
  end

  defp prev_month_anchor do
    Date.utc_today() |> beginning_of_month() |> Date.add(-1) |> beginning_of_month()
  end

  defp beginning_of_month(%Date{} = d), do: %{d | day: 1}
  defp to_dt(%Date{} = d), do: DateTime.new!(d, ~T[00:00:00.000000], "Etc/UTC")
end
