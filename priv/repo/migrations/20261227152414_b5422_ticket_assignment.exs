defmodule OpsCenter.Repo.Migrations.B5422TicketAssignment do
  @moduledoc """
  B-5422: requester, assignee and triage flag on backlog tickets.

  Generated with `mix ash.codegen`; the backfill at the end of `up` is written
  by hand. It sets `requester_id` from the oldest `:filed` activity that has
  an actor. Tickets filed by the system or imported have none and stay null.
  """

  use Ecto.Migration

  def up do
    alter table(:backlog_items) do
      add :requester_id, :uuid
      add :assignee_id, :uuid
      add :assignee_agent, :text
      add :assignment_state, :text
      add :assigned_at, :utc_datetime_usec
      add :assigned_by_id, :uuid
      add :needs_triage, :boolean, null: false, default: false
    end

    create index(:backlog_items, [:assignee_id], where: "assignee_id IS NOT NULL")

    create index(:backlog_items, [:requester_id], where: "requester_id IS NOT NULL")

    execute("""
    UPDATE backlog_items AS item
    SET requester_id = filed.actor_id
    FROM (
      SELECT DISTINCT ON (backlog_item_id) backlog_item_id, actor_id
      FROM backlog_activities
      WHERE action = 'filed' AND actor_id IS NOT NULL
      ORDER BY backlog_item_id, inserted_at ASC
    ) AS filed
    WHERE item.id = filed.backlog_item_id AND item.requester_id IS NULL
    """)
  end

  def down do
    drop_if_exists index(:backlog_items, [:requester_id])

    drop_if_exists index(:backlog_items, [:assignee_id])

    alter table(:backlog_items) do
      remove :needs_triage
      remove :assigned_by_id
      remove :assigned_at
      remove :assignment_state
      remove :assignee_agent
      remove :assignee_id
      remove :requester_id
    end
  end
end
