#!/usr/bin/env python3
"""Integration scenarios in temporary tables; requires the running writer."""
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[2]
sql = (ROOT / 'sql/002_blackbox_pg_ingest.sql').read_text()
block = sql[sql.index('-- Repair only one missing'):sql.index('-- Recompute every affected')]
block = block.replace(':"schema_name".', 'pg_temp.')
fixture = r"""\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path TO pg_temp,monitoring;
CREATE TEMP TABLE db_port_blackbox_probe_results(checked_at timestamptz NOT NULL,target_name text NOT NULL,db_type text,environment text,host text,port int,instance text,criticality text,team text,is_up int,latency_ms numeric,error_text text,source text,UNIQUE(checked_at,target_name));
CREATE TEMP TABLE db_port_blackbox_targets(target_name text,is_active bool,monitoring_excluded bool);
INSERT INTO db_port_blackbox_targets SELECT n,true,false FROM unnest(ARRAY['transition','same_host','new_down','large_gap','already_filled','midnight','excluded']) n;
UPDATE db_port_blackbox_targets SET monitoring_excluded=true WHERE target_name='excluded';
INSERT INTO db_port_blackbox_probe_results(checked_at,target_name,host,port,is_up)
SELECT timestamptz '2026-12-07 12:27+07',target_name,'old',32000,0 FROM db_port_blackbox_targets WHERE target_name<>'midnight';
INSERT INTO db_port_blackbox_probe_results(checked_at,target_name,host,port,is_up)
SELECT CASE WHEN target_name='large_gap' THEN timestamptz '2026-12-07 12:46+07' ELSE timestamptz '2026-12-07 12:35:47+07' END,target_name,CASE WHEN target_name='same_host' THEN 'old' ELSE 'new' END,32000,CASE WHEN target_name='new_down' THEN 0 ELSE 1 END FROM db_port_blackbox_targets WHERE target_name<>'midnight';
INSERT INTO db_port_blackbox_probe_results(checked_at,target_name,host,port,is_up) VALUES
(timestamptz '2026-12-07 12:31+07','already_filled','old',32000,0),
(timestamptz '2026-12-07 23:57+07','midnight','old',32000,1),
(timestamptz '2026-12-08 00:05:47+07','midnight','new',32000,1);
CREATE TEMP TABLE inserted_probe_rows AS SELECT checked_at,target_name,db_type,environment,host,port,instance,criticality,team,is_up,latency_ms,error_text FROM db_port_blackbox_probe_results;
"""
checks = r"""DO $$ BEGIN
IF (SELECT count(*) FROM db_port_blackbox_probe_results WHERE source='endpoint-transition-gap')<>2 THEN RAISE EXCEPTION 'Unexpected repairs'; END IF;
IF EXISTS(SELECT FROM db_port_blackbox_probe_results WHERE source='endpoint-transition-gap' AND (target_name NOT IN ('transition','midnight') OR latency_ms IS NOT NULL OR is_up<>1)) THEN RAISE EXCEPTION 'Unsafe repair'; END IF;
END $$;
"""
subprocess.run(
    ['docker', 'exec', '-i', 'blackbox-pg-writer', '/workspace/scripts/run-psql.sh'],
    input=fixture + block + checks + block + checks + "ROLLBACK;\n",
    text=True, check=True,
)
print('PASS: scoped transition repair, midnight, existing samples, exclusions, idempotence')
