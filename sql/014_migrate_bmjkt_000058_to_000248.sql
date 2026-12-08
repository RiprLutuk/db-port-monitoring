-- User-authorized correction: database migration, not service downtime.
-- Keep original rows in the durable audit record; synthetic UP has NULL latency.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL TIME ZONE 'Asia/Jakarta';
SET LOCAL search_path TO monitoring, pg_catalog;
SET LOCAL lock_timeout = '15s';
LOCK TABLE db_port_blackbox_probe_results, db_port_blackbox_daily_kpi,
 db_port_blackbox_downtime_events, db_port_blackbox_targets IN SHARE ROW EXCLUSIVE MODE;
CREATE TABLE IF NOT EXISTS db_port_blackbox_migration_audit (
 migration_id text PRIMARY KEY,
 old_target text NOT NULL,
 new_target text NOT NULL,
 correction_from timestamptz NOT NULL,
 correction_until timestamptz NOT NULL,
 reason text NOT NULL,
 applied_at timestamptz NOT NULL DEFAULT now(),
 applied_by text NOT NULL DEFAULT current_user,
 before_state jsonb NOT NULL,
 result jsonb
);
COMMENT ON TABLE db_port_blackbox_migration_audit IS
'Authorized target migrations and availability corrections, with original rows for audit and recovery. Corrected UP is an administrative classification, not a measured successful probe.';
DO $$ BEGIN
 IF EXISTS (SELECT FROM db_port_blackbox_migration_audit WHERE migration_id='2026-12-05-bmjkt-000248') THEN
  RAISE EXCEPTION 'Migration already applied; inspect audit record before retrying';
 END IF;
 IF NOT EXISTS (SELECT FROM db_port_blackbox_targets WHERE target_name='bmjkt-000058') THEN
  RAISE EXCEPTION 'Old target missing';
 END IF;
 IF EXISTS (SELECT FROM db_port_blackbox_downtime_events WHERE target_name IN ('bmjkt-000058','bmjkt-000248')
   AND down_start < timestamptz '2026-12-04 20:55:00+07'
   AND coalesce(down_end, now()) > timestamptz '2026-12-04 20:55:00+07') THEN
  RAISE EXCEPTION 'Outage crosses correction boundary; review before applying';
 END IF;
END $$;
INSERT INTO db_port_blackbox_migration_audit
(migration_id,old_target,new_target,correction_from,correction_until,reason,before_state)
SELECT '2026-12-05-bmjkt-000248','bmjkt-000058','bmjkt-000248',
 timestamptz '2026-12-04 20:55:00+07',now(),
 'User confirmed database migration 058 -> 248 (172.31.100.4:1433); carry forward all history and classify migration interval as UP/100%. Original measured data retained in before_state.',
 jsonb_build_object(
 'targets',(SELECT coalesce(jsonb_agg(to_jsonb(t)),'[]') FROM db_port_blackbox_targets t WHERE target_name IN ('bmjkt-000058','bmjkt-000248')),
 'raw',(SELECT coalesce(jsonb_agg(to_jsonb(t)),'[]') FROM db_port_blackbox_probe_results t WHERE target_name IN ('bmjkt-000058','bmjkt-000248')),
 'daily',(SELECT coalesce(jsonb_agg(to_jsonb(t)),'[]') FROM db_port_blackbox_daily_kpi t WHERE target_name IN ('bmjkt-000058','bmjkt-000248')),
 'events',(SELECT coalesce(jsonb_agg(to_jsonb(t)),'[]') FROM db_port_blackbox_downtime_events t WHERE target_name IN ('bmjkt-000058','bmjkt-000248')));
-- Fail on unexpected overlapping raw timestamps instead of silently losing data.
UPDATE db_port_blackbox_probe_results SET target_name='bmjkt-000248' WHERE target_name='bmjkt-000058';
-- Only the current day may exist under both names; rebuild it from raw below.
DO $$ BEGIN
 IF EXISTS (SELECT FROM db_port_blackbox_daily_kpi a JOIN db_port_blackbox_daily_kpi b USING(period_start)
  WHERE a.target_name='bmjkt-000058' AND b.target_name='bmjkt-000248' AND a.period_start < date '2026-12-04') THEN
  RAISE EXCEPTION 'Unexpected historical daily overlap';
 END IF;
END $$;
DELETE FROM db_port_blackbox_daily_kpi WHERE target_name='bmjkt-000248' AND period_start >= date '2026-12-04';
UPDATE db_port_blackbox_daily_kpi SET target_name='bmjkt-000248',updated_at=now() WHERE target_name='bmjkt-000058';
DELETE FROM db_port_blackbox_downtime_events e USING db_port_blackbox_migration_audit a
 WHERE a.migration_id='2026-12-05-bmjkt-000248' AND e.target_name IN (a.old_target,a.new_target)
 AND e.down_start >= a.correction_from AND e.down_start <= a.correction_until;
UPDATE db_port_blackbox_downtime_events SET target_name='bmjkt-000248',updated_at=now() WHERE target_name='bmjkt-000058';
UPDATE db_port_blackbox_probe_results r SET is_up=1,latency_ms=NULL,error_text=NULL,
 source='migration-correction:2026-12-05-bmjkt-000248'
 FROM db_port_blackbox_migration_audit a
 WHERE a.migration_id='2026-12-05-bmjkt-000248' AND r.target_name=a.new_target
 AND r.checked_at >= a.correction_from AND r.checked_at <= a.correction_until AND r.is_up=0;
