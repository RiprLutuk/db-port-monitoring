-- Authorized 2026-12-08: Mongo endpoint changed; classify migration samples
-- as UP, preserve the originals and reason in a durable correction audit.
\set ON_ERROR_STOP on
\set schema_name monitoring
BEGIN;
SET LOCAL TIME ZONE 'Asia/Jakarta';
SET LOCAL search_path TO pg_temp,monitoring;
SET LOCAL lock_timeout = '15s';
LOCK TABLE monitoring.db_port_blackbox_probe_results,monitoring.db_port_blackbox_daily_kpi,
 monitoring.db_port_blackbox_downtime_events IN SHARE ROW EXCLUSIVE MODE;
CREATE TABLE IF NOT EXISTS monitoring.db_port_blackbox_correction_audit(
 correction_id text PRIMARY KEY,target_name text NOT NULL,from_at timestamptz NOT NULL,
 until_at timestamptz NOT NULL,reason text NOT NULL,applied_at timestamptz NOT NULL DEFAULT now(),
 applied_by text NOT NULL DEFAULT current_user,before_state jsonb NOT NULL,result jsonb);
COMMENT ON TABLE monitoring.db_port_blackbox_correction_audit IS
'Authorized availability corrections with reason and original raw/KPI/event rows for audit and recovery. Classified UP is not a measured successful probe.';
DO $$ BEGIN
 IF EXISTS(SELECT FROM monitoring.db_port_blackbox_correction_audit WHERE correction_id='2026-12-07-mongodb-ip-change') THEN RAISE EXCEPTION 'Correction already applied'; END IF;
 IF NOT EXISTS(SELECT FROM monitoring.db_port_blackbox_probe_results WHERE target_name='mongodb' AND host='172.20.107.238' AND is_up=1 AND checked_at=timestamptz '2026-12-07 12:35:47.092+07') THEN RAISE EXCEPTION 'Expected successful new endpoint observation missing'; END IF;
END $$;
INSERT INTO monitoring.db_port_blackbox_correction_audit(correction_id,target_name,from_at,until_at,reason,before_state)
SELECT '2026-12-07-mongodb-ip-change','mongodb',timestamptz '2026-12-07 00:22:00.708+07',timestamptz '2026-12-07 12:35:47.092+07',
 'User confirmed Mongo IP change 172.20.107.245 -> 172.20.107.238 was migration, not database downtime. Correct 146 failed old-IP observations and fill one missing 12:30 bucket; no fabricated latency.',
 jsonb_build_object(
 'raw',(SELECT jsonb_agg(to_jsonb(r)) FROM monitoring.db_port_blackbox_probe_results r WHERE target_name='mongodb' AND checked_at>=timestamptz '2026-12-07 00:00+07' AND checked_at<timestamptz '2026-12-08 00:00+07'),
 'daily',(SELECT jsonb_agg(to_jsonb(k)) FROM monitoring.db_port_blackbox_daily_kpi k WHERE target_name='mongodb' AND period_start=date '2026-12-07'),
 'events',(SELECT coalesce(jsonb_agg(to_jsonb(e)),'[]') FROM monitoring.db_port_blackbox_downtime_events e WHERE target_name='mongodb' AND down_start<timestamptz '2026-12-08 00:00+07' AND coalesce(down_end,now())>=timestamptz '2026-12-07 00:00+07'));
UPDATE monitoring.db_port_blackbox_probe_results r SET is_up=1,latency_ms=NULL,error_text=NULL,
 source='migration-correction:2026-12-07-mongodb-ip-change'
FROM monitoring.db_port_blackbox_correction_audit a
WHERE a.correction_id='2026-12-07-mongodb-ip-change' AND r.target_name=a.target_name AND r.host='172.20.107.245'
 AND r.checked_at>=a.from_at AND r.checked_at<a.until_at AND r.is_up=0;
INSERT INTO monitoring.db_port_blackbox_probe_results
(checked_at,target_name,db_type,environment,host,port,instance,criticality,team,is_up,latency_ms,error_text,source)
SELECT timestamptz '2026-12-07 12:30+07',target_name,db_type,environment,host,port,instance,criticality,team,1,NULL,NULL,
 'migration-correction:2026-12-07-mongodb-ip-change'
FROM monitoring.db_port_blackbox_targets t WHERE target_name='mongodb'
AND NOT EXISTS(SELECT FROM monitoring.db_port_blackbox_probe_results r WHERE r.target_name=t.target_name
 AND checked_at>=timestamptz '2026-12-07 12:30+07' AND checked_at<timestamptz '2026-12-07 12:35+07');
DELETE FROM monitoring.db_port_blackbox_downtime_events e USING monitoring.db_port_blackbox_correction_audit a
WHERE a.correction_id='2026-12-07-mongodb-ip-change' AND e.target_name=a.target_name
 AND e.down_start>=a.from_at AND e.down_end<=a.until_at;
CREATE TEMP TABLE inserted_probe_rows ON COMMIT DROP AS
SELECT checked_at,target_name FROM monitoring.db_port_blackbox_probe_results
WHERE target_name='mongodb' AND checked_at>=timestamptz '2026-12-07 00:00+07' AND checked_at<timestamptz '2026-12-08 00:00+07';
CREATE TEMP TABLE affected_target_days ON COMMIT DROP AS
SELECT DISTINCT
    checked_at::date AS period_start,
    target_name
FROM inserted_probe_rows;

CREATE UNIQUE INDEX ON affected_target_days (period_start, target_name);

