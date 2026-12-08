#!/usr/bin/env bash
set -Eeuo pipefail

# Repair only observed one-bucket endpoint transitions, then rebuild yesterday.
# Other missing data stays visible in data-quality alerts; never assume UP.
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
docker exec -i blackbox-pg-writer /workspace/scripts/run-psql.sh \
  -f /workspace/sql/015_repair_yesterday_endpoint_gaps.sql