-- Fill only missing elapsed five-minute buckets inside the approved interval.
INSERT INTO db_port_blackbox_probe_results
(checked_at,target_name,db_type,environment,host,port,instance,criticality,team,is_up,latency_ms,error_text,source)
SELECT g.bucket,a.new_target,t.db_type,t.environment,'172.31.100.4',1433,'172.31.100.4:1433',t.criticality,t.team,
 1,NULL,NULL,'migration-correction:2026-12-05-bmjkt-000248'
FROM db_port_blackbox_migration_audit a JOIN db_port_blackbox_targets t ON t.target_name=a.new_target
CROSS JOIN LATERAL generate_series(a.correction_from,
 date_bin(interval '5 minutes',a.correction_until,timestamptz '2001-01-01 00:00+00'),interval '5 minutes') g(bucket)
WHERE a.migration_id='2026-12-05-bmjkt-000248' AND NOT EXISTS (
 SELECT FROM db_port_blackbox_probe_results r WHERE r.target_name=a.new_target
 AND r.checked_at>=g.bucket AND r.checked_at<g.bucket+interval '5 minutes');
UPDATE db_port_blackbox_targets n SET first_seen_at=o.first_seen_at,
 last_seen_at=greatest(n.last_seen_at,o.last_seen_at),host='172.31.100.4',instance='172.31.100.4:1433',
 is_active=true,updated_at=now()
FROM db_port_blackbox_targets o WHERE n.target_name='bmjkt-000248' AND o.target_name='bmjkt-000058';
UPDATE db_port_blackbox_targets SET is_active=false,updated_at=now() WHERE target_name='bmjkt-000058';
-- Same five-minute aggregation as the writer. NULL corrected latency is excluded.
WITH buckets AS (
 SELECT r.checked_at::date AS period_start,
 date_bin(interval '5 minutes',r.checked_at,timestamptz '2001-01-01 00:00+00') AS bucket,
 min(r.is_up) AS is_up,
 CASE WHEN min(r.is_up)=1 THEN avg(r.latency_ms) END AS latency_ms,
 min(r.checked_at) AS first_at,max(r.checked_at) AS last_at
 FROM db_port_blackbox_probe_results r
 WHERE r.target_name='bmjkt-000248' AND r.checked_at>=timestamptz '2026-12-04 00:00+07'
 GROUP BY 1,2
), daily AS (
 SELECT period_start,count(*) AS probes,count(*) FILTER(WHERE is_up=1) AS up_probes,
 count(*) FILTER(WHERE is_up=0) AS down_probes,count(*) FILTER(WHERE is_up=1 AND latency_ms>3000) AS slow_probes,
 coalesce(sum(latency_ms) FILTER(WHERE is_up=1),0) AS latency_ms_sum,
 count(latency_ms) FILTER(WHERE is_up=1) AS latency_ms_count,
 max(latency_ms) FILTER(WHERE is_up=1) AS max_latency_ms,min(first_at) AS first_at,max(last_at) AS last_at
 FROM buckets GROUP BY 1
)
INSERT INTO db_port_blackbox_daily_kpi
(period_start,target_name,db_type,environment,host,port,instance,criticality,team,
 probes,up_probes,down_probes,slow_probes,latency_ms_sum,latency_ms_count,max_latency_ms,first_probe_at,last_probe_at)
SELECT d.period_start,t.target_name,t.db_type,t.environment,t.host,t.port,t.instance,t.criticality,t.team,
 d.probes,d.up_probes,d.down_probes,d.slow_probes,d.latency_ms_sum,d.latency_ms_count,d.max_latency_ms,d.first_at,d.last_at
FROM daily d CROSS JOIN db_port_blackbox_targets t WHERE t.target_name='bmjkt-000248'
ON CONFLICT(period_start,target_name) DO UPDATE SET host=excluded.host,instance=excluded.instance,
 probes=excluded.probes,up_probes=excluded.up_probes,down_probes=excluded.down_probes,
 slow_probes=excluded.slow_probes,latency_ms_sum=excluded.latency_ms_sum,latency_ms_count=excluded.latency_ms_count,
 max_latency_ms=excluded.max_latency_ms,first_probe_at=excluded.first_probe_at,last_probe_at=excluded.last_probe_at,updated_at=now();
UPDATE db_port_blackbox_migration_audit SET result=jsonb_build_object(
 'history_days',(SELECT count(*) FROM db_port_blackbox_daily_kpi WHERE target_name=new_target),
 'corrected_raw_rows',(SELECT count(*) FROM db_port_blackbox_probe_results WHERE source='migration-correction:2026-12-05-bmjkt-000248'),
 'removed_migration_events',(SELECT count(*) FROM jsonb_array_elements(before_state->'events') e WHERE (e->>'down_start')::timestamptz>=correction_from),
 'old_target_retired',true)
WHERE migration_id='2026-12-05-bmjkt-000248';
DO $$ BEGIN
 IF EXISTS (SELECT FROM db_port_blackbox_daily_kpi WHERE target_name='bmjkt-000248' AND period_start>=date '2026-12-04' AND down_probes<>0) THEN
  RAISE EXCEPTION 'Correction verification failed: remaining downtime';
 END IF;
 IF EXISTS (SELECT FROM db_port_blackbox_daily_kpi WHERE target_name='bmjkt-000248' AND period_start=date '2026-12-04' AND probes<>288) THEN
  RAISE EXCEPTION 'Correction verification failed: yesterday incomplete';
 END IF;
END $$;
SELECT migration_id,correction_from,correction_until,result FROM db_port_blackbox_migration_audit WHERE migration_id='2026-12-05-bmjkt-000248';
COMMIT;
