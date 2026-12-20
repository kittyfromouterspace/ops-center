defmodule OpsCenter.Repo.Migrations.BaselineV11 do
  @moduledoc """
  Baseline schema for OpsCenter v1.1.0.

  Generated from `pg_dump --schema-only` after running every migration up to
  20261217200453, which this one replaces. A database that already ran those
  migrations (it has version 20261217200453 in `schema_migrations`) skips the
  baseline; a fresh database gets the whole schema in one step.

  Change the schema with new migrations after this one; never edit it.

  The Recollect tables are at upstream Recollect migration 20261109400000.
  Generate the next Recollect upgrade with
  `mix recollect.gen.upgrade --from 20261109400000`.
  """

  use Ecto.Migration

  @last_replaced_version 20_261_217_200_453

  def up do
    cond do
      already_migrated?() ->
        :ok

      existing_schema?() ->
        raise Ecto.MigrationError,
          message:
            "this database has an OpsCenter schema older than v1.1.0 " <>
              "(migration #{@last_replaced_version} is missing). v1.1.0 starts a new " <>
              "migration baseline and cannot upgrade it in place: see docs/upgrading.md."

      true ->
        create_schema()
    end
  end

  def down do
    raise Ecto.MigrationError,
      message: "the v1.1.0 baseline cannot be rolled back; restore a backup instead"
  end

  defp already_migrated? do
    %{rows: rows} =
      repo().query!(
        "SELECT 1 FROM schema_migrations WHERE version = $1",
        [@last_replaced_version],
        log: false
      )

    rows != []
  end

  defp existing_schema? do
    %{rows: [[found]]} =
      repo().query!("SELECT to_regclass('public.projects') IS NOT NULL", [], log: false)

    found
  end

  defp create_schema do
    # No COMMENT ON EXTENSION (pg_dump emits it): only the extension owner may
    # run it. pgvector is not a trusted extension, so the provisioning
    # superuser creates it (create-databases.yml, postgresql_extensions) and
    # the application role can never own it; the comment then aborted the
    # first migration with "must be owner of extension vector". Databases that
    # already ran this baseline skip it, so they are unaffected.
    execute(~S"""
    CREATE EXTENSION IF NOT EXISTS citext WITH SCHEMA public
    """)

    execute(~S"""
    CREATE EXTENSION IF NOT EXISTS vector WITH SCHEMA public
    """)

    execute(~S"""
    CREATE TYPE public.oban_job_state AS ENUM (
        'available',
        'suspended',
        'scheduled',
        'executing',
        'retryable',
        'completed',
        'discarded',
        'cancelled'
    )
    """)

    execute(~S"""
    CREATE FUNCTION public.ash_elixir_and("left" anycompatible, "right" anycompatible, OUT f1 anycompatible) RETURNS anycompatible
        LANGUAGE sql IMMUTABLE
        SET search_path TO ''
        AS $_$
      SELECT CASE
        WHEN $1 IS NOT NULL THEN $2
        ELSE $1
      END $_$
    """)

    execute(~S"""
    CREATE FUNCTION public.ash_elixir_and("left" boolean, "right" anycompatible, OUT f1 anycompatible) RETURNS anycompatible
        LANGUAGE sql IMMUTABLE
        SET search_path TO ''
        AS $_$
      SELECT CASE
        WHEN $1 IS TRUE THEN $2
        ELSE $1
      END $_$
    """)

    execute(~S"""
    CREATE FUNCTION public.ash_elixir_or("left" anycompatible, "right" anycompatible, OUT f1 anycompatible) RETURNS anycompatible
        LANGUAGE sql IMMUTABLE
        SET search_path TO ''
        AS $_$ SELECT COALESCE($1, $2) $_$
    """)

    execute(~S"""
    CREATE FUNCTION public.ash_elixir_or("left" boolean, "right" anycompatible, OUT f1 anycompatible) RETURNS anycompatible
        LANGUAGE sql IMMUTABLE
        SET search_path TO ''
        AS $_$ SELECT COALESCE(NULLIF($1, FALSE), $2) $_$
    """)

    execute(~S"""
    CREATE FUNCTION public.ash_raise_error(json_data jsonb) RETURNS boolean
        LANGUAGE plpgsql STABLE
        SET search_path TO ''
        AS $$
    BEGIN
        -- Raise an error with the provided JSON data.
        -- The JSON object is converted to text for inclusion in the error message.
        RAISE EXCEPTION 'ash_error: %', json_data::text;
        RETURN NULL;
    END;
    $$
    """)

    execute(~S"""
    CREATE FUNCTION public.ash_raise_error(json_data jsonb, type_signal anycompatible) RETURNS anycompatible
        LANGUAGE plpgsql STABLE
        SET search_path TO ''
        AS $$
    BEGIN
        -- Raise an error with the provided JSON data.
        -- The JSON object is converted to text for inclusion in the error message.
        RAISE EXCEPTION 'ash_error: %', json_data::text;
        RETURN NULL;
    END;
    $$
    """)

    execute(~S"""
    CREATE FUNCTION public.ash_required(value anycompatible, payload jsonb) RETURNS anycompatible
        LANGUAGE plpgsql STABLE
        SET search_path TO ''
        AS $$
    BEGIN
      IF value IS NULL THEN
        RAISE EXCEPTION 'ash_error: %', payload::text;
      END IF;

      RETURN value;
    END;
    $$
    """)

    execute(~S"""
    CREATE FUNCTION public.ash_trim_whitespace(arr text[]) RETURNS text[]
        LANGUAGE plpgsql IMMUTABLE
        SET search_path TO ''
        AS $$
    DECLARE
        start_index INT = 1;
        end_index INT = array_length(arr, 1);
    BEGIN
        WHILE start_index <= end_index AND arr[start_index] = '' LOOP
            start_index := start_index + 1;
        END LOOP;

        WHILE end_index >= start_index AND arr[end_index] = '' LOOP
            end_index := end_index - 1;
        END LOOP;

        IF start_index > end_index THEN
            RETURN ARRAY[]::text[];
        ELSE
            RETURN arr[start_index : end_index];
        END IF;
    END; $$
    """)

    execute(~S"""
    CREATE FUNCTION public.promote_intent_on_ready_artifact() RETURNS trigger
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

    execute(~S"""
    CREATE FUNCTION public.uuid_generate_v7() RETURNS uuid
        LANGUAGE plpgsql
        SET search_path TO ''
        AS $$
    DECLARE
      timestamp    TIMESTAMPTZ;
      microseconds INT;
    BEGIN
      timestamp    = clock_timestamp();
      microseconds = (cast(extract(microseconds FROM timestamp)::INT - (floor(extract(milliseconds FROM timestamp))::INT * 1000) AS DOUBLE PRECISION) * 4.096)::INT;

      RETURN encode(
        set_byte(
          set_byte(
            overlay(uuid_send(gen_random_uuid()) placing substring(int8send(floor(extract(epoch FROM timestamp) * 1000)::BIGINT) FROM 3) FROM 1 FOR 6
          ),
          6, (b'0111' || (microseconds >> 8)::bit(4))::bit(8)::int
        ),
        7, microseconds::bit(8)::int
      ),
      'hex')::UUID;
    END
    $$
    """)

    execute(~S"""
    CREATE TABLE public.advisory_waivers (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        package_name text NOT NULL,
        advisory_id text NOT NULL,
        project_slug text,
        reason text NOT NULL,
        review_by date NOT NULL,
        created_by_email text,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.agent_action_proposals (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        trigger_type text,
        trigger_id text,
        scope_key text,
        status text DEFAULT 'draft'::text NOT NULL,
        risk_level text DEFAULT 'recommend'::text NOT NULL,
        policy_result jsonb DEFAULT '{}'::jsonb NOT NULL,
        diagnosis text,
        proposed_action text NOT NULL,
        tool_name text NOT NULL,
        tool_args jsonb DEFAULT '{}'::jsonb NOT NULL,
        memory_refs jsonb[] DEFAULT ARRAY[]::jsonb[] NOT NULL,
        approved_by_user_id uuid,
        approved_by_email text,
        approval_reason text,
        approved_at timestamp without time zone,
        executed_at timestamp without time zone,
        outcome text,
        idempotency_key text,
        outcome_feedback text,
        outcome_feedback_at timestamp without time zone,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        executed_by_user_id uuid,
        executed_by_email text,
        created_by_user_id uuid,
        created_by_email text,
        dedup_key text
    )
    """)

    execute(~S"""
    CREATE TABLE public.agent_conversations (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        title text,
        status text DEFAULT 'active'::text NOT NULL,
        metadata jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.agent_memory_checkpoint (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        node_id text NOT NULL,
        agent text NOT NULL,
        project_key text NOT NULL,
        last_event_at timestamp without time zone NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.agent_memory_staging (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        project_slug text NOT NULL,
        content text NOT NULL,
        importance double precision DEFAULT 0.0,
        agent text,
        author text,
        tags text[] DEFAULT ARRAY[]::text[],
        metadata jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.agent_messages (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        role text NOT NULL,
        content text NOT NULL,
        metadata jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        conversation_id uuid NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.alert_affected_projects (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        via text DEFAULT 'owner'::text NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        alert_id uuid NOT NULL,
        project_id uuid NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.alert_claims (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        category text NOT NULL,
        agent text NOT NULL,
        host text NOT NULL,
        claimant text NOT NULL,
        actor_id uuid,
        actor_label text,
        branch text,
        note text,
        claimed_at timestamp without time zone NOT NULL,
        renewed_at timestamp without time zone NOT NULL,
        expires_at timestamp without time zone NOT NULL,
        released_at timestamp without time zone,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        project_id uuid NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.alert_deferrals (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        alert_type text NOT NULL,
        scope_key text NOT NULL,
        decision text NOT NULL,
        owner text NOT NULL,
        review_by date NOT NULL,
        backlog_ticket text,
        created_by_email text,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.alert_notifications (
        id uuid NOT NULL,
        channel text DEFAULT 'discord'::text,
        recipient text NOT NULL,
        sent_at timestamp(0) without time zone,
        notification_type text NOT NULL,
        alert_id uuid NOT NULL,
        inserted_at timestamp(0) without time zone NOT NULL,
        updated_at timestamp(0) without time zone NOT NULL,
        project_id uuid
    )
    """)

    execute(~S"""
    CREATE TABLE public.alert_suppressions (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        rule_module text NOT NULL,
        scope_key text,
        suppressed_until timestamp(0) without time zone NOT NULL,
        reason text NOT NULL,
        created_by_user_id uuid,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        expiry_notified_at timestamp(0) without time zone
    )
    """)

    execute(~S"""
    CREATE TABLE public.alerts (
        id uuid NOT NULL,
        service_name text NOT NULL,
        alert_type text NOT NULL,
        severity text DEFAULT 'warning'::text,
        status text DEFAULT 'active'::text,
        message text,
        consecutive_failures integer DEFAULT 0,
        first_failed_at timestamp(0) without time zone,
        resolved_at timestamp(0) without time zone,
        notified_at timestamp(0) without time zone,
        metadata jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp(0) without time zone NOT NULL,
        updated_at timestamp(0) without time zone NOT NULL,
        project_id uuid,
        acknowledged_at timestamp(0) without time zone,
        acknowledged_until timestamp(0) without time zone,
        ack_reason text,
        category text DEFAULT 'platform'::text NOT NULL,
        original_first_failed_at timestamp(0) without time zone
    )
    """)

    execute(~S"""
    CREATE TABLE public.api_keys (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        api_key_hash bytea NOT NULL,
        label text,
        expires_at timestamp without time zone,
        revoked_at timestamp without time zone,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        user_id uuid NOT NULL,
        last_used_at timestamp without time zone
    )
    """)

    execute(~S"""
    CREATE TABLE public.app_metrics (
        project_slug text NOT NULL,
        server text NOT NULL,
        placement text DEFAULT ''::text NOT NULL,
        name text NOT NULL,
        labels_key text DEFAULT ''::text NOT NULL,
        labels jsonb DEFAULT '{}'::jsonb NOT NULL,
        bucket timestamp with time zone NOT NULL,
        kind text NOT NULL,
        unit text,
        value double precision NOT NULL,
        scope text DEFAULT 'app'::text NOT NULL
    )
    PARTITION BY RANGE (bucket)
    """)

    execute(~S"""
    CREATE TABLE public.app_metrics_daily (
        project_slug text NOT NULL,
        name text NOT NULL,
        labels_key text DEFAULT ''::text NOT NULL,
        labels jsonb DEFAULT '{}'::jsonb NOT NULL,
        day date NOT NULL,
        kind text NOT NULL,
        unit text,
        value double precision NOT NULL,
        replicas integer NOT NULL,
        updated_at timestamp with time zone DEFAULT now() NOT NULL,
        scope text DEFAULT 'app'::text NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.app_metrics_default (
        project_slug text CONSTRAINT app_metrics_project_slug_not_null NOT NULL,
        server text CONSTRAINT app_metrics_server_not_null NOT NULL,
        placement text DEFAULT ''::text CONSTRAINT app_metrics_placement_not_null NOT NULL,
        name text CONSTRAINT app_metrics_name_not_null NOT NULL,
        labels_key text DEFAULT ''::text CONSTRAINT app_metrics_labels_key_not_null NOT NULL,
        labels jsonb DEFAULT '{}'::jsonb CONSTRAINT app_metrics_labels_not_null NOT NULL,
        bucket timestamp with time zone CONSTRAINT app_metrics_bucket_not_null NOT NULL,
        kind text CONSTRAINT app_metrics_kind_not_null NOT NULL,
        unit text,
        value double precision CONSTRAINT app_metrics_value_not_null NOT NULL,
        scope text DEFAULT 'app'::text CONSTRAINT app_metrics_scope_not_null NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.auth_events (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        event_type text NOT NULL,
        ip_address text,
        user_agent text,
        metadata jsonb DEFAULT '{}'::jsonb,
        user_id uuid,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.backlog_activities (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        backlog_item_id uuid NOT NULL,
        actor_id uuid,
        action text NOT NULL,
        summary text,
        metadata jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.backlog_claims (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        backlog_item_id uuid NOT NULL,
        actor_id uuid,
        actor_label text,
        agent text NOT NULL,
        host text NOT NULL,
        claimant text NOT NULL,
        workspace text,
        branch text,
        commit_sha text,
        note text,
        state text DEFAULT 'active'::text NOT NULL,
        claimed_at timestamp without time zone NOT NULL,
        renewed_at timestamp without time zone NOT NULL,
        expires_at timestamp without time zone NOT NULL,
        released_at timestamp without time zone,
        implemented_at timestamp without time zone,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE SEQUENCE public.backlog_item_number_seq
        START WITH 1
        INCREMENT BY 1
        NO MINVALUE
        NO MAXVALUE
        CACHE 1
    """)

    execute(~S"""
    CREATE TABLE public.backlog_item_projects (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        backlog_item_id uuid NOT NULL,
        project_id uuid NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.backlog_items (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        number text NOT NULL,
        slug text,
        title text NOT NULL,
        impact bigint,
        complexity bigint,
        status text DEFAULT 'open'::text NOT NULL,
        source text,
        dependencies text[] DEFAULT ARRAY[]::text[],
        superseded_by text,
        repo text DEFAULT 'ops_center'::text,
        body text,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        family text,
        code_reality text,
        code_reality_checked_at timestamp without time zone,
        soak_until timestamp(0) without time zone,
        soak_rule text,
        ticket_provider text,
        external_key text,
        external_url text,
        provider_status text,
        sync_state text DEFAULT 'local'::text NOT NULL,
        last_sync_error text,
        provider_updated_at timestamp(0) without time zone
    )
    """)

    execute(~S"""
    CREATE TABLE public.backup_codes (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        code_hash text NOT NULL,
        used_at timestamp without time zone,
        user_id uuid NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.backups (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        backup_type text DEFAULT 'full'::text NOT NULL,
        database_name text NOT NULL,
        status text DEFAULT 'pending'::text NOT NULL,
        started_at timestamp(0) without time zone NOT NULL,
        completed_at timestamp(0) without time zone,
        size_bytes bigint,
        tarsnap_archive text,
        error_message text,
        metadata jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.build_artifacts (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        artifact_hash text NOT NULL,
        source_ref text,
        source_branch text,
        size_bytes bigint,
        present_on_servers text[] DEFAULT ARRAY[]::text[],
        status text DEFAULT 'pending'::text NOT NULL,
        build_started_at timestamp without time zone,
        build_finished_at timestamp without time zone,
        build_log_excerpt text,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        project_id uuid NOT NULL,
        gc_eligible_at timestamp without time zone,
        artifact_kind text DEFAULT 'image'::text NOT NULL,
        source_ref_from text,
        commit_count bigint,
        changed_paths text[],
        tickets text[]
    )
    """)

    execute(~S"""
    CREATE TABLE public.build_jobs (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        status text DEFAULT 'pending'::text,
        log text,
        started_at timestamp(0) without time zone,
        completed_at timestamp(0) without time zone,
        duration_seconds bigint,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        project_id uuid
    )
    """)

    execute(~S"""
    CREATE TABLE public.build_queue (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        source_ref text NOT NULL,
        source_branch text,
        status text DEFAULT 'queued'::text NOT NULL,
        claimed_by text,
        claimed_at timestamp without time zone,
        finished_at timestamp without time zone,
        artifact_hash text,
        error_message text,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        project_id uuid NOT NULL,
        current_step text,
        step_started_at timestamp without time zone,
        steps_completed jsonb[] DEFAULT ARRAY[]::jsonb[],
        log_tail text[] DEFAULT ARRAY[]::text[]
    )
    """)

    execute(~S"""
    CREATE TABLE public.campaign_activity (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        campaign_id uuid NOT NULL,
        actor_email text,
        action text NOT NULL,
        from_stage text,
        to_stage text,
        summary text,
        metadata jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.campaign_events (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        campaign_id uuid NOT NULL,
        source text NOT NULL,
        source_ref text NOT NULL,
        occurred_at timestamp without time zone NOT NULL,
        bucket timestamp without time zone,
        grain text,
        class text,
        salt_day date,
        project_slug text NOT NULL,
        domain text,
        route text,
        referrer_host text,
        country text,
        status_mix jsonb DEFAULT '{}'::jsonb,
        p95_ms bigint,
        artifact_hash text,
        desired_version text,
        source_ref_git text,
        placement_name text,
        server_name text,
        campaign_variant text,
        metric_key text,
        value numeric,
        value_kind text,
        trust text DEFAULT 'first_party'::text NOT NULL,
        payload jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.campaigns (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        slug text NOT NULL,
        name text NOT NULL,
        hypothesis text,
        project_slug text NOT NULL,
        family text,
        domain text,
        audience text,
        stage text DEFAULT 'draft'::text NOT NULL,
        mode text DEFAULT 'off'::text NOT NULL,
        paused boolean DEFAULT false NOT NULL,
        blocked boolean DEFAULT false NOT NULL,
        paused_at timestamp without time zone,
        blocked_reason text,
        stage_entered_at timestamp without time zone,
        shadow_until timestamp without time zone,
        impact bigint,
        complexity bigint,
        owner_email text,
        actor_email text,
        session_id text,
        approval_id text,
        proposal_ref text,
        claim_ref text,
        situation_ref text,
        alert_refs jsonb DEFAULT '{}'::jsonb,
        primary_metric_key text,
        stage_of_product text,
        external_platform text,
        external_campaign_ref text,
        deleted_at timestamp without time zone,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.capability_grants (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        token_hash text NOT NULL,
        grant_type text NOT NULL,
        subject text NOT NULL,
        slug text,
        server_name text,
        placement_name text,
        capabilities text[] NOT NULL,
        issued_at timestamp without time zone NOT NULL,
        expires_at timestamp without time zone,
        revoked_at timestamp without time zone,
        status text DEFAULT 'active'::text NOT NULL,
        rotation_generation bigint DEFAULT 0 NOT NULL,
        last_used_at timestamp without time zone,
        calling_ip text,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        token_sealed bytea
    )
    """)

    execute(~S"""
    CREATE TABLE public.certificate_status (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        domain text NOT NULL,
        not_after timestamp(0) without time zone,
        issuer text,
        project_slug text,
        checked_at timestamp(0) without time zone,
        error text,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.change_events (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        kind text NOT NULL,
        action text NOT NULL,
        project_slug text,
        subjects text[] DEFAULT ARRAY[]::text[] NOT NULL,
        actor text,
        occurred_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.container_bindings (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        project_slug text NOT NULL,
        env_var_name text NOT NULL,
        secret_service text NOT NULL,
        secret_key text NOT NULL,
        description text,
        is_active boolean DEFAULT true NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        project_id uuid,
        via character varying(255) DEFAULT 'env_file'::character varying NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.converger_divergences (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        converger text NOT NULL,
        divergence_key text NOT NULL,
        node_name text,
        mode text,
        summary text,
        payload jsonb DEFAULT '{}'::jsonb,
        first_seen_at timestamp without time zone,
        last_seen_at timestamp without time zone,
        converge_attempted_at timestamp without time zone,
        converge_outcome text,
        converge_error text,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.cost_allocations (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        mission_group text NOT NULL,
        period_start date NOT NULL,
        period_end date NOT NULL,
        cpu_seconds double precision,
        mem_footprint_mb double precision,
        mean_mem_anon_mb double precision,
        peak_mem_mb double precision,
        read_bytes bigint,
        write_bytes bigint,
        monthly_cost_cents bigint DEFAULT 0 NOT NULL,
        currency text DEFAULT 'EUR'::text NOT NULL,
        source_snapshot_json jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.databases (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        name text NOT NULL,
        owner text,
        size_mb bigint,
        connection_count bigint,
        primary_server_id uuid,
        status text DEFAULT 'offline'::text,
        replication_lag_seconds bigint,
        last_backup_at timestamp(0) without time zone,
        metadata jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        max_connections bigint,
        pgbouncer_cl_waiting bigint,
        engine text DEFAULT 'postgresql'::text NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.dep_package_advisories (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        package_name text NOT NULL,
        ecosystem text NOT NULL,
        version text NOT NULL,
        ghsa_id text NOT NULL,
        cve_aliases text[] DEFAULT ARRAY[]::text[] NOT NULL,
        summary text,
        cvss_score double precision,
        cvss_rating text,
        affected_range text,
        html_url text,
        published_at timestamp without time zone,
        withdrawn_at timestamp without time zone,
        last_seen_at timestamp without time zone NOT NULL,
        inserted_at timestamp without time zone NOT NULL,
        updated_at timestamp without time zone NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.dep_package_cache (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        name text NOT NULL,
        ecosystem text NOT NULL,
        latest_version text,
        hex_url text,
        advisories_url text,
        not_on_hex boolean DEFAULT false NOT NULL,
        last_checked_at timestamp without time zone,
        inserted_at timestamp without time zone NOT NULL,
        updated_at timestamp without time zone NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.dependency_snapshots (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        build_queue_id uuid NOT NULL,
        project_id uuid NOT NULL,
        elixir_lock jsonb,
        elixir_direct text[] DEFAULT ARRAY[]::text[],
        elixir_outdated jsonb,
        elixir_advisories jsonb,
        js_lock jsonb,
        js_direct text[],
        js_outdated jsonb,
        js_advisories jsonb,
        captured_at timestamp without time zone NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.deployments (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        version text NOT NULL,
        status text DEFAULT 'pending'::text,
        strategy text DEFAULT 'rolling'::text,
        triggered_by text,
        started_at timestamp(0) without time zone,
        completed_at timestamp(0) without time zone,
        duration_seconds bigint,
        log text,
        error_message text,
        metadata jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        project_id uuid
    )
    """)

    execute(~S"""
    CREATE TABLE public.health_checks (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        check_type text,
        status text,
        output text,
        checked_at timestamp(0) without time zone,
        response_time_ms bigint,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        server_id uuid,
        vm_id uuid,
        name text,
        probe_id text,
        project_id uuid,
        metadata jsonb DEFAULT '{}'::jsonb
    )
    """)

    execute(~S"""
    CREATE TABLE public.host_facts (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        server_name text NOT NULL,
        collected_at timestamp(0) without time zone,
        pools jsonb[] DEFAULT ARRAY[]::jsonb[],
        datasets jsonb[] DEFAULT ARRAY[]::jsonb[],
        mounts jsonb[] DEFAULT ARRAY[]::jsonb[],
        meili jsonb DEFAULT '{}'::jsonb,
        worst_pool_cap_pct bigint,
        meili_mount_pct bigint,
        meili_snapshot_count bigint,
        meili_usedbysnapshots_bytes bigint,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        server_id uuid,
        services jsonb DEFAULT '{}'::jsonb,
        failed_units text[] DEFAULT ARRAY[]::text[],
        control_plane_edge jsonb DEFAULT '{}'::jsonb,
        edge_healthy boolean,
        meili_recv jsonb DEFAULT '{}'::jsonb,
        meili_recv_snapshot_count bigint,
        meili_recv_newest_hwm text,
        archives jsonb DEFAULT '{}'::jsonb,
        newest_archive_name text,
        newest_archive_at timestamp(0) without time zone,
        archives_error text,
        running_units jsonb[] DEFAULT ARRAY[]::jsonb[],
        volumes jsonb[] DEFAULT ARRAY[]::jsonb[],
        pgbouncer jsonb DEFAULT '{}'::jsonb,
        pgbouncer_client_pct bigint,
        pgbouncer_clients bigint,
        pgbouncer_max_client_conn bigint,
        updates jsonb DEFAULT '{}'::jsonb,
        kernel_stale boolean,
        reboot_required boolean,
        packages jsonb DEFAULT '{}'::jsonb,
        python_packages jsonb DEFAULT '{}'::jsonb,
        os_release jsonb DEFAULT '{}'::jsonb
    )
    """)

    execute(~S"""
    CREATE TABLE public.incidents (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        alert_id uuid NOT NULL,
        opened_at timestamp(0) without time zone NOT NULL,
        resolved_at timestamp(0) without time zone,
        mttr_seconds bigint,
        rule_module text,
        scope_key text,
        severity_peak text,
        draft_markdown text,
        status text DEFAULT 'draft'::text,
        reviewed_at timestamp(0) without time zone,
        reviewed_by_user_id uuid,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        category text,
        project_id uuid,
        superseded_by_id uuid,
        discarded_reason text,
        series_key text,
        recurrence_count bigint DEFAULT 0 NOT NULL,
        last_recurred_at timestamp(0) without time zone,
        reviewed_by_kind text,
        published_at timestamp(0) without time zone,
        follow_up_numbers text[] DEFAULT ARRAY[]::text[] NOT NULL,
        agent_reviewed_at timestamp(0) without time zone,
        publisher_user_id uuid
    )
    """)

    execute(~S"""
    CREATE TABLE public.index_artifacts (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        artifact_hash text NOT NULL,
        slug text DEFAULT 'meilisearch'::text NOT NULL,
        size_bytes bigint,
        present_on_servers text[] DEFAULT ARRAY[]::text[],
        cut_at timestamp without time zone,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.index_replica_states (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        server_name text NOT NULL,
        doc_count bigint NOT NULL,
        is_indexing boolean DEFAULT false NOT NULL,
        observed_at timestamp without time zone NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        meili_role text,
        received_hwm text,
        adopted_hwm text,
        facet_digest jsonb
    )
    """)

    execute(~S"""
    CREATE TABLE public.log_findings (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        rule_name text NOT NULL,
        scope_key text,
        severity text NOT NULL,
        status text DEFAULT 'new'::text NOT NULL,
        message text NOT NULL,
        evidence jsonb DEFAULT '{}'::jsonb,
        stack_context jsonb DEFAULT '{}'::jsonb,
        agent_context text,
        metadata jsonb DEFAULT '{}'::jsonb,
        detected_at timestamp(0) without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        resolved_at timestamp(0) without time zone,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        category text,
        project_id uuid
    )
    """)

    execute(~S"""
    CREATE TABLE public.log_templates (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        service text NOT NULL,
        hash text NOT NULL,
        template text NOT NULL,
        tokens text[] DEFAULT ARRAY[]::text[] NOT NULL,
        count bigint DEFAULT 0 NOT NULL,
        first_seen_at timestamp without time zone NOT NULL,
        last_seen_at timestamp without time zone NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.maintenance_leases (
        name text NOT NULL,
        holder text NOT NULL,
        operation text NOT NULL,
        acquired_at timestamp without time zone NOT NULL,
        expires_at timestamp without time zone NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.maintenance_windows (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        scheduled_at timestamp(0) without time zone NOT NULL,
        duration_minutes bigint DEFAULT 60,
        reason text,
        status text DEFAULT 'scheduled'::text,
        affected_servers text[] DEFAULT ARRAY[]::text[],
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        created_by_id uuid,
        project_id uuid
    )
    """)

    execute(~S"""
    CREATE TABLE public.managed_services (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        name text NOT NULL,
        kind text NOT NULL,
        hosts text[] DEFAULT ARRAY[]::text[],
        liveness jsonb DEFAULT '{}'::jsonb,
        recovery text,
        criticality text DEFAULT 'normal'::text,
        owner text,
        enabled boolean DEFAULT true,
        converge jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        agent_restartable boolean DEFAULT false NOT NULL,
        restart_mode text DEFAULT 'restart'::text NOT NULL,
        max_restarts_per_hour bigint DEFAULT 2 NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.mcp_tool_calls (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        tool_name text NOT NULL,
        actor_id uuid,
        actor_email text,
        outcome text NOT NULL,
        error_class text,
        error_message text,
        duration_ms bigint,
        result_bytes bigint,
        argument_keys text[] DEFAULT ARRAY[]::text[],
        called_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.metrics (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        metric_type text,
        value double precision,
        unit text,
        recorded_at timestamp(0) without time zone,
        labels jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        server_id uuid,
        vm_id uuid,
        project_id uuid
    )
    """)

    execute(~S"""
    CREATE TABLE public.monitoring_dispatch_state (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        scope text NOT NULL,
        dispatched_at timestamp without time zone NOT NULL,
        node_name text,
        findings_count bigint,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.notification_preferences (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        categories text[],
        min_tier text DEFAULT 'notify'::text NOT NULL,
        include_affected boolean DEFAULT false NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        user_id uuid NOT NULL,
        project_id uuid
    )
    """)

    execute(~S"""
    CREATE TABLE public.oauth_authorization_codes (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        client_id uuid NOT NULL,
        user_id uuid NOT NULL,
        redirect_uri text NOT NULL,
        code_challenge text NOT NULL,
        scope text NOT NULL,
        resource_uri text NOT NULL,
        expires_at timestamp without time zone NOT NULL,
        consumed_at timestamp without time zone
    )
    """)

    execute(~S"""
    CREATE TABLE public.oauth_clients (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        client_name text NOT NULL,
        redirect_uris text[] NOT NULL,
        grant_types text[],
        response_types text[],
        token_endpoint_auth_method text,
        scope text,
        cimd_url text,
        last_used_at timestamp without time zone,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.oauth_consents (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        user_id uuid NOT NULL,
        client_id uuid NOT NULL,
        scope text NOT NULL,
        granted_at timestamp without time zone NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.oauth_refresh_tokens (
        token_hash text NOT NULL,
        client_id uuid NOT NULL,
        user_id uuid NOT NULL,
        scope text NOT NULL,
        resource_uri text NOT NULL,
        expires_at timestamp without time zone NOT NULL,
        chain_id uuid NOT NULL,
        rotated_to_id uuid,
        rotated_at timestamp without time zone,
        revoked_at timestamp without time zone,
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        generation bigint DEFAULT 0 NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.oban_jobs (
        id bigint NOT NULL,
        state public.oban_job_state DEFAULT 'available'::public.oban_job_state NOT NULL,
        queue text DEFAULT 'default'::text NOT NULL,
        worker text NOT NULL,
        args jsonb DEFAULT '{}'::jsonb NOT NULL,
        errors jsonb[] DEFAULT ARRAY[]::jsonb[] NOT NULL,
        attempt integer DEFAULT 0 NOT NULL,
        max_attempts integer DEFAULT 20 NOT NULL,
        inserted_at timestamp without time zone DEFAULT timezone('UTC'::text, now()) NOT NULL,
        scheduled_at timestamp without time zone DEFAULT timezone('UTC'::text, now()) NOT NULL,
        attempted_at timestamp without time zone,
        completed_at timestamp without time zone,
        attempted_by text[],
        discarded_at timestamp without time zone,
        priority integer DEFAULT 0 NOT NULL,
        tags text[] DEFAULT ARRAY[]::text[],
        meta jsonb DEFAULT '{}'::jsonb,
        cancelled_at timestamp without time zone,
        CONSTRAINT attempt_range CHECK (((attempt >= 0) AND (attempt <= max_attempts))),
        CONSTRAINT positive_max_attempts CHECK ((max_attempts > 0)),
        CONSTRAINT queue_length CHECK (((char_length(queue) > 0) AND (char_length(queue) < 128))),
        CONSTRAINT worker_length CHECK (((char_length(worker) > 0) AND (char_length(worker) < 128)))
    )
    """)

    execute(~S"""
    COMMENT ON TABLE public.oban_jobs IS '14'
    """)

    execute(~S"""
    CREATE SEQUENCE public.oban_jobs_id_seq
        START WITH 1
        INCREMENT BY 1
        NO MINVALUE
        NO MAXVALUE
        CACHE 1
    """)

    execute(~S"""
    ALTER SEQUENCE public.oban_jobs_id_seq OWNED BY public.oban_jobs.id
    """)

    execute(~S"""
    CREATE UNLOGGED TABLE public.oban_peers (
        name text NOT NULL,
        node text NOT NULL,
        started_at timestamp without time zone NOT NULL,
        expires_at timestamp without time zone NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.operator_actions (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        action_type text NOT NULL,
        target_version text,
        reason text,
        actor_id uuid,
        actor_email text,
        outcome text DEFAULT 'pending'::text NOT NULL,
        outcome_reason text,
        executed_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        project_id uuid,
        server_id uuid
    )
    """)

    execute(~S"""
    CREATE TABLE public.placements (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        server_name text NOT NULL,
        name text NOT NULL,
        role text,
        caps text[],
        cpu_units bigint,
        memory_mb bigint,
        disk_size_mb bigint,
        sidecar_path text,
        desired_version text,
        version_pinned boolean DEFAULT false NOT NULL,
        config jsonb DEFAULT '{}'::jsonb NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        project_id uuid NOT NULL,
        health_check_strategy text
    )
    """)

    execute(~S"""
    CREATE TABLE public.planning_document_revisions (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        document_id uuid NOT NULL,
        actor_id uuid,
        prior_body text,
        prior_title text,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.planning_documents (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        path text NOT NULL,
        category text,
        title text NOT NULL,
        body text,
        repo text DEFAULT 'ops_center'::text,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.project_git_states (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        project_id uuid NOT NULL,
        github_sha text,
        github_committed_at timestamp without time zone,
        checked_at timestamp without time zone,
        error text,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.project_intents (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        desired_version text,
        desired_config_hash text,
        replica_servers text[] DEFAULT ARRAY[]::text[],
        source_ref text,
        source_branch text,
        paused boolean DEFAULT false NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        project_id uuid NOT NULL,
        desired_source_ref text,
        health_check_grace_seconds bigint,
        version_pinned boolean DEFAULT false NOT NULL,
        deploy_coalesce_seconds bigint,
        desired_version_set_at timestamp without time zone
    )
    """)

    execute(~S"""
    CREATE TABLE public.project_memberships (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        role text DEFAULT 'member'::text NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        project_id uuid NOT NULL,
        user_id uuid NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.project_node_status (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        node text NOT NULL,
        project_slug text,
        needs_login boolean,
        last_success_at timestamp(0) without time zone,
        last_run_at timestamp(0) without time zone,
        last_error text,
        consecutive_failures bigint,
        reported_at timestamp(0) without time zone,
        raw jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        report_cadence_seconds bigint,
        telemetry jsonb DEFAULT '{}'::jsonb,
        last_observed_at timestamp(0) without time zone
    )
    """)

    execute(~S"""
    CREATE TABLE public.project_usage_months (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        period_start date NOT NULL,
        slug text NOT NULL,
        mission_group text NOT NULL,
        cpu_seconds double precision DEFAULT 0.0 NOT NULL,
        mem_footprint_mb double precision DEFAULT 0.0 NOT NULL,
        mean_mem_anon_mb double precision DEFAULT 0.0 NOT NULL,
        peak_mem_mb double precision DEFAULT 0.0 NOT NULL,
        read_bytes bigint DEFAULT 0 NOT NULL,
        write_bytes bigint DEFAULT 0 NOT NULL,
        sample_count bigint DEFAULT 0 NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.projects (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        name text NOT NULL,
        slug text NOT NULL,
        repo text NOT NULL,
        branch text DEFAULT 'main'::text,
        domain text NOT NULL,
        database_name text,
        memory_mb bigint DEFAULT 512,
        cpu_units bigint DEFAULT 1,
        health_path text DEFAULT '/health'::text,
        status text DEFAULT 'stopped'::text,
        config jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        database_id uuid,
        playbook text DEFAULT 'deploy-project.yml'::text,
        deploy_strategy text DEFAULT 'self_deploy'::text,
        port bigint DEFAULT 4000,
        provisioned boolean DEFAULT false,
        provisioned_at timestamp(0) without time zone,
        vm_ip text,
        release_module text,
        release_name text,
        target_servers text[] DEFAULT '{server1}'::text[],
        network_id bigint,
        release_cookie text,
        cluster_bridge_name text,
        domains text[] DEFAULT ARRAY[]::text[],
        project_type text DEFAULT 'standard'::text,
        backend_release_name text,
        workspace_image_variant text,
        skip_env_regen boolean DEFAULT false,
        discord_webhook_url text,
        discord_channel_id text,
        use_cluster_ip boolean DEFAULT false NOT NULL,
        disk_size_mb bigint DEFAULT 512,
        sidecar_path text,
        health_check_strategy text DEFAULT 'http'::text NOT NULL,
        artifact_source_slug text,
        mission_group text,
        rollout_strategy text DEFAULT 'standard'::text NOT NULL,
        composition jsonb[] DEFAULT ARRAY[]::jsonb[],
        agent_query_enabled boolean DEFAULT false,
        importance text DEFAULT 'standard'::text NOT NULL,
        audience text DEFAULT 'public'::text NOT NULL,
        stack text DEFAULT 'phoenix'::text NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.public_endpoint_status (
        id uuid NOT NULL,
        domain character varying(255) NOT NULL,
        probed_at timestamp without time zone NOT NULL,
        status_code integer,
        latency_ms integer NOT NULL,
        outcome character varying(255) NOT NULL,
        error character varying(255),
        vantage text DEFAULT 'internal'::text NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.push_devices (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        expo_push_token text NOT NULL,
        platform text,
        label text,
        last_seen_at timestamp without time zone,
        revoked_at timestamp without time zone,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        user_id uuid NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.query_audits (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        project_slug text NOT NULL,
        sql_text text,
        outcome text NOT NULL,
        row_count bigint,
        truncated boolean DEFAULT false,
        duration_ms bigint,
        outcome_reason text,
        actor_id uuid,
        actor_email text,
        executed_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.reboot_waves (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        target_key text NOT NULL,
        dry_run boolean DEFAULT true NOT NULL,
        status text DEFAULT 'active'::text NOT NULL,
        active_slot boolean,
        hosts jsonb[] DEFAULT ARRAY[]::jsonb[],
        events jsonb[] DEFAULT ARRAY[]::jsonb[],
        abort_reason text,
        started_by text,
        completed_at timestamp without time zone,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        approval_proposal_id uuid
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_chunks (
        id uuid NOT NULL,
        sequence integer,
        content text,
        embedding public.vector(1536),
        token_count integer DEFAULT 0,
        start_offset integer DEFAULT 0,
        end_offset integer DEFAULT 0,
        metadata jsonb DEFAULT '{}'::jsonb,
        owner_id uuid NOT NULL,
        scope_id uuid,
        document_id uuid NOT NULL,
        inserted_at timestamp without time zone DEFAULT now() NOT NULL,
        embedding_model_id character varying(255)
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_collections (
        id uuid NOT NULL,
        name character varying(255) NOT NULL,
        collection_type character varying(255) DEFAULT 'user'::character varying NOT NULL,
        owner_id uuid NOT NULL,
        scope_id uuid,
        metadata jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone NOT NULL,
        updated_at timestamp without time zone NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_conflicts (
        id uuid NOT NULL,
        owner_id uuid NOT NULL,
        scope_id uuid NOT NULL,
        entry_a_id uuid NOT NULL,
        entry_b_id uuid NOT NULL,
        reason character varying(255) NOT NULL,
        score double precision NOT NULL,
        status character varying(255) DEFAULT 'open'::character varying NOT NULL,
        resolved_by uuid,
        detected_at timestamp(6) without time zone,
        updated_at timestamp(6) without time zone
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_consolidation_runs (
        id uuid NOT NULL,
        owner_id uuid NOT NULL,
        scope_id uuid NOT NULL,
        "timestamp" timestamp(6) without time zone NOT NULL,
        decayed integer DEFAULT 0,
        removed integer DEFAULT 0,
        merged integer DEFAULT 0,
        semantic_created integer DEFAULT 0,
        conflicts_detected integer DEFAULT 0,
        duration_ms integer
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_documents (
        id uuid NOT NULL,
        title character varying(255),
        content text,
        content_hash character varying(255),
        source_type character varying(255) DEFAULT 'manual'::character varying NOT NULL,
        source_id character varying(255),
        source_version character varying(255),
        status character varying(255) DEFAULT 'pending'::character varying NOT NULL,
        token_count integer DEFAULT 0,
        metadata jsonb DEFAULT '{}'::jsonb,
        owner_id uuid NOT NULL,
        scope_id uuid,
        collection_id uuid NOT NULL,
        inserted_at timestamp without time zone NOT NULL,
        updated_at timestamp without time zone NOT NULL,
        failed_attempts integer DEFAULT 0 NOT NULL,
        summary text,
        summary_embedding public.vector(1536)
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_dream_runs (
        id uuid NOT NULL,
        owner_id uuid,
        scope_id uuid NOT NULL,
        input_hash character varying(255) NOT NULL,
        status character varying(255) DEFAULT 'pending'::character varying NOT NULL,
        stages jsonb DEFAULT '{}'::jsonb,
        metrics jsonb DEFAULT '{}'::jsonb,
        started_at timestamp without time zone,
        finished_at timestamp without time zone,
        error text
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_edges (
        id uuid NOT NULL,
        relation character varying(255) NOT NULL,
        weight double precision DEFAULT 1.0,
        metadata jsonb DEFAULT '{}'::jsonb,
        source_entry_id uuid NOT NULL,
        target_entry_id uuid NOT NULL,
        inserted_at timestamp without time zone NOT NULL,
        updated_at timestamp without time zone NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_entities (
        id uuid NOT NULL,
        name character varying(255) NOT NULL,
        entity_type character varying(255) NOT NULL,
        description text,
        properties jsonb DEFAULT '{}'::jsonb,
        mention_count integer DEFAULT 1,
        first_seen_at timestamp without time zone,
        last_seen_at timestamp without time zone,
        embedding public.vector(1536),
        owner_id uuid NOT NULL,
        scope_id uuid,
        collection_id uuid NOT NULL,
        inserted_at timestamp without time zone NOT NULL,
        updated_at timestamp without time zone NOT NULL,
        embedding_model_id character varying(255)
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_entries (
        id uuid NOT NULL,
        scope_id uuid,
        owner_id uuid,
        entry_type character varying(255) DEFAULT 'note'::character varying NOT NULL,
        content text NOT NULL,
        summary text,
        source character varying(255) DEFAULT 'system'::character varying,
        source_id character varying(255),
        embedding public.vector(1536),
        metadata jsonb DEFAULT '{}'::jsonb,
        access_count integer DEFAULT 0,
        last_accessed_at timestamp without time zone,
        confidence double precision DEFAULT 1.0,
        half_life_days double precision DEFAULT 7.0,
        pinned boolean DEFAULT false,
        emotional_valence character varying(255) DEFAULT 'neutral'::character varying,
        schema_fit double precision DEFAULT 0.5,
        outcome_score integer,
        confidence_state character varying(255) DEFAULT 'active'::character varying,
        context_hints jsonb DEFAULT '{}'::jsonb,
        embedding_model_id character varying(255),
        inserted_at timestamp without time zone NOT NULL,
        updated_at timestamp without time zone NOT NULL,
        search_vector tsvector GENERATED ALWAYS AS (to_tsvector('english'::regconfig, ((COALESCE(content, ''::text) || ' '::text) || COALESCE(summary, ''::text)))) STORED,
        memory_level character varying(255) DEFAULT 'workspace'::character varying NOT NULL,
        stability character varying(255) DEFAULT 'evolving'::character varying NOT NULL,
        epistemic character varying(255) DEFAULT 'inferred'::character varying NOT NULL,
        valid_from timestamp without time zone,
        valid_to timestamp without time zone,
        verified_at timestamp without time zone,
        verification character varying(255) DEFAULT 'none'::character varying NOT NULL,
        version integer DEFAULT 1 NOT NULL,
        deleted_at timestamp without time zone
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_entry_tags (
        entry_id uuid NOT NULL,
        tag character varying(255) NOT NULL,
        scope_id uuid,
        owner_id uuid
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_events (
        id uuid NOT NULL,
        owner_id uuid NOT NULL,
        scope_id uuid,
        session_id uuid,
        agent character varying(255),
        event_type character varying(255) NOT NULL,
        role character varying(255),
        content text,
        occurred_at timestamp without time zone NOT NULL,
        source_uri character varying(255),
        source_ref character varying(255),
        parent_event_id uuid,
        metadata jsonb DEFAULT '{}'::jsonb,
        content_hash character varying(255) NOT NULL,
        created_at timestamp(0) without time zone NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_evidence (
        id uuid NOT NULL,
        entry_id uuid NOT NULL,
        event_id uuid,
        relation character varying(255) NOT NULL,
        excerpt text,
        source_type character varying(255),
        source_ref character varying(255),
        weight double precision DEFAULT 1.0 NOT NULL,
        created_at timestamp without time zone NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_handoffs (
        id uuid NOT NULL,
        scope_id uuid NOT NULL,
        session_id uuid,
        what text NOT NULL,
        next text,
        artifacts text,
        blockers text,
        created_at timestamp(6) without time zone,
        updated_at timestamp(6) without time zone
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_mipmaps (
        entry_id uuid NOT NULL,
        level character varying(255) NOT NULL,
        content text,
        metadata jsonb,
        embedding public.vector(1536)
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_page_sources (
        id uuid NOT NULL,
        page_id uuid NOT NULL,
        entry_id uuid,
        event_id uuid,
        source_type character varying(255) NOT NULL,
        source_ref character varying(255),
        role character varying(255) DEFAULT 'supporting'::character varying NOT NULL,
        created_at timestamp without time zone NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_pages (
        id uuid NOT NULL,
        owner_id uuid NOT NULL,
        scope_id uuid,
        slug character varying(255) NOT NULL,
        title character varying(255) NOT NULL,
        kind character varying(255) DEFAULT 'topic'::character varying NOT NULL,
        body_md text NOT NULL,
        summary text,
        token_count integer NOT NULL,
        version integer DEFAULT 1 NOT NULL,
        source_hash character varying(255) NOT NULL,
        created_at timestamp without time zone NOT NULL,
        updated_at timestamp without time zone NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_pipeline_runs (
        id uuid NOT NULL,
        status character varying(255) DEFAULT 'pending'::character varying NOT NULL,
        step_details jsonb DEFAULT '{}'::jsonb,
        error text,
        tokens_used integer DEFAULT 0,
        cost_usd double precision DEFAULT 0.0,
        started_at timestamp without time zone,
        completed_at timestamp without time zone,
        owner_id uuid NOT NULL,
        scope_id uuid,
        document_id uuid NOT NULL,
        inserted_at timestamp without time zone NOT NULL,
        updated_at timestamp without time zone NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_recall_anchors (
        id uuid NOT NULL,
        entry_id uuid,
        anchor_type character varying(255) NOT NULL,
        anchor_value character varying(255) NOT NULL,
        confidence double precision DEFAULT 0.5 NOT NULL,
        created_at timestamp without time zone NOT NULL,
        page_id uuid
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_reconciliations (
        id uuid NOT NULL,
        scope_id uuid NOT NULL,
        thesis_entry_id uuid NOT NULL,
        antithesis_entry_id uuid NOT NULL,
        synthesis_entry_id uuid,
        reasoning text,
        unresolved boolean DEFAULT true NOT NULL,
        status character varying(255) DEFAULT 'unresolved'::character varying NOT NULL,
        created_at timestamp without time zone NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_relations (
        id uuid NOT NULL,
        relation_type character varying(255) NOT NULL,
        weight double precision DEFAULT 1.0,
        properties jsonb DEFAULT '{}'::jsonb,
        owner_id uuid NOT NULL,
        scope_id uuid,
        from_entity_id uuid NOT NULL,
        to_entity_id uuid NOT NULL,
        source_chunk_id uuid,
        inserted_at timestamp without time zone NOT NULL,
        updated_at timestamp without time zone NOT NULL,
        triplet_embedding public.vector(1536),
        triplet_embedding_model_id character varying(255),
        CONSTRAINT no_self_relation CHECK ((from_entity_id <> to_entity_id))
    )
    """)

    execute(~S"""
    CREATE TABLE public.recollect_staging (
        id uuid NOT NULL,
        owner_id uuid NOT NULL,
        scope_id uuid NOT NULL,
        content text NOT NULL,
        metadata jsonb DEFAULT '{}'::jsonb,
        source character varying(255),
        priority double precision DEFAULT 0.5 NOT NULL,
        status character varying(255) DEFAULT 'staged'::character varying NOT NULL,
        inserted_at timestamp without time zone DEFAULT now() NOT NULL,
        drained_at timestamp without time zone
    )
    """)

    execute(~S"""
    CREATE TABLE public.reconciler_decisions (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        decision text NOT NULL,
        reason text,
        desired_version text,
        observed_version text,
        desired_config_hash text,
        observed_config_hash text,
        health text,
        shadow boolean DEFAULT true NOT NULL,
        metadata jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        project_id uuid NOT NULL,
        server_id uuid NOT NULL,
        actuator_outcome text DEFAULT 'not_attempted'::text NOT NULL,
        actuator_error text,
        placement_name text DEFAULT 'default'::text NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.releases (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        version text NOT NULL,
        commit_sha text,
        commit_message text,
        branch text DEFAULT 'main'::text,
        built_at timestamp(0) without time zone,
        size_mb bigint,
        path text,
        status text DEFAULT 'building'::text,
        metadata jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        project_id uuid
    )
    """)

    execute(~S"""
    CREATE TABLE public.replica_states (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        vm_name text,
        observed_version text,
        observed_config_hash text,
        health text DEFAULT 'unknown'::text NOT NULL,
        cluster_peers text[] DEFAULT ARRAY[]::text[],
        last_heartbeat_at timestamp without time zone,
        metadata jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        project_id uuid NOT NULL,
        server_id uuid NOT NULL,
        last_apply_attempted_at timestamp without time zone,
        observed_ip character varying(255),
        beam_node_name text,
        disk_used_mb bigint,
        disk_total_mb bigint,
        mem_used_mb bigint,
        mem_total_mb bigint,
        migrations_pending bigint,
        cgroup_mem_used_mb bigint,
        cgroup_mem_limit_mb bigint,
        cgroup_mem_peak_mb bigint,
        cgroup_mem_anon_mb bigint,
        cgroup_mem_file_mb bigint,
        cgroup_cpu_usage_usec bigint,
        cgroup_io_read_bytes bigint,
        cgroup_io_write_bytes bigint,
        psi_cpu_some_avg10 double precision,
        psi_mem_some_avg10 double precision,
        psi_io_some_avg10 double precision,
        cgroup_oom_kill bigint,
        mem_available_mb bigint,
        app_last_heartbeat_at timestamp without time zone,
        draining boolean,
        drain_safe boolean,
        placement_name text DEFAULT 'default'::text NOT NULL,
        app_status text,
        liveness jsonb,
        undurable_bytes bigint,
        app_probe_status text,
        app_probe_at timestamp without time zone
    )
    """)

    execute(~S"""
    CREATE TABLE public.replica_usage_samples (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        placement_name text DEFAULT 'default'::text NOT NULL,
        sampled_at timestamp without time zone NOT NULL,
        cgroup_cpu_usage_usec bigint,
        cgroup_mem_used_mb bigint,
        cgroup_mem_anon_mb bigint,
        cgroup_mem_peak_mb bigint,
        cgroup_io_read_bytes bigint,
        cgroup_io_write_bytes bigint,
        cgroup_oom_kill bigint,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        project_id uuid NOT NULL,
        server_id uuid NOT NULL,
        psi_cpu_some_avg10 double precision,
        psi_mem_some_avg10 double precision,
        psi_io_some_avg10 double precision
    )
    """)

    execute(~S"""
    CREATE TABLE public.secrets (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        service text NOT NULL,
        key text NOT NULL,
        encrypted_value bytea NOT NULL,
        description text,
        is_active boolean DEFAULT true NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        rotatable boolean DEFAULT true NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.server_network_pools (
        id uuid NOT NULL,
        project_id uuid NOT NULL,
        server_id uuid NOT NULL,
        base_ip character varying(255) NOT NULL,
        prefix_len integer DEFAULT 29 NOT NULL,
        pool_size integer DEFAULT 6 NOT NULL,
        inserted_at timestamp(0) without time zone NOT NULL,
        updated_at timestamp(0) without time zone NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.servers (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        name text NOT NULL,
        hostname text NOT NULL,
        ip_address text NOT NULL,
        wireguard_ip text,
        role text,
        status text DEFAULT 'offline'::text,
        cpu_count bigint,
        memory_gb bigint,
        disk_gb bigint,
        last_seen_at timestamp(0) without time zone,
        metadata jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        host_type text DEFAULT 'server'::text NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.signals (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        kind text NOT NULL,
        source_ref text,
        entities text[] DEFAULT ARRAY[]::text[] NOT NULL,
        facts jsonb DEFAULT '{}'::jsonb NOT NULL,
        observed_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.situation_dispositions (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        situation_key text NOT NULL,
        verdict text NOT NULL,
        mode text DEFAULT 'shadow'::text NOT NULL,
        root_entity text NOT NULL,
        cited_signal_ids uuid[] DEFAULT ARRAY[]::uuid[] NOT NULL,
        note text,
        recorded_by text,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        situation_id uuid NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.situation_notifications (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        situation_id uuid NOT NULL,
        situation_key text NOT NULL,
        kind text NOT NULL,
        reason text NOT NULL,
        band text NOT NULL,
        score bigint,
        title text,
        ownership text,
        entities text[] DEFAULT ARRAY[]::text[] NOT NULL,
        mode text DEFAULT 'shadow'::text NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        delivered_at timestamp without time zone
    )
    """)

    execute(~S"""
    CREATE TABLE public.situations (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        key text NOT NULL,
        status text DEFAULT 'open'::text NOT NULL,
        title text,
        rule text DEFAULT 'single'::text NOT NULL,
        rules text[] DEFAULT ARRAY[]::text[] NOT NULL,
        members text[] DEFAULT ARRAY[]::text[] NOT NULL,
        member_count bigint DEFAULT 0 NOT NULL,
        root_entities text[] DEFAULT ARRAY[]::text[] NOT NULL,
        evidence jsonb[] DEFAULT ARRAY[]::jsonb[] NOT NULL,
        entities text[] DEFAULT ARRAY[]::text[] NOT NULL,
        projects text[] DEFAULT ARRAY[]::text[] NOT NULL,
        blast_radius bigint DEFAULT 0 NOT NULL,
        correlator_version bigint DEFAULT 1 NOT NULL,
        first_seen_at timestamp without time zone,
        last_seen_at timestamp without time zone,
        resolved_at timestamp without time zone,
        disposition text,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        score bigint,
        band text,
        scorer_version bigint,
        factors jsonb[] DEFAULT ARRAY[]::jsonb[] NOT NULL,
        shadow_disposition text,
        ownership text DEFAULT 'unowned'::text NOT NULL,
        ownership_evidence jsonb DEFAULT '{}'::jsonb NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.slo_measurements (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        sli_key text NOT NULL,
        scope text NOT NULL,
        bucket_start timestamp(0) without time zone NOT NULL,
        good_events bigint DEFAULT 0 NOT NULL,
        total_events bigint DEFAULT 0 NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.step_timings (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        project_slug text NOT NULL,
        kind text NOT NULL,
        step text NOT NULL,
        duration_ms bigint NOT NULL,
        outcome text DEFAULT 'ok'::text NOT NULL,
        cold boolean DEFAULT false NOT NULL,
        source_ref text,
        run_ref text NOT NULL,
        runner text,
        occurred_at timestamp without time zone NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.swap_attempts (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        target_version text NOT NULL,
        target_config_hash text,
        previous_version text,
        phase text DEFAULT 'swap_start_new'::text NOT NULL,
        last_phase_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        error text,
        started_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        ended_at timestamp without time zone,
        outcome text,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        project_id uuid NOT NULL,
        server_id uuid NOT NULL,
        placement_name text DEFAULT 'default'::text NOT NULL,
        phase_timings jsonb DEFAULT '{}'::jsonb
    )
    """)

    execute(~S"""
    CREATE TABLE public.tokens (
        jti text NOT NULL,
        subject text NOT NULL,
        expires_at timestamp(0) without time zone NOT NULL,
        purpose text NOT NULL,
        extra_data jsonb,
        created_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.traffic_5m (
        project_slug text NOT NULL,
        bucket timestamp with time zone NOT NULL,
        kind text NOT NULL,
        key text NOT NULL,
        requests bigint DEFAULT 0 NOT NULL,
        bytes bigint DEFAULT 0 NOT NULL,
        s2xx integer DEFAULT 0 NOT NULL,
        s3xx integer DEFAULT 0 NOT NULL,
        s4xx integer DEFAULT 0 NOT NULL,
        s5xx integer DEFAULT 0 NOT NULL,
        time_ms bigint DEFAULT 0 NOT NULL,
        p50_ms integer,
        p95_ms integer,
        uniques integer,
        partial boolean DEFAULT false NOT NULL
    )
    PARTITION BY RANGE (bucket)
    """)

    execute(~S"""
    CREATE TABLE public.traffic_5m_default (
        project_slug text CONSTRAINT traffic_5m_project_slug_not_null NOT NULL,
        bucket timestamp with time zone CONSTRAINT traffic_5m_bucket_not_null NOT NULL,
        kind text CONSTRAINT traffic_5m_kind_not_null NOT NULL,
        key text CONSTRAINT traffic_5m_key_not_null NOT NULL,
        requests bigint DEFAULT 0 CONSTRAINT traffic_5m_requests_not_null NOT NULL,
        bytes bigint DEFAULT 0 CONSTRAINT traffic_5m_bytes_not_null NOT NULL,
        s2xx integer DEFAULT 0 CONSTRAINT traffic_5m_s2xx_not_null NOT NULL,
        s3xx integer DEFAULT 0 CONSTRAINT traffic_5m_s3xx_not_null NOT NULL,
        s4xx integer DEFAULT 0 CONSTRAINT traffic_5m_s4xx_not_null NOT NULL,
        s5xx integer DEFAULT 0 CONSTRAINT traffic_5m_s5xx_not_null NOT NULL,
        time_ms bigint DEFAULT 0 CONSTRAINT traffic_5m_time_ms_not_null NOT NULL,
        p50_ms integer,
        p95_ms integer,
        uniques integer,
        partial boolean DEFAULT false CONSTRAINT traffic_5m_partial_not_null NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.traffic_daily (
        project_slug text NOT NULL,
        bucket timestamp with time zone NOT NULL,
        kind text NOT NULL,
        key text NOT NULL,
        requests bigint DEFAULT 0 NOT NULL,
        bytes bigint DEFAULT 0 NOT NULL,
        s2xx integer DEFAULT 0 NOT NULL,
        s3xx integer DEFAULT 0 NOT NULL,
        s4xx integer DEFAULT 0 NOT NULL,
        s5xx integer DEFAULT 0 NOT NULL,
        time_ms bigint DEFAULT 0 NOT NULL,
        p50_ms integer,
        p95_ms integer,
        uniques integer,
        partial boolean DEFAULT false NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.traffic_hourly (
        project_slug text NOT NULL,
        bucket timestamp with time zone NOT NULL,
        kind text NOT NULL,
        key text NOT NULL,
        requests bigint DEFAULT 0 NOT NULL,
        bytes bigint DEFAULT 0 NOT NULL,
        s2xx integer DEFAULT 0 NOT NULL,
        s3xx integer DEFAULT 0 NOT NULL,
        s4xx integer DEFAULT 0 NOT NULL,
        s5xx integer DEFAULT 0 NOT NULL,
        time_ms bigint DEFAULT 0 NOT NULL,
        p50_ms integer,
        p95_ms integer,
        uniques integer,
        partial boolean DEFAULT false NOT NULL
    )
    PARTITION BY RANGE (bucket)
    """)

    execute(~S"""
    CREATE TABLE public.traffic_hourly_default (
        project_slug text CONSTRAINT traffic_hourly_project_slug_not_null NOT NULL,
        bucket timestamp with time zone CONSTRAINT traffic_hourly_bucket_not_null NOT NULL,
        kind text CONSTRAINT traffic_hourly_kind_not_null NOT NULL,
        key text CONSTRAINT traffic_hourly_key_not_null NOT NULL,
        requests bigint DEFAULT 0 CONSTRAINT traffic_hourly_requests_not_null NOT NULL,
        bytes bigint DEFAULT 0 CONSTRAINT traffic_hourly_bytes_not_null NOT NULL,
        s2xx integer DEFAULT 0 CONSTRAINT traffic_hourly_s2xx_not_null NOT NULL,
        s3xx integer DEFAULT 0 CONSTRAINT traffic_hourly_s3xx_not_null NOT NULL,
        s4xx integer DEFAULT 0 CONSTRAINT traffic_hourly_s4xx_not_null NOT NULL,
        s5xx integer DEFAULT 0 CONSTRAINT traffic_hourly_s5xx_not_null NOT NULL,
        time_ms bigint DEFAULT 0 CONSTRAINT traffic_hourly_time_ms_not_null NOT NULL,
        p50_ms integer,
        p95_ms integer,
        uniques integer,
        partial boolean DEFAULT false CONSTRAINT traffic_hourly_partial_not_null NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.traffic_visitors (
        project_slug text NOT NULL,
        hour timestamp with time zone NOT NULL,
        client_hash bytea NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.users (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        email public.citext NOT NULL,
        hashed_password text,
        confirmed_at timestamp without time zone,
        platform_role text DEFAULT 'user'::text NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        totp_secret bytea,
        totp_enabled boolean DEFAULT false NOT NULL,
        status text DEFAULT 'pending'::text NOT NULL,
        db_query_group text,
        github_username text,
        ssh_host_admin boolean DEFAULT false NOT NULL,
        agent_principal boolean DEFAULT false NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.vm_boot_tokens (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        project_id uuid NOT NULL,
        slug text NOT NULL,
        artifact_hash text NOT NULL,
        server_name text NOT NULL,
        vm_name text NOT NULL,
        token text,
        sealed_bundle bytea NOT NULL,
        issued_at timestamp without time zone NOT NULL,
        expires_at timestamp without time zone NOT NULL,
        consumed_at timestamp without time zone,
        calling_ip text,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        status text DEFAULT 'active'::text NOT NULL,
        token_hash text NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.vm_start_steps (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        project_slug text NOT NULL,
        server_name text,
        vm_name text,
        placement_name text DEFAULT 'default'::text,
        artifact_hash text,
        step text NOT NULL,
        duration_ms bigint NOT NULL,
        outcome text DEFAULT 'ok'::text NOT NULL,
        reason text,
        occurred_at timestamp without time zone NOT NULL,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.vms (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        name text NOT NULL,
        vm_id text NOT NULL,
        status text DEFAULT 'stopped'::text,
        guest_ip text,
        memory_mb bigint,
        cpu_units bigint,
        image_path text,
        started_at timestamp(0) without time zone,
        pid bigint,
        metadata jsonb DEFAULT '{}'::jsonb,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        server_id uuid,
        project_id uuid
    )
    """)

    execute(~S"""
    CREATE TABLE public.watch_devices (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        token_hash bytea NOT NULL,
        token_prefix text NOT NULL,
        label text,
        expires_at timestamp without time zone NOT NULL,
        last_seen_at timestamp without time zone,
        revoked_at timestamp without time zone,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        user_id uuid NOT NULL
    )
    """)

    execute(~S"""
    CREATE TABLE public.watch_pairings (
        id uuid DEFAULT gen_random_uuid() NOT NULL,
        code_hash bytea NOT NULL,
        poll_token_hash bytea NOT NULL,
        pending_token text,
        label text,
        expires_at timestamp without time zone NOT NULL,
        device_expires_at timestamp without time zone,
        approved_at timestamp without time zone,
        consumed_at timestamp without time zone,
        inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
        user_id uuid,
        watch_device_id uuid
    )
    """)

    execute(~S"""
    ALTER TABLE ONLY public.app_metrics ATTACH PARTITION public.app_metrics_default DEFAULT
    """)

    execute(~S"""
    ALTER TABLE ONLY public.traffic_5m ATTACH PARTITION public.traffic_5m_default DEFAULT
    """)

    execute(~S"""
    ALTER TABLE ONLY public.traffic_hourly ATTACH PARTITION public.traffic_hourly_default DEFAULT
    """)

    execute(~S"""
    ALTER TABLE ONLY public.oban_jobs ALTER COLUMN id SET DEFAULT nextval('public.oban_jobs_id_seq'::regclass)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.advisory_waivers
        ADD CONSTRAINT advisory_waivers_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.agent_action_proposals
        ADD CONSTRAINT agent_action_proposals_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.agent_conversations
        ADD CONSTRAINT agent_conversations_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.agent_memory_checkpoint
        ADD CONSTRAINT agent_memory_checkpoint_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.agent_memory_staging
        ADD CONSTRAINT agent_memory_staging_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.agent_messages
        ADD CONSTRAINT agent_messages_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.alert_affected_projects
        ADD CONSTRAINT alert_affected_projects_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.alert_claims
        ADD CONSTRAINT alert_claims_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.alert_deferrals
        ADD CONSTRAINT alert_deferrals_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.alert_notifications
        ADD CONSTRAINT alert_notifications_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.alert_suppressions
        ADD CONSTRAINT alert_suppressions_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.alerts
        ADD CONSTRAINT alerts_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.api_keys
        ADD CONSTRAINT api_keys_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.app_metrics_daily
        ADD CONSTRAINT app_metrics_daily_pkey PRIMARY KEY (project_slug, name, labels_key, day)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.app_metrics
        ADD CONSTRAINT app_metrics_pkey PRIMARY KEY (project_slug, server, placement, name, labels_key, bucket)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.app_metrics_default
        ADD CONSTRAINT app_metrics_default_pkey PRIMARY KEY (project_slug, server, placement, name, labels_key, bucket)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.auth_events
        ADD CONSTRAINT auth_events_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.backlog_activities
        ADD CONSTRAINT backlog_activities_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.backlog_claims
        ADD CONSTRAINT backlog_claims_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.backlog_item_projects
        ADD CONSTRAINT backlog_item_projects_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.backlog_items
        ADD CONSTRAINT backlog_items_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.backup_codes
        ADD CONSTRAINT backup_codes_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.backups
        ADD CONSTRAINT backups_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.build_artifacts
        ADD CONSTRAINT build_artifacts_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.build_jobs
        ADD CONSTRAINT build_jobs_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.build_queue
        ADD CONSTRAINT build_queue_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.campaign_activity
        ADD CONSTRAINT campaign_activity_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.campaign_events
        ADD CONSTRAINT campaign_events_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.campaigns
        ADD CONSTRAINT campaigns_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.capability_grants
        ADD CONSTRAINT capability_grants_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.certificate_status
        ADD CONSTRAINT certificate_status_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.change_events
        ADD CONSTRAINT change_events_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.container_bindings
        ADD CONSTRAINT container_bindings_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.converger_divergences
        ADD CONSTRAINT converger_divergences_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.cost_allocations
        ADD CONSTRAINT cost_allocations_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.databases
        ADD CONSTRAINT databases_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.dep_package_advisories
        ADD CONSTRAINT dep_package_advisories_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.dep_package_cache
        ADD CONSTRAINT dep_package_cache_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.dependency_snapshots
        ADD CONSTRAINT dependency_snapshots_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.deployments
        ADD CONSTRAINT deployments_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.health_checks
        ADD CONSTRAINT health_checks_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.host_facts
        ADD CONSTRAINT host_facts_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.incidents
        ADD CONSTRAINT incidents_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.index_artifacts
        ADD CONSTRAINT index_artifacts_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.index_replica_states
        ADD CONSTRAINT index_replica_states_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.log_findings
        ADD CONSTRAINT log_findings_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.log_templates
        ADD CONSTRAINT log_templates_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.maintenance_leases
        ADD CONSTRAINT maintenance_leases_pkey PRIMARY KEY (name)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.maintenance_windows
        ADD CONSTRAINT maintenance_windows_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.managed_services
        ADD CONSTRAINT managed_services_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.mcp_tool_calls
        ADD CONSTRAINT mcp_tool_calls_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.metrics
        ADD CONSTRAINT metrics_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.monitoring_dispatch_state
        ADD CONSTRAINT monitoring_dispatch_state_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE public.oban_jobs
        ADD CONSTRAINT non_negative_priority CHECK ((priority >= 0)) NOT VALID
    """)

    execute(~S"""
    ALTER TABLE ONLY public.notification_preferences
        ADD CONSTRAINT notification_preferences_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.oauth_authorization_codes
        ADD CONSTRAINT oauth_authorization_codes_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.oauth_clients
        ADD CONSTRAINT oauth_clients_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.oauth_consents
        ADD CONSTRAINT oauth_consents_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.oauth_refresh_tokens
        ADD CONSTRAINT oauth_refresh_tokens_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.oban_jobs
        ADD CONSTRAINT oban_jobs_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.oban_peers
        ADD CONSTRAINT oban_peers_pkey PRIMARY KEY (name)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.operator_actions
        ADD CONSTRAINT operator_actions_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.placements
        ADD CONSTRAINT placements_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.planning_document_revisions
        ADD CONSTRAINT planning_document_revisions_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.planning_documents
        ADD CONSTRAINT planning_documents_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.project_git_states
        ADD CONSTRAINT project_git_states_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.project_intents
        ADD CONSTRAINT project_intents_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.project_memberships
        ADD CONSTRAINT project_memberships_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.project_node_status
        ADD CONSTRAINT project_node_status_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.project_usage_months
        ADD CONSTRAINT project_usage_months_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.projects
        ADD CONSTRAINT projects_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.public_endpoint_status
        ADD CONSTRAINT public_endpoint_status_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.push_devices
        ADD CONSTRAINT push_devices_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.query_audits
        ADD CONSTRAINT query_audits_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.reboot_waves
        ADD CONSTRAINT reboot_waves_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_chunks
        ADD CONSTRAINT recollect_chunks_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_collections
        ADD CONSTRAINT recollect_collections_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_conflicts
        ADD CONSTRAINT recollect_conflicts_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_consolidation_runs
        ADD CONSTRAINT recollect_consolidation_runs_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_documents
        ADD CONSTRAINT recollect_documents_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_dream_runs
        ADD CONSTRAINT recollect_dream_runs_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_edges
        ADD CONSTRAINT recollect_edges_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_entities
        ADD CONSTRAINT recollect_entities_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_entries
        ADD CONSTRAINT recollect_entries_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_entry_tags
        ADD CONSTRAINT recollect_entry_tags_pkey PRIMARY KEY (entry_id, tag)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_events
        ADD CONSTRAINT recollect_events_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_evidence
        ADD CONSTRAINT recollect_evidence_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_handoffs
        ADD CONSTRAINT recollect_handoffs_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_mipmaps
        ADD CONSTRAINT recollect_mipmaps_pkey PRIMARY KEY (entry_id, level)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_page_sources
        ADD CONSTRAINT recollect_page_sources_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_pages
        ADD CONSTRAINT recollect_pages_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_pipeline_runs
        ADD CONSTRAINT recollect_pipeline_runs_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_recall_anchors
        ADD CONSTRAINT recollect_recall_anchors_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_reconciliations
        ADD CONSTRAINT recollect_reconciliations_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_relations
        ADD CONSTRAINT recollect_relations_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_staging
        ADD CONSTRAINT recollect_staging_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.reconciler_decisions
        ADD CONSTRAINT reconciler_decisions_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.releases
        ADD CONSTRAINT releases_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.replica_states
        ADD CONSTRAINT replica_states_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.replica_usage_samples
        ADD CONSTRAINT replica_usage_samples_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.secrets
        ADD CONSTRAINT secrets_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.server_network_pools
        ADD CONSTRAINT server_network_pools_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.servers
        ADD CONSTRAINT servers_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.signals
        ADD CONSTRAINT signals_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.situation_dispositions
        ADD CONSTRAINT situation_dispositions_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.situation_notifications
        ADD CONSTRAINT situation_notifications_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.situations
        ADD CONSTRAINT situations_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.slo_measurements
        ADD CONSTRAINT slo_measurements_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.step_timings
        ADD CONSTRAINT step_timings_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.swap_attempts
        ADD CONSTRAINT swap_attempts_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.tokens
        ADD CONSTRAINT tokens_pkey PRIMARY KEY (jti)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.traffic_5m
        ADD CONSTRAINT traffic_5m_pkey PRIMARY KEY (project_slug, bucket, kind, key)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.traffic_5m_default
        ADD CONSTRAINT traffic_5m_default_pkey PRIMARY KEY (project_slug, bucket, kind, key)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.traffic_daily
        ADD CONSTRAINT traffic_daily_pkey PRIMARY KEY (project_slug, bucket, kind, key)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.traffic_hourly
        ADD CONSTRAINT traffic_hourly_pkey PRIMARY KEY (project_slug, bucket, kind, key)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.traffic_hourly_default
        ADD CONSTRAINT traffic_hourly_default_pkey PRIMARY KEY (project_slug, bucket, kind, key)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.traffic_visitors
        ADD CONSTRAINT traffic_visitors_pkey PRIMARY KEY (project_slug, hour, client_hash)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.users
        ADD CONSTRAINT users_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.vm_boot_tokens
        ADD CONSTRAINT vm_boot_tokens_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.vm_start_steps
        ADD CONSTRAINT vm_start_steps_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.vms
        ADD CONSTRAINT vms_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.watch_devices
        ADD CONSTRAINT watch_devices_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.watch_pairings
        ADD CONSTRAINT watch_pairings_pkey PRIMARY KEY (id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX agent_action_proposals_dedup_key_index ON public.agent_action_proposals USING btree (dedup_key) WHERE (dedup_key IS NOT NULL)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX agent_action_proposals_idempotency_key_index ON public.agent_action_proposals USING btree (idempotency_key) WHERE (idempotency_key IS NOT NULL)
    """)

    execute(~S"""
    CREATE INDEX agent_action_proposals_scope_key_index ON public.agent_action_proposals USING btree (scope_key)
    """)

    execute(~S"""
    CREATE INDEX agent_action_proposals_status_inserted_at_index ON public.agent_action_proposals USING btree (status, inserted_at)
    """)

    execute(~S"""
    CREATE INDEX agent_action_proposals_tool_name_index ON public.agent_action_proposals USING btree (tool_name)
    """)

    execute(~S"""
    CREATE INDEX agent_conversations_status_index ON public.agent_conversations USING btree (status)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX agent_memory_checkpoint_unique_cursor_index ON public.agent_memory_checkpoint USING btree (node_id, agent, project_key)
    """)

    execute(~S"""
    CREATE INDEX agent_messages_conversation_id_index ON public.agent_messages USING btree (conversation_id)
    """)

    execute(~S"""
    CREATE INDEX agent_messages_inserted_at_index ON public.agent_messages USING btree (inserted_at)
    """)

    execute(~S"""
    CREATE INDEX alert_affected_projects_project_id_index ON public.alert_affected_projects USING btree (project_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX alert_affected_projects_unique_alert_project_index ON public.alert_affected_projects USING btree (alert_id, project_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX alert_claims_unique_claimant_index ON public.alert_claims USING btree (project_id, category, agent, host)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX alert_deferrals_unique_alert_scope_index ON public.alert_deferrals USING btree (alert_type, scope_key)
    """)

    execute(~S"""
    CREATE INDEX alert_notifications_alert_id_index ON public.alert_notifications USING btree (alert_id)
    """)

    execute(~S"""
    CREATE INDEX alerts_category_status_index ON public.alerts USING btree (category, status)
    """)

    execute(~S"""
    CREATE INDEX alerts_inserted_at_index ON public.alerts USING btree (inserted_at)
    """)

    execute(~S"""
    CREATE INDEX alerts_project_id_category_status_index ON public.alerts USING btree (project_id, category, status)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX alerts_service_name_alert_type_index ON public.alerts USING btree (service_name, alert_type)
    """)

    execute(~S"""
    CREATE INDEX alerts_service_name_index ON public.alerts USING btree (service_name)
    """)

    execute(~S"""
    CREATE INDEX alerts_status_index ON public.alerts USING btree (status)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX api_keys_unique_api_key_index ON public.api_keys USING btree (api_key_hash)
    """)

    execute(~S"""
    CREATE INDEX app_metrics_bucket_brin ON ONLY public.app_metrics USING brin (bucket)
    """)

    execute(~S"""
    CREATE INDEX app_metrics_daily_project_day_index ON public.app_metrics_daily USING btree (project_slug, day)
    """)

    execute(~S"""
    CREATE INDEX app_metrics_default_bucket_idx ON public.app_metrics_default USING brin (bucket)
    """)

    execute(~S"""
    CREATE INDEX app_metrics_project_bucket_index ON ONLY public.app_metrics USING btree (project_slug, bucket)
    """)

    execute(~S"""
    CREATE INDEX app_metrics_default_project_slug_bucket_idx ON public.app_metrics_default USING btree (project_slug, bucket)
    """)

    execute(~S"""
    CREATE INDEX auth_events_user_id_index ON public.auth_events USING btree (user_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX backlog_claims_unique_claimant_index ON public.backlog_claims USING btree (backlog_item_id, agent, host)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX backlog_item_projects_unique_link_index ON public.backlog_item_projects USING btree (backlog_item_id, project_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX backlog_items_ops_agent_finding_source_index ON public.backlog_items USING btree (source) WHERE ((family = 'ops-agent-findings'::text) AND (status <> 'shipped'::text))
    """)

    execute(~S"""
    CREATE UNIQUE INDEX backlog_items_ops_incident_followup_source_index ON public.backlog_items USING btree (source) WHERE ((family = 'ops-incident-followups'::text) AND (status <> 'shipped'::text))
    """)

    execute(~S"""
    CREATE UNIQUE INDEX backlog_items_optimization_mission_source_index ON public.backlog_items USING btree (source) WHERE ((family = 'optimization-missions'::text) AND (status <> 'shipped'::text))
    """)

    execute(~S"""
    CREATE UNIQUE INDEX backlog_items_unique_number_index ON public.backlog_items USING btree (number)
    """)

    execute(~S"""
    CREATE INDEX backup_codes_user_id_index ON public.backup_codes USING btree (user_id)
    """)

    execute(~S"""
    CREATE INDEX backups_database_name_index ON public.backups USING btree (database_name)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX backups_unique_tarsnap_archive_index ON public.backups USING btree (tarsnap_archive)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX build_artifacts_unique_per_artifact_index ON public.build_artifacts USING btree (project_id, artifact_hash)
    """)

    execute(~S"""
    CREATE INDEX build_jobs_project_id_index ON public.build_jobs USING btree (project_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX build_queue_unique_pending_index ON public.build_queue USING btree (project_id, source_ref) WHERE (status = ANY (ARRAY['queued'::text, 'building'::text]))
    """)

    execute(~S"""
    CREATE INDEX campaign_events_artifact_hash_occurred_at_index ON public.campaign_events USING btree (artifact_hash, occurred_at)
    """)

    execute(~S"""
    CREATE INDEX campaign_events_campaign_id_occurred_at_index ON public.campaign_events USING btree (campaign_id, occurred_at)
    """)

    execute(~S"""
    CREATE INDEX campaign_events_desired_version_project_slug_index ON public.campaign_events USING btree (desired_version, project_slug)
    """)

    execute(~S"""
    CREATE INDEX campaign_events_project_slug_bucket_grain_index ON public.campaign_events USING btree (project_slug, bucket, grain)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX campaign_events_unique_source_ref_index ON public.campaign_events USING btree (source, source_ref)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX campaigns_unique_slug_index ON public.campaigns USING btree (slug)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX capability_grants_active_seat_index ON public.capability_grants USING btree (grant_type, COALESCE(slug, ''::text), server_name, COALESCE(placement_name, ''::text)) WHERE (status = 'active'::text)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX capability_grants_unique_token_hash_index ON public.capability_grants USING btree (token_hash)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX certificate_status_unique_domain_index ON public.certificate_status USING btree (domain)
    """)

    execute(~S"""
    CREATE INDEX change_events_occurred_at_index ON public.change_events USING btree (occurred_at)
    """)

    execute(~S"""
    CREATE INDEX change_events_project_slug_occurred_at_index ON public.change_events USING btree (project_slug, occurred_at)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX container_bindings_unique_project_env_var_index ON public.container_bindings USING btree (project_slug, env_var_name)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX converger_divergences_unique_divergence_index ON public.converger_divergences USING btree (converger, divergence_key)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX cost_allocations_unique_group_period_index ON public.cost_allocations USING btree (mission_group, period_start)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX databases_unique_name_index ON public.databases USING btree (name)
    """)

    execute(~S"""
    CREATE INDEX dep_package_advisories_package_name_ecosystem_index ON public.dep_package_advisories USING btree (package_name, ecosystem)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX dep_package_advisories_unique_index ON public.dep_package_advisories USING btree (package_name, ecosystem, version, ghsa_id)
    """)

    execute(~S"""
    CREATE INDEX dep_package_advisories_withdrawn_at_index ON public.dep_package_advisories USING btree (withdrawn_at)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX dep_package_cache_name_ecosystem_index ON public.dep_package_cache USING btree (name, ecosystem)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX dependency_snapshots_unique_per_build_index ON public.dependency_snapshots USING btree (build_queue_id)
    """)

    execute(~S"""
    CREATE INDEX deployments_project_id_index ON public.deployments USING btree (project_id)
    """)

    execute(~S"""
    CREATE INDEX health_checks_server_id_index ON public.health_checks USING btree (server_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX health_checks_unique_probe_id_index ON public.health_checks USING btree (probe_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX health_checks_unique_project_health_index ON public.health_checks USING btree (project_id, check_type)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX host_facts_unique_server_index ON public.host_facts USING btree (server_name)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX incidents_one_draft_per_episode ON public.incidents USING btree (alert_id, opened_at) WHERE (status = 'draft'::text)
    """)

    execute(~S"""
    CREATE INDEX incidents_series_opened_at ON public.incidents USING btree (series_key, opened_at)
    """)

    execute(~S"""
    CREATE INDEX incidents_status ON public.incidents USING btree (status)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX index_artifacts_unique_hash_index ON public.index_artifacts USING btree (artifact_hash)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX index_replica_states_unique_server_index ON public.index_replica_states USING btree (server_name)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX log_findings_active_rule_scope_index ON public.log_findings USING btree (rule_name, scope_key) WHERE (status = ANY (ARRAY['new'::text, 'acknowledged'::text]))
    """)

    execute(~S"""
    CREATE UNIQUE INDEX log_templates_service_hash_index ON public.log_templates USING btree (service, hash)
    """)

    execute(~S"""
    CREATE INDEX log_templates_service_last_seen_at_index ON public.log_templates USING btree (service, last_seen_at)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX managed_services_unique_name_index ON public.managed_services USING btree (name)
    """)

    execute(~S"""
    CREATE INDEX mcp_tool_calls_called_at_index ON public.mcp_tool_calls USING btree (called_at)
    """)

    execute(~S"""
    CREATE INDEX mcp_tool_calls_tool_name_called_at_index ON public.mcp_tool_calls USING btree (tool_name, called_at)
    """)

    execute(~S"""
    CREATE INDEX metrics_recorded_at_index ON public.metrics USING btree (recorded_at)
    """)

    execute(~S"""
    CREATE INDEX metrics_server_id_metric_type_recorded_at_index ON public.metrics USING btree (server_id, metric_type, recorded_at)
    """)

    execute(~S"""
    CREATE INDEX metrics_vm_id_index ON public.metrics USING btree (vm_id)
    """)

    execute(~S"""
    CREATE INDEX metrics_vm_id_metric_type_recorded_at_index ON public.metrics USING btree (vm_id, metric_type, recorded_at)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX monitoring_dispatch_state_unique_scope_index ON public.monitoring_dispatch_state USING btree (scope)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX notification_preferences_one_per_user_project_index ON public.notification_preferences USING btree (user_id, project_id) NULLS NOT DISTINCT
    """)

    execute(~S"""
    CREATE UNIQUE INDEX oauth_clients_by_cimd_url_index ON public.oauth_clients USING btree (cimd_url)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX oauth_consents_by_user_client_index ON public.oauth_consents USING btree (user_id, client_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX oauth_refresh_tokens_by_token_hash_index ON public.oauth_refresh_tokens USING btree (token_hash)
    """)

    execute(~S"""
    CREATE INDEX oban_jobs_args_index ON public.oban_jobs USING gin (args)
    """)

    execute(~S"""
    CREATE INDEX oban_jobs_meta_index ON public.oban_jobs USING gin (meta)
    """)

    execute(~S"""
    CREATE INDEX oban_jobs_state_cancelled_at_index ON public.oban_jobs USING btree (state, cancelled_at)
    """)

    execute(~S"""
    CREATE INDEX oban_jobs_state_discarded_at_index ON public.oban_jobs USING btree (state, discarded_at)
    """)

    execute(~S"""
    CREATE INDEX oban_jobs_state_queue_priority_scheduled_at_id_index ON public.oban_jobs USING btree (state, queue, priority, scheduled_at, id)
    """)

    execute(~S"""
    CREATE INDEX operator_actions_executed_at_index ON public.operator_actions USING btree (executed_at)
    """)

    execute(~S"""
    CREATE INDEX operator_actions_project_id_server_id_index ON public.operator_actions USING btree (project_id, server_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX placements_unique_placement_index ON public.placements USING btree (project_id, server_name, name)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX planning_documents_unique_path_index ON public.planning_documents USING btree (path)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX project_git_states_unique_per_project_index ON public.project_git_states USING btree (project_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX project_intents_unique_per_project_index ON public.project_intents USING btree (project_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX project_memberships_unique_project_user_index ON public.project_memberships USING btree (project_id, user_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX project_node_status_unique_node_index ON public.project_node_status USING btree (node)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX project_usage_months_unique_period_slug_index ON public.project_usage_months USING btree (period_start, slug)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX projects_unique_slug_index ON public.projects USING btree (slug)
    """)

    execute(~S"""
    CREATE INDEX public_endpoint_status_domain_probed_at_idx ON public.public_endpoint_status USING btree (domain, probed_at)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX push_devices_unique_push_token_index ON public.push_devices USING btree (expo_push_token)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX reboot_waves_one_active_wave_index ON public.reboot_waves USING btree (active_slot)
    """)

    execute(~S"""
    CREATE INDEX recollect_chunks_document_id_index ON public.recollect_chunks USING btree (document_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_chunks_embedding_idx ON public.recollect_chunks USING hnsw (embedding public.vector_cosine_ops) WITH (m='16', ef_construction='64')
    """)

    execute(~S"""
    CREATE INDEX recollect_chunks_owner_id_index ON public.recollect_chunks USING btree (owner_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_chunks_scope_id_index ON public.recollect_chunks USING btree (scope_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX recollect_collections_owner_id_name_collection_type_index ON public.recollect_collections USING btree (owner_id, name, collection_type)
    """)

    execute(~S"""
    CREATE INDEX recollect_collections_scope_id_index ON public.recollect_collections USING btree (scope_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_conflicts_entry_a_id_index ON public.recollect_conflicts USING btree (entry_a_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_conflicts_entry_b_id_index ON public.recollect_conflicts USING btree (entry_b_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_conflicts_scope_id_status_index ON public.recollect_conflicts USING btree (scope_id, status)
    """)

    execute(~S"""
    CREATE INDEX recollect_consolidation_runs_scope_id_timestamp_index ON public.recollect_consolidation_runs USING btree (scope_id, "timestamp")
    """)

    execute(~S"""
    CREATE UNIQUE INDEX recollect_documents_collection_id_source_type_source_id_index ON public.recollect_documents USING btree (collection_id, source_type, source_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_documents_owner_id_index ON public.recollect_documents USING btree (owner_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_documents_scope_id_index ON public.recollect_documents USING btree (scope_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_documents_summary_embedding_idx ON public.recollect_documents USING hnsw (summary_embedding public.vector_cosine_ops) WITH (m='16', ef_construction='64')
    """)

    execute(~S"""
    CREATE UNIQUE INDEX recollect_dream_runs_done_unique_idx ON public.recollect_dream_runs USING btree (scope_id, input_hash) WHERE ((status)::text = 'done'::text)
    """)

    execute(~S"""
    CREATE INDEX recollect_dream_runs_scope_id_status_index ON public.recollect_dream_runs USING btree (scope_id, status)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX recollect_edges_source_entry_id_target_entry_id_relation_index ON public.recollect_edges USING btree (source_entry_id, target_entry_id, relation)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX recollect_entities_collection_id_name_entity_type_index ON public.recollect_entities USING btree (collection_id, name, entity_type)
    """)

    execute(~S"""
    CREATE INDEX recollect_entities_embedding_idx ON public.recollect_entities USING hnsw (embedding public.vector_cosine_ops) WITH (m='16', ef_construction='64')
    """)

    execute(~S"""
    CREATE INDEX recollect_entities_owner_id_index ON public.recollect_entities USING btree (owner_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_entities_scope_id_index ON public.recollect_entities USING btree (scope_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_entries_embedding_idx ON public.recollect_entries USING hnsw (embedding public.vector_cosine_ops) WITH (m='16', ef_construction='64')
    """)

    execute(~S"""
    CREATE INDEX recollect_entries_live_idx ON public.recollect_entries USING btree (scope_id, inserted_at) WHERE ((deleted_at IS NULL) AND ((entry_type)::text <> 'archived'::text))
    """)

    execute(~S"""
    CREATE INDEX recollect_entries_owner_id_index ON public.recollect_entries USING btree (owner_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_entries_scope_id_index ON public.recollect_entries USING btree (scope_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_entries_scope_id_last_accessed_at_index ON public.recollect_entries USING btree (scope_id, last_accessed_at)
    """)

    execute(~S"""
    CREATE INDEX recollect_entries_scope_id_memory_level_stability_index ON public.recollect_entries USING btree (scope_id, memory_level, stability)
    """)

    execute(~S"""
    CREATE INDEX recollect_entries_search_idx ON public.recollect_entries USING gin (search_vector)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX recollect_entries_source_source_id_unique ON public.recollect_entries USING btree (source, source_id) WHERE (source_id IS NOT NULL)
    """)

    execute(~S"""
    CREATE INDEX recollect_entry_tags_scope_id_tag_index ON public.recollect_entry_tags USING btree (scope_id, tag)
    """)

    execute(~S"""
    CREATE INDEX recollect_entry_tags_tag_index ON public.recollect_entry_tags USING btree (tag)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX recollect_events_owner_content_hash_idx ON public.recollect_events USING btree (owner_id, content_hash)
    """)

    execute(~S"""
    CREATE INDEX recollect_events_owner_id_occurred_at_index ON public.recollect_events USING btree (owner_id, occurred_at)
    """)

    execute(~S"""
    CREATE INDEX recollect_events_scope_id_occurred_at_index ON public.recollect_events USING btree (scope_id, occurred_at)
    """)

    execute(~S"""
    CREATE INDEX recollect_events_session_id_occurred_at_index ON public.recollect_events USING btree (session_id, occurred_at)
    """)

    execute(~S"""
    CREATE INDEX recollect_evidence_entry_id_index ON public.recollect_evidence USING btree (entry_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_evidence_event_id_index ON public.recollect_evidence USING btree (event_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX recollect_evidence_unique_idx ON public.recollect_evidence USING btree (entry_id, relation, source_type, source_ref) WHERE (source_ref IS NOT NULL)
    """)

    execute(~S"""
    CREATE INDEX recollect_handoffs_scope_id_created_at_index ON public.recollect_handoffs USING btree (scope_id, created_at)
    """)

    execute(~S"""
    CREATE INDEX recollect_handoffs_session_id_index ON public.recollect_handoffs USING btree (session_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_mipmaps_level_index ON public.recollect_mipmaps USING btree (level)
    """)

    execute(~S"""
    CREATE INDEX recollect_page_sources_page_id_index ON public.recollect_page_sources USING btree (page_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX recollect_page_sources_unique_idx ON public.recollect_page_sources USING btree (page_id, source_type, source_ref) WHERE (source_ref IS NOT NULL)
    """)

    execute(~S"""
    CREATE INDEX recollect_pages_kind_idx ON public.recollect_pages USING btree (scope_id, kind)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX recollect_pages_scope_slug_idx ON public.recollect_pages USING btree (scope_id, slug)
    """)

    execute(~S"""
    CREATE INDEX recollect_pipeline_runs_document_id_index ON public.recollect_pipeline_runs USING btree (document_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_pipeline_runs_scope_id_index ON public.recollect_pipeline_runs USING btree (scope_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_recall_anchors_entry_id_index ON public.recollect_recall_anchors USING btree (entry_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_recall_anchors_lookup_idx ON public.recollect_recall_anchors USING btree (anchor_type, anchor_value)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX recollect_recall_anchors_unique_idx ON public.recollect_recall_anchors USING btree (entry_id, anchor_type, anchor_value)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX recollect_reconciliations_pair_unique_idx ON public.recollect_reconciliations USING btree (scope_id, thesis_entry_id, antithesis_entry_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_reconciliations_scope_id_status_index ON public.recollect_reconciliations USING btree (scope_id, status)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX recollect_relations_from_entity_id_to_entity_id_relation_type_i ON public.recollect_relations USING btree (from_entity_id, to_entity_id, relation_type)
    """)

    execute(~S"""
    CREATE INDEX recollect_relations_owner_id_index ON public.recollect_relations USING btree (owner_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_relations_scope_id_index ON public.recollect_relations USING btree (scope_id)
    """)

    execute(~S"""
    CREATE INDEX recollect_relations_triplet_embedding_idx ON public.recollect_relations USING hnsw (triplet_embedding public.vector_cosine_ops) WITH (m='16', ef_construction='64')
    """)

    execute(~S"""
    CREATE INDEX recollect_staging_retention_idx ON public.recollect_staging USING btree (status, drained_at)
    """)

    execute(~S"""
    CREATE INDEX recollect_staging_scope_idx ON public.recollect_staging USING btree (scope_id, status, inserted_at)
    """)

    execute(~S"""
    CREATE INDEX reconciler_decisions_inserted_at_index ON public.reconciler_decisions USING btree (inserted_at)
    """)

    execute(~S"""
    CREATE INDEX reconciler_decisions_project_id_inserted_at_index ON public.reconciler_decisions USING btree (project_id, inserted_at)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX replica_states_unique_per_replica_index ON public.replica_states USING btree (project_id, server_id, placement_name)
    """)

    execute(~S"""
    CREATE INDEX replica_usage_samples_project_id_sampled_at_index ON public.replica_usage_samples USING btree (project_id, sampled_at)
    """)

    execute(~S"""
    CREATE INDEX replica_usage_samples_sampled_at_index ON public.replica_usage_samples USING btree (sampled_at)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX replica_usage_samples_unique_sample_index ON public.replica_usage_samples USING btree (project_id, server_id, placement_name, sampled_at)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX secrets_unique_service_key_index ON public.secrets USING btree (service, key)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX server_network_pools_project_id_server_id_index ON public.server_network_pools USING btree (project_id, server_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX servers_unique_hostname_index ON public.servers USING btree (hostname)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX servers_unique_name_index ON public.servers USING btree (name)
    """)

    execute(~S"""
    CREATE INDEX signals_entities_index ON public.signals USING gin (entities)
    """)

    execute(~S"""
    CREATE INDEX signals_kind_observed_at_index ON public.signals USING btree (kind, observed_at)
    """)

    execute(~S"""
    CREATE INDEX signals_observed_at_index ON public.signals USING btree (observed_at)
    """)

    execute(~S"""
    CREATE INDEX situation_dispositions_situation_id_inserted_at_index ON public.situation_dispositions USING btree (situation_id, inserted_at)
    """)

    execute(~S"""
    CREATE INDEX situation_notifications_inserted_at_index ON public.situation_notifications USING btree (inserted_at)
    """)

    execute(~S"""
    CREATE INDEX situation_notifications_situation_key_inserted_at_index ON public.situation_notifications USING btree (situation_key, inserted_at)
    """)

    execute(~S"""
    CREATE INDEX situations_status_last_seen_at_index ON public.situations USING btree (status, last_seen_at)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX situations_unique_key_index ON public.situations USING btree (key)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX slo_measurements_sli_scope_bucket_index ON public.slo_measurements USING btree (sli_key, scope, bucket_start)
    """)

    execute(~S"""
    CREATE INDEX step_timings_occurred_at_index ON public.step_timings USING btree (occurred_at)
    """)

    execute(~S"""
    CREATE INDEX step_timings_project_slug_kind_step_occurred_at_index ON public.step_timings USING btree (project_slug, kind, step, occurred_at)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX step_timings_run_step_index ON public.step_timings USING btree (run_ref, step)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX swap_attempts_one_open_per_replica_index ON public.swap_attempts USING btree (project_id, server_id, placement_name) WHERE (ended_at IS NULL)
    """)

    execute(~S"""
    CREATE INDEX traffic_5m_bucket_brin ON ONLY public.traffic_5m USING brin (bucket)
    """)

    execute(~S"""
    CREATE INDEX traffic_5m_default_bucket_idx ON public.traffic_5m_default USING brin (bucket)
    """)

    execute(~S"""
    CREATE INDEX traffic_daily_bucket_index ON public.traffic_daily USING btree (bucket)
    """)

    execute(~S"""
    CREATE INDEX traffic_hourly_bucket_brin ON ONLY public.traffic_hourly USING brin (bucket)
    """)

    execute(~S"""
    CREATE INDEX traffic_hourly_default_bucket_idx ON public.traffic_hourly_default USING brin (bucket)
    """)

    execute(~S"""
    CREATE INDEX traffic_visitors_hour_index ON public.traffic_visitors USING btree (hour)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX users_unique_email_index ON public.users USING btree (email)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX vm_boot_tokens_token_hash_index ON public.vm_boot_tokens USING btree (token_hash)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX vm_boot_tokens_unique_token_index ON public.vm_boot_tokens USING btree (token)
    """)

    execute(~S"""
    CREATE INDEX vm_start_steps_occurred_at_index ON public.vm_start_steps USING btree (occurred_at)
    """)

    execute(~S"""
    CREATE INDEX vm_start_steps_project_slug_occurred_at_index ON public.vm_start_steps USING btree (project_slug, occurred_at)
    """)

    execute(~S"""
    CREATE INDEX vms_project_id_index ON public.vms USING btree (project_id)
    """)

    execute(~S"""
    CREATE INDEX vms_server_id_index ON public.vms USING btree (server_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX vms_unique_vm_id_index ON public.vms USING btree (vm_id)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX watch_devices_unique_token_hash_index ON public.watch_devices USING btree (token_hash)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX watch_pairings_unique_code_hash_index ON public.watch_pairings USING btree (code_hash)
    """)

    execute(~S"""
    CREATE UNIQUE INDEX watch_pairings_unique_poll_token_hash_index ON public.watch_pairings USING btree (poll_token_hash)
    """)

    execute(~S"""
    ALTER INDEX public.app_metrics_bucket_brin ATTACH PARTITION public.app_metrics_default_bucket_idx
    """)

    execute(~S"""
    ALTER INDEX public.app_metrics_pkey ATTACH PARTITION public.app_metrics_default_pkey
    """)

    execute(~S"""
    ALTER INDEX public.app_metrics_project_bucket_index ATTACH PARTITION public.app_metrics_default_project_slug_bucket_idx
    """)

    execute(~S"""
    ALTER INDEX public.traffic_5m_bucket_brin ATTACH PARTITION public.traffic_5m_default_bucket_idx
    """)

    execute(~S"""
    ALTER INDEX public.traffic_5m_pkey ATTACH PARTITION public.traffic_5m_default_pkey
    """)

    execute(~S"""
    ALTER INDEX public.traffic_hourly_bucket_brin ATTACH PARTITION public.traffic_hourly_default_bucket_idx
    """)

    execute(~S"""
    ALTER INDEX public.traffic_hourly_pkey ATTACH PARTITION public.traffic_hourly_default_pkey
    """)

    execute(~S"""
    CREATE TRIGGER promote_intent_on_ready_artifact AFTER INSERT OR UPDATE OF status ON public.build_artifacts FOR EACH ROW EXECUTE FUNCTION public.promote_intent_on_ready_artifact()
    """)

    execute(~S"""
    ALTER TABLE ONLY public.agent_action_proposals
        ADD CONSTRAINT agent_action_proposals_approved_by_user_id_fkey FOREIGN KEY (approved_by_user_id) REFERENCES public.users(id) ON DELETE SET NULL
    """)

    execute(~S"""
    ALTER TABLE ONLY public.agent_messages
        ADD CONSTRAINT agent_messages_conversation_id_fkey FOREIGN KEY (conversation_id) REFERENCES public.agent_conversations(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.alert_affected_projects
        ADD CONSTRAINT alert_affected_projects_alert_id_fkey FOREIGN KEY (alert_id) REFERENCES public.alerts(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.alert_affected_projects
        ADD CONSTRAINT alert_affected_projects_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.alert_claims
        ADD CONSTRAINT alert_claims_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.alert_notifications
        ADD CONSTRAINT alert_notifications_alert_id_fkey FOREIGN KEY (alert_id) REFERENCES public.alerts(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.alert_notifications
        ADD CONSTRAINT alert_notifications_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.alerts
        ADD CONSTRAINT alerts_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.api_keys
        ADD CONSTRAINT api_keys_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.auth_events
        ADD CONSTRAINT auth_events_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.backlog_activities
        ADD CONSTRAINT backlog_activities_backlog_item_id_fkey FOREIGN KEY (backlog_item_id) REFERENCES public.backlog_items(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.backlog_claims
        ADD CONSTRAINT backlog_claims_backlog_item_id_fkey FOREIGN KEY (backlog_item_id) REFERENCES public.backlog_items(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.backlog_item_projects
        ADD CONSTRAINT backlog_item_projects_backlog_item_id_fkey FOREIGN KEY (backlog_item_id) REFERENCES public.backlog_items(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.backlog_item_projects
        ADD CONSTRAINT backlog_item_projects_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.backup_codes
        ADD CONSTRAINT backup_codes_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.build_artifacts
        ADD CONSTRAINT build_artifacts_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.build_jobs
        ADD CONSTRAINT build_jobs_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.build_queue
        ADD CONSTRAINT build_queue_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.campaign_activity
        ADD CONSTRAINT campaign_activity_campaign_id_fkey FOREIGN KEY (campaign_id) REFERENCES public.campaigns(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.campaign_events
        ADD CONSTRAINT campaign_events_campaign_id_fkey FOREIGN KEY (campaign_id) REFERENCES public.campaigns(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.container_bindings
        ADD CONSTRAINT container_bindings_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.dependency_snapshots
        ADD CONSTRAINT dependency_snapshots_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.deployments
        ADD CONSTRAINT deployments_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.health_checks
        ADD CONSTRAINT health_checks_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.health_checks
        ADD CONSTRAINT health_checks_server_id_fkey FOREIGN KEY (server_id) REFERENCES public.servers(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.health_checks
        ADD CONSTRAINT health_checks_vm_id_fkey FOREIGN KEY (vm_id) REFERENCES public.vms(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.host_facts
        ADD CONSTRAINT host_facts_server_id_fkey FOREIGN KEY (server_id) REFERENCES public.servers(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.incidents
        ADD CONSTRAINT incidents_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.log_findings
        ADD CONSTRAINT log_findings_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.maintenance_windows
        ADD CONSTRAINT maintenance_windows_created_by_id_fkey FOREIGN KEY (created_by_id) REFERENCES public.users(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.maintenance_windows
        ADD CONSTRAINT maintenance_windows_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.metrics
        ADD CONSTRAINT metrics_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.metrics
        ADD CONSTRAINT metrics_server_id_fkey FOREIGN KEY (server_id) REFERENCES public.servers(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.metrics
        ADD CONSTRAINT metrics_vm_id_fkey FOREIGN KEY (vm_id) REFERENCES public.vms(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.notification_preferences
        ADD CONSTRAINT notification_preferences_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.notification_preferences
        ADD CONSTRAINT notification_preferences_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.operator_actions
        ADD CONSTRAINT operator_actions_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id) ON DELETE SET NULL
    """)

    execute(~S"""
    ALTER TABLE ONLY public.operator_actions
        ADD CONSTRAINT operator_actions_server_id_fkey FOREIGN KEY (server_id) REFERENCES public.servers(id) ON DELETE SET NULL
    """)

    execute(~S"""
    ALTER TABLE ONLY public.placements
        ADD CONSTRAINT placements_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.planning_document_revisions
        ADD CONSTRAINT planning_document_revisions_document_id_fkey FOREIGN KEY (document_id) REFERENCES public.planning_documents(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.project_git_states
        ADD CONSTRAINT project_git_states_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.project_intents
        ADD CONSTRAINT project_intents_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.project_memberships
        ADD CONSTRAINT project_memberships_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.project_memberships
        ADD CONSTRAINT project_memberships_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.projects
        ADD CONSTRAINT projects_database_id_fkey FOREIGN KEY (database_id) REFERENCES public.databases(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.push_devices
        ADD CONSTRAINT push_devices_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_chunks
        ADD CONSTRAINT recollect_chunks_document_id_fkey FOREIGN KEY (document_id) REFERENCES public.recollect_documents(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_documents
        ADD CONSTRAINT recollect_documents_collection_id_fkey FOREIGN KEY (collection_id) REFERENCES public.recollect_collections(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_edges
        ADD CONSTRAINT recollect_edges_source_entry_id_fkey FOREIGN KEY (source_entry_id) REFERENCES public.recollect_entries(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_edges
        ADD CONSTRAINT recollect_edges_target_entry_id_fkey FOREIGN KEY (target_entry_id) REFERENCES public.recollect_entries(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_entities
        ADD CONSTRAINT recollect_entities_collection_id_fkey FOREIGN KEY (collection_id) REFERENCES public.recollect_collections(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_entry_tags
        ADD CONSTRAINT recollect_entry_tags_entry_id_fkey FOREIGN KEY (entry_id) REFERENCES public.recollect_entries(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_events
        ADD CONSTRAINT recollect_events_parent_event_id_fkey FOREIGN KEY (parent_event_id) REFERENCES public.recollect_events(id) ON DELETE SET NULL
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_evidence
        ADD CONSTRAINT recollect_evidence_entry_id_fkey FOREIGN KEY (entry_id) REFERENCES public.recollect_entries(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_evidence
        ADD CONSTRAINT recollect_evidence_event_id_fkey FOREIGN KEY (event_id) REFERENCES public.recollect_events(id) ON DELETE SET NULL
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_page_sources
        ADD CONSTRAINT recollect_page_sources_entry_id_fkey FOREIGN KEY (entry_id) REFERENCES public.recollect_entries(id) ON DELETE SET NULL
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_page_sources
        ADD CONSTRAINT recollect_page_sources_event_id_fkey FOREIGN KEY (event_id) REFERENCES public.recollect_events(id) ON DELETE SET NULL
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_page_sources
        ADD CONSTRAINT recollect_page_sources_page_id_fkey FOREIGN KEY (page_id) REFERENCES public.recollect_pages(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_pipeline_runs
        ADD CONSTRAINT recollect_pipeline_runs_document_id_fkey FOREIGN KEY (document_id) REFERENCES public.recollect_documents(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_recall_anchors
        ADD CONSTRAINT recollect_recall_anchors_entry_id_fkey FOREIGN KEY (entry_id) REFERENCES public.recollect_entries(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_recall_anchors
        ADD CONSTRAINT recollect_recall_anchors_page_id_fkey FOREIGN KEY (page_id) REFERENCES public.recollect_pages(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_reconciliations
        ADD CONSTRAINT recollect_reconciliations_antithesis_entry_id_fkey FOREIGN KEY (antithesis_entry_id) REFERENCES public.recollect_entries(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_reconciliations
        ADD CONSTRAINT recollect_reconciliations_synthesis_entry_id_fkey FOREIGN KEY (synthesis_entry_id) REFERENCES public.recollect_entries(id) ON DELETE SET NULL
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_reconciliations
        ADD CONSTRAINT recollect_reconciliations_thesis_entry_id_fkey FOREIGN KEY (thesis_entry_id) REFERENCES public.recollect_entries(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_relations
        ADD CONSTRAINT recollect_relations_from_entity_id_fkey FOREIGN KEY (from_entity_id) REFERENCES public.recollect_entities(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_relations
        ADD CONSTRAINT recollect_relations_source_chunk_id_fkey FOREIGN KEY (source_chunk_id) REFERENCES public.recollect_chunks(id) ON DELETE SET NULL
    """)

    execute(~S"""
    ALTER TABLE ONLY public.recollect_relations
        ADD CONSTRAINT recollect_relations_to_entity_id_fkey FOREIGN KEY (to_entity_id) REFERENCES public.recollect_entities(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.reconciler_decisions
        ADD CONSTRAINT reconciler_decisions_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.reconciler_decisions
        ADD CONSTRAINT reconciler_decisions_server_id_fkey FOREIGN KEY (server_id) REFERENCES public.servers(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.releases
        ADD CONSTRAINT releases_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.replica_states
        ADD CONSTRAINT replica_states_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.replica_states
        ADD CONSTRAINT replica_states_server_id_fkey FOREIGN KEY (server_id) REFERENCES public.servers(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.replica_usage_samples
        ADD CONSTRAINT replica_usage_samples_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.replica_usage_samples
        ADD CONSTRAINT replica_usage_samples_server_id_fkey FOREIGN KEY (server_id) REFERENCES public.servers(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.server_network_pools
        ADD CONSTRAINT server_network_pools_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.server_network_pools
        ADD CONSTRAINT server_network_pools_server_id_fkey FOREIGN KEY (server_id) REFERENCES public.servers(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.situation_dispositions
        ADD CONSTRAINT situation_dispositions_situation_id_fkey FOREIGN KEY (situation_id) REFERENCES public.situations(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.swap_attempts
        ADD CONSTRAINT swap_attempts_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.swap_attempts
        ADD CONSTRAINT swap_attempts_server_id_fkey FOREIGN KEY (server_id) REFERENCES public.servers(id) ON DELETE CASCADE
    """)

    execute(~S"""
    ALTER TABLE ONLY public.vms
        ADD CONSTRAINT vms_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.vms
        ADD CONSTRAINT vms_server_id_fkey FOREIGN KEY (server_id) REFERENCES public.servers(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.watch_devices
        ADD CONSTRAINT watch_devices_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.watch_pairings
        ADD CONSTRAINT watch_pairings_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id)
    """)

    execute(~S"""
    ALTER TABLE ONLY public.watch_pairings
        ADD CONSTRAINT watch_pairings_watch_device_id_fkey FOREIGN KEY (watch_device_id) REFERENCES public.watch_devices(id)
    """)

    execute(~S"""
    INSERT INTO public.users (email, confirmed_at, status, platform_role)
    VALUES ('scribe@agent.local', now() AT TIME ZONE 'utc', 'active', 'user')
    ON CONFLICT (email) DO NOTHING
    """)
  end
end
