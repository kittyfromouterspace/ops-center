defmodule OpsCenter.Ticketing.Footer do
  @moduledoc """
  The `OpsCenter B-NNN` footer providers append to an external issue body
  (B-4730), and its removal on the way back in (B-32).

  An inbound refresh (poll or webhook) returns the external body with the
  footer still on it. Stored as-is, the next outbound push appended another
  one, so every synced ticket grew a footer per refresh.
  """

  # Tolerant of what the Jira editor makes of the rule we send (B-48): a
  # longer rule, horizontal whitespace including NBSP (`\h`), blank lines
  # between the rule and the footer line, CRLF. Anchored at the end, so a
  # body that only mentions a B-number keeps it.
  @footer ~r/\s*-{3,}\h*(?:\r?\n\h*)+OpsCenter B-\d+(?: · superseded by [^\r\n]+)?\s*\z/u

  @doc "The outbound body: the ticket body plus the footer."
  @spec render(map()) :: String.t()
  def render(item) do
    """
    #{item.body}

    ---
    OpsCenter #{item.number}#{item.superseded_by && " · superseded by #{item.superseded_by}"}
    """
  end

  @doc "Remove trailing footers (all of them, if some already piled up)."
  @spec strip(String.t() | nil) :: String.t() | nil
  def strip(body) when is_binary(body) do
    case String.replace(body, @footer, "") do
      ^body -> body
      stripped -> strip(stripped)
    end
  end

  def strip(other), do: other
end
