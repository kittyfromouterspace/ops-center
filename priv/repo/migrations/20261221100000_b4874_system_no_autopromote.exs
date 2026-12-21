defmodule OpsCenter.Repo.Migrations.B4874SystemNoAutopromote do
  @moduledoc """
  B-4874: a pinned drain_when_idle project auto-promotes every ready
  artifact (B-387). For a platform (system) project that let a release
  build go live before its approval, so system projects are excluded.
  """
  use Ecto.Migration

  def up do
    execute(~S"""
    CREATE OR REPLACE FUNCTION public.promote_intent_on_ready_artifact() RETURNS trigger
        LANGUAGE plpgsql SECURITY DEFINER
        SET search_path TO 'public', 'pg_temp'
        AS $$
    DECLARE
      rows_updated integer;
    BEGIN
      IF NEW.status = 'ready' AND (OLD IS NULL OR OLD.status IS DISTINCT FROM 'ready') THEN
        UPDATE project_intents
        SET
          desired_version = NEW.artifact_hash,
          desired_version_set_at = NOW(),
          updated_at = NOW()
        WHERE
          project_id = NEW.project_id
          AND (desired_version IS DISTINCT FROM NEW.artifact_hash)
          AND (
            -- Standard path (B-192): not pinned AND the artifact's source_ref
            -- matches what this intent is targeting.
            (
              version_pinned IS NOT TRUE
              AND (
                (desired_source_ref IS NOT NULL AND desired_source_ref = NEW.source_ref)
                OR (desired_source_ref IS NULL AND source_ref = NEW.source_ref)
              )
            )
            -- B-387: a drain_when_idle project auto-advances to the newest ready
            -- artifact regardless of pin or source_ref (mirrored deps carry a
            -- stale ref). The idle-gated swap makes the advance safe.
            -- B-4874: never for a platform (system) project. Its version moves
            -- only by repin or the release channel's approved rollout.
            OR EXISTS (
              SELECT 1 FROM projects p
              WHERE p.id = NEW.project_id AND p.rollout_strategy = 'drain_when_idle'
                AND p.system IS NOT TRUE
            )
          );

        GET DIAGNOSTICS rows_updated = ROW_COUNT;

        IF rows_updated > 0 THEN
          PERFORM pg_notify('intent_changed', NEW.project_id::text);
        END IF;
      END IF;

      RETURN NEW;
    END;
    $$
    """)
  end

  def down do
    execute(~S"""
    CREATE OR REPLACE FUNCTION public.promote_intent_on_ready_artifact() RETURNS trigger
        LANGUAGE plpgsql SECURITY DEFINER
        SET search_path TO 'public', 'pg_temp'
        AS $$
    DECLARE
      rows_updated integer;
    BEGIN
      IF NEW.status = 'ready' AND (OLD IS NULL OR OLD.status IS DISTINCT FROM 'ready') THEN
        UPDATE project_intents
        SET
          desired_version = NEW.artifact_hash,
          desired_version_set_at = NOW(),
          updated_at = NOW()
        WHERE
          project_id = NEW.project_id
          AND (desired_version IS DISTINCT FROM NEW.artifact_hash)
          AND (
            -- Standard path (B-192): not pinned AND the artifact's source_ref
            -- matches what this intent is targeting.
            (
              version_pinned IS NOT TRUE
              AND (
                (desired_source_ref IS NOT NULL AND desired_source_ref = NEW.source_ref)
                OR (desired_source_ref IS NULL AND source_ref = NEW.source_ref)
              )
            )
            -- B-387: a drain_when_idle project auto-advances to the newest ready
            -- artifact regardless of pin or source_ref (mirrored deps carry a
            -- stale ref). The idle-gated swap makes the advance safe.
            OR EXISTS (
              SELECT 1 FROM projects p
              WHERE p.id = NEW.project_id AND p.rollout_strategy = 'drain_when_idle'
            )
          );

        GET DIAGNOSTICS rows_updated = ROW_COUNT;

        IF rows_updated > 0 THEN
          PERFORM pg_notify('intent_changed', NEW.project_id::text);
        END IF;
      END IF;

      RETURN NEW;
    END;
    $$
    """)
  end
end