WITH normalized_five_minute AS (
    SELECT
        affected.period_start,
        probe.target_name,
        date_bin(
            interval '5 minutes',
            probe.checked_at,
            timestamptz '2001-01-01 00:00:00+00'
        ) AS bucket_start,
        (array_agg(probe.db_type ORDER BY probe.checked_at DESC))[1] AS db_type,
        (array_agg(probe.environment ORDER BY probe.checked_at DESC))[1] AS environment,
        (array_agg(probe.host ORDER BY probe.checked_at DESC))[1] AS host,
        (array_agg(probe.port ORDER BY probe.checked_at DESC))[1] AS port,
        (array_agg(probe.instance ORDER BY probe.checked_at DESC))[1] AS instance,
        (array_agg(probe.criticality ORDER BY probe.checked_at DESC))[1] AS criticality,
        (array_agg(probe.team ORDER BY probe.checked_at DESC))[1] AS team,
        min(probe.is_up) AS is_up,
        CASE
            WHEN min(probe.is_up) = 1
            THEN avg(probe.latency_ms) FILTER (WHERE probe.latency_ms IS NOT NULL)
            ELSE NULL
        END AS latency_ms,
        min(probe.checked_at) AS first_probe_at,
        max(probe.checked_at) AS last_probe_at
    FROM affected_target_days affected
    INNER JOIN :"schema_name".db_port_blackbox_probe_results probe
        ON probe.target_name = affected.target_name
       AND probe.checked_at >= affected.period_start::timestamptz
       AND probe.checked_at < (affected.period_start + 1)::timestamptz
    GROUP BY
        affected.period_start,
        probe.target_name,
        date_bin(
            interval '5 minutes',
            probe.checked_at,
            timestamptz '2001-01-01 00:00:00+00'
        )
),
daily AS (
    SELECT
        period_start,
        target_name,
        (array_agg(db_type ORDER BY last_probe_at DESC))[1] AS db_type,
        (array_agg(environment ORDER BY last_probe_at DESC))[1] AS environment,
        (array_agg(host ORDER BY last_probe_at DESC))[1] AS host,
        (array_agg(port ORDER BY last_probe_at DESC))[1] AS port,
        (array_agg(instance ORDER BY last_probe_at DESC))[1] AS instance,
        (array_agg(criticality ORDER BY last_probe_at DESC))[1] AS criticality,
        (array_agg(team ORDER BY last_probe_at DESC))[1] AS team,
        count(*)::bigint AS probes,
        count(*) FILTER (WHERE is_up = 1)::bigint AS up_probes,
        count(*) FILTER (WHERE is_up = 0)::bigint AS down_probes,
        count(*) FILTER (WHERE is_up = 1 AND latency_ms > 3000)::bigint AS slow_probes,
        coalesce(sum(latency_ms) FILTER (WHERE is_up = 1 AND latency_ms IS NOT NULL), 0) AS latency_ms_sum,
        count(latency_ms) FILTER (WHERE is_up = 1)::bigint AS latency_ms_count,
        max(latency_ms) FILTER (WHERE is_up = 1) AS max_latency_ms,
        min(first_probe_at) AS first_probe_at,
        max(last_probe_at) AS last_probe_at
    FROM normalized_five_minute
    GROUP BY period_start, target_name
)
INSERT INTO :"schema_name".db_port_blackbox_daily_kpi AS kpi (
    period_start,
    target_name,
    db_type,
    environment,
    host,
    port,
    instance,
    criticality,
    team,
    probes,
    up_probes,
    down_probes,
    slow_probes,
    latency_ms_sum,
    latency_ms_count,
    max_latency_ms,
    first_probe_at,
    last_probe_at
)
SELECT
    period_start,
    target_name,
    db_type,
    environment,
    host,
    port,
    instance,
    criticality,
    team,
    probes,
    up_probes,
    down_probes,
    slow_probes,
    latency_ms_sum,
    latency_ms_count,
    max_latency_ms,
    first_probe_at,
    last_probe_at
FROM daily
ON CONFLICT (period_start, target_name) DO UPDATE SET
    db_type = EXCLUDED.db_type,
    environment = EXCLUDED.environment,
    host = EXCLUDED.host,
    port = EXCLUDED.port,
    instance = EXCLUDED.instance,
    criticality = EXCLUDED.criticality,
    team = EXCLUDED.team,
    probes = EXCLUDED.probes,
    up_probes = EXCLUDED.up_probes,
    down_probes = EXCLUDED.down_probes,
    slow_probes = EXCLUDED.slow_probes,
    latency_ms_sum = EXCLUDED.latency_ms_sum,
    latency_ms_count = EXCLUDED.latency_ms_count,
    max_latency_ms = EXCLUDED.max_latency_ms,
    first_probe_at = EXCLUDED.first_probe_at,
    last_probe_at = EXCLUDED.last_probe_at,
    updated_at = now();

DO $$ BEGIN
 IF NOT EXISTS(SELECT FROM monitoring.db_port_blackbox_daily_kpi WHERE target_name='mongodb' AND period_start=date '2026-12-07' AND probes=288 AND up_probes=288 AND down_probes=0) THEN RAISE EXCEPTION 'KPI correction validation failed'; END IF;
END $$;
UPDATE monitoring.db_port_blackbox_correction_audit SET result=jsonb_build_object(
 'corrected_raw_rows',(SELECT count(*) FROM monitoring.db_port_blackbox_probe_results WHERE source='migration-correction:2026-12-07-mongodb-ip-change'),
 'kpi',(SELECT to_jsonb(k) FROM monitoring.db_port_blackbox_daily_kpi k WHERE target_name='mongodb' AND period_start=date '2026-12-07'))
WHERE correction_id='2026-12-07-mongodb-ip-change';
SELECT period_start,target_name,probes,up_probes,down_probes FROM monitoring.db_port_blackbox_daily_kpi WHERE target_name='mongodb' AND period_start=date '2026-12-07';
COMMIT;
