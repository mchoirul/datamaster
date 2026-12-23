#!/usr/bin/env bash
# ==============================================================================
# common.sh
# Purpose: Shared helpers for the Datastream PostgreSQL CDC simulation scripts:
#          GCP project/IP validation, Cloud SQL IP allowlist sync, local state
#          persistence (.state-<SUFFIX>.env, chmod 600), Datastream LRO waits,
#          psql execution, BigQuery polling, and PASS/FAIL assertions.
# Usage:   Sourced automatically by 01–04 scripts (not executed directly).
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

require_project_id() {
  PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
  if [[ -z "$PROJECT_ID" || "$PROJECT_ID" == "(unset)" ]]; then
    echo "ERROR: No active GCP project configured. Run: gcloud config set project <YOUR_PROJECT_ID>" >&2
    exit 1
  fi
}

get_my_ipv4() {
  local ip
  ip="$(curl -4 -fsS --max-time 10 https://ifconfig.me 2>/dev/null || curl -4 -fsS --max-time 10 https://checkip.amazonaws.com 2>/dev/null || true)"
  ip="${ip//[[:space:]]/}"
  if [[ ! "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    echo "ERROR: Failed to detect a valid public IPv4 address (got: '${ip:-empty}')." >&2
    exit 1
  fi
  printf '%s/32\n' "$ip"
}

get_pg_primary_ip() {
  local instance_name="$1"
  local ip
  ip="$(gcloud sql instances describe "$instance_name" --format='json(ipAddresses)' | python3 -c '
import json, sys
ips = json.load(sys.stdin).get("ipAddresses", [])
for entry in ips:
    if entry.get("type") == "PRIMARY" and entry.get("ipAddress"):
        print(entry["ipAddress"])
        sys.exit(0)
sys.exit(1)
' 2>/dev/null || true)"
  if [[ -z "$ip" ]]; then
    echo "ERROR: Could not resolve PRIMARY public IP for Cloud SQL instance '$instance_name'." >&2
    exit 1
  fi
  printf '%s\n' "$ip"
}

ensure_my_ip_authorized() {
  local instance_name="$1"
  local my_cidr existing_csv updated_csv
  my_cidr="$(get_my_ipv4)"

  existing_csv="$(gcloud sql instances describe "$instance_name" \
    --format='json(settings.ipConfiguration.authorizedNetworks)' | python3 -c '
import json, sys
nets = json.load(sys.stdin).get("settings", {}).get("ipConfiguration", {}).get("authorizedNetworks", [])
print(",".join(n["value"] for n in nets if n.get("value")))
' 2>/dev/null || true)"

  if [[ ",${existing_csv}," == *",${my_cidr},"* ]]; then
    echo "  Client IP ${my_cidr} already authorized on '${instance_name}', leaving as-is."
    return 0
  fi

  if [[ -n "$existing_csv" ]]; then
    updated_csv="${existing_csv},${my_cidr}"
  else
    updated_csv="${my_cidr}"
  fi

  echo "  Adding current client IP ${my_cidr} to '${instance_name}' authorized networks..."
  gcloud sql instances patch "$instance_name" \
    --authorized-networks="$updated_csv" \
    --quiet
}

state_file_path() {
  local suffix="$1"
  printf '%s/.state-%s.env\n' "$SCRIPT_DIR" "$suffix"
}

save_state() {
  local file
  file="$(state_file_path "$SUFFIX")"
  (
    umask 077
    {
      printf 'PROJECT_ID=%q\n' "$PROJECT_ID"
      printf 'REGION=%q\n' "$REGION"
      printf 'SUFFIX=%q\n' "$SUFFIX"
      printf 'INSTANCE_NAME=%q\n' "$INSTANCE_NAME"
      printf 'DB_NAME=%q\n' "$DB_NAME"
      printf 'DB_USER=%q\n' "$DB_USER"
      printf 'DB_PASS=%q\n' "$DB_PASS"
      printf 'PUB_NAME=%q\n' "$PUB_NAME"
      printf 'SLOT_NAME=%q\n' "$SLOT_NAME"
      printf 'PG_CP=%q\n' "$PG_CP"
      printf 'BQ_CP=%q\n' "$BQ_CP"
      printf 'STREAM_NAME=%q\n' "$STREAM_NAME"
      printf 'BQ_DATASET=%q\n' "$BQ_DATASET"
      printf 'PG_IP=%q\n' "${PG_IP:-}"
    } > "$file"
  )
}

load_state() {
  local suffix="$1"
  local region_override="${2:-}"
  local file
  file="$(state_file_path "$suffix")"

  if [[ -f "$file" ]]; then
    # shellcheck source=/dev/null
    source "$file"
    if [[ -n "$region_override" ]]; then
      REGION="$region_override"
    fi
  else
    require_project_id
    SUFFIX="$suffix"
    REGION="${region_override:-${REGION:-asia-southeast1}}"
    INSTANCE_NAME="ds-pub-test-pg-${SUFFIX}"
    DB_NAME="testdb"
    DB_USER="postgres"
    PUB_NAME="datastreamappend"
    SLOT_NAME="ds_append_slot"
    PG_CP="ds-pg-src-${SUFFIX}"
    BQ_CP="ds-bq-dst-${SUFFIX}"
    STREAM_NAME="ds-pub-test-stream-${SUFFIX}"
    BQ_DATASET="ds_pub_test_${SUFFIX}"
    PG_IP=""
  fi
}

require_db_pass() {
  if [[ -z "${DB_PASS:-}" ]]; then
    read -r -s -p "Enter Postgres password for user '$DB_USER': " DB_PASS
    echo
  fi
}

psql_exec() {
  PGPASSWORD="$DB_PASS" psql -v ON_ERROR_STOP=1 \
    "host=$PG_IP port=5432 dbname=$DB_NAME user=$DB_USER sslmode=require connect_timeout=15" \
    "$@"
}

show_stream_status() {
  gcloud datastream streams describe "$STREAM_NAME" \
    --location="$REGION" \
    --format='yaml(state,errors)'
}

wait_datastream_op() {
  local op_name="$1"
  local label="${2:-Datastream operation}"
  local timeout_sec="${3:-300}"
  local elapsed=0

  if [[ -z "$op_name" ]]; then
    return 0
  fi

  echo "  Waiting for ${label} (${op_name##*/})..."
  while (( elapsed < timeout_sec )); do
    local status
    status="$(gcloud datastream operations describe "$op_name" \
      --location="$REGION" \
      --format='json(done,error)' | python3 -c '
import json, sys
d = json.load(sys.stdin)
if d.get("done"):
    err = d.get("error")
    if err:
        print("ERROR:" + json.dumps(err))
    else:
        print("DONE")
else:
    print("PENDING")
')"
    if [[ "$status" == "DONE" ]]; then
      echo "  Completed: ${label}."
      return 0
    elif [[ "$status" == ERROR:* ]]; then
      echo "ERROR: ${label} failed: ${status#ERROR:}" >&2
      return 1
    fi
    sleep 5
    elapsed=$((elapsed + 5))
  done

  echo "ERROR: Timed out after ${timeout_sec}s waiting for ${label} (${op_name})." >&2
  return 1
}

bq_event_count() {
  local batch="$1"
  local change_type="$2"
  local count
  count="$(bq query --quiet --use_legacy_sql=false --format=csv --location="$REGION" "
    SELECT COUNT(*) AS cnt
    FROM \`${PROJECT_ID}.${BQ_DATASET}.public_orders\`
    WHERE batch = '${batch}'
      AND datastream_metadata.change_type = '${change_type}'
  " 2>/dev/null | tail -n +2 | tr -d '[:space:]' || true)"
  if [[ "$count" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$count"
  else
    printf '0\n'
  fi
}

wait_for_bq_batch() {
  local batch="$1"
  local expected_inserts="$2"
  local expected_updates="$3"
  local timeout_sec="${4:-300}"
  local interval=10
  local elapsed=0

  echo "Waiting up to ${timeout_sec}s for batch '${batch}' (INSERT>=${expected_inserts}, UPDATE-INSERT>=${expected_updates}) to land in BigQuery..."
  while (( elapsed < timeout_sec )); do
    local ins upd
    ins="$(bq_event_count "$batch" "INSERT")"
    upd="$(bq_event_count "$batch" "UPDATE-INSERT")"
    echo "  [${elapsed}s/${timeout_sec}s] batch='${batch}': INSERT=${ins}, UPDATE-INSERT=${upd}"
    if (( ins >= expected_inserts && upd >= expected_updates )); then
      echo "  WAL fence reached; waiting 15s for any trailing flush..."
      sleep 15
      return 0
    fi
    sleep "$interval"
    elapsed=$((elapsed + interval))
  done

  echo "ERROR: Timed out after ${timeout_sec}s waiting for batch '${batch}' in BigQuery." >&2
  return 1
}

ASSERT_FAILURES=0

assert_eq() {
  local label="$1"
  local actual="$2"
  local expected="$3"
  if [[ "$actual" == "$expected" ]]; then
    echo "  [PASS] ${label}: ${actual}"
  else
    echo "  [FAIL] ${label}: got ${actual}, expected ${expected}" >&2
    ASSERT_FAILURES=$((ASSERT_FAILURES + 1))
  fi
}
