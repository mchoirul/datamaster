#!/usr/bin/env bash
# Read-only Cloud Composer 3 permission & configuration inventory, meant to be
# run once per environment (Dev, QA, Prod) and compared with diff.
# Verifies all required accounts, roles, effective permissions (including logs,
# heartbeats/monitoring metrics, storage, Shared VPC, and Data Lineage), APIs,
# deny policies, and metrics/logging Airflow override keys. Performs ZERO log
# scans (no gcloud logging calls).
#
# Usage:
#   ./check_composer3_permissions.sh [--raw] [--no-progress] <PROJECT_ID> <LOCATION> <ENVIRONMENT_NAME>
#
# Live progress is printed to stderr so redirecting stdout (> prod_perms.txt)
# still shows step-by-step progress in the terminal without polluting the file.
#
# Example:
#   ./check_composer3_permissions.sh <DEV_PROJECT>  asia-southeast2 <DEV_ENV>  > dev_perms.txt
#   ./check_composer3_permissions.sh <PROD_PROJECT> asia-southeast2 <PROD_ENV> > prod_perms.txt
#   diff -u <(grep -v '^# ' dev_perms.txt) <(grep -v '^# ' prod_perms.txt)
#
# Optional overrides (normally discovered from the Composer and project APIs):
#   PROJECT_NUMBER, ENV_SA, HOST_PROJECT_ID, COMPOSER_BUCKET
#
# Result labels:
#   [OK]   verified as expected
#   [FAIL] verified problem
#   [WARN] present or unusual; needs human review
#   [SKIP] could NOT be checked (usually the person running the script lacks a
#          viewer permission). A SKIP is not evidence of a problem.
#
# Exit codes: 0 = all checks ran, no FAIL | 1 = at least one FAIL
#             2 = bad arguments or aborted | 3 = no FAIL, but some checks SKIPped
#
# Safety: only describe / get / get-iam-policy / get-ancestors-iam-policy / list /
# config get-value are called. Nothing is created, changed or deleted, and
# gcloud prompts are disabled. No secret values or envVariables are ever printed.
# Output lists IAM bindings and principal emails: treat it as confidential.

set -uo pipefail
umask 077
export CLOUDSDK_CORE_DISABLE_PROMPTS=1
export CLOUDSDK_COMPONENT_MANAGER_DISABLE_UPDATE_CHECK=1

RAW_MODE=0
SHOW_PROGRESS=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --raw)         RAW_MODE=1; shift ;;
    --no-progress) SHOW_PROGRESS=0; shift ;;
    --)            shift; break ;;
    -*)            printf 'ERROR: unknown option: %s\n' "$1" >&2; exit 2 ;;
    *)             break ;;
  esac
done

die() { printf 'ERROR: %s\n' "$1" >&2; exit 2; }

if [[ $# -ne 3 ]]; then
  printf 'Usage: %s [--raw] [--no-progress] <PROJECT_ID> <LOCATION> <ENVIRONMENT_NAME>\n' "$0" >&2
  exit 2
fi

PROJECT_ID="$1"
LOCATION="$2"
ENV_NAME="$3"

PROJECT_NUMBER="${PROJECT_NUMBER:-}"
ENV_SA="${ENV_SA:-}"
HOST_PROJECT_ID="${HOST_PROJECT_ID:-}"
COMPOSER_BUCKET="${COMPOSER_BUCKET:-}"

# --- Strict validation: these values end up in gcloud arguments. ---
validate_project_id()   { [[ "$1" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]]; }
validate_project_num()  { [[ "$1" =~ ^[0-9]{1,20}$ ]]; }
validate_location()     { [[ "$1" =~ ^[a-z]+-[a-z]+[0-9]+$ ]]; }
validate_env_name()     { [[ "$1" =~ ^[a-z][a-z0-9-]{0,62}$ ]]; }
validate_sa_email()     { [[ "$1" =~ ^[a-z0-9-]+@[a-z0-9.-]+\.gserviceaccount\.com$ ]]; }
validate_bucket_name()  { [[ "$1" =~ ^[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]$ ]]; }

validate_project_id "$PROJECT_ID" || die "invalid PROJECT_ID: ${PROJECT_ID}"
validate_location "$LOCATION"     || die "invalid LOCATION: ${LOCATION}"
validate_env_name "$ENV_NAME"     || die "invalid ENVIRONMENT_NAME: ${ENV_NAME}"
[[ -z "$PROJECT_NUMBER"  ]] || validate_project_num "$PROJECT_NUMBER"  || die "invalid PROJECT_NUMBER"
[[ -z "$ENV_SA"          ]] || validate_sa_email "$ENV_SA"             || die "invalid ENV_SA"
[[ -z "$HOST_PROJECT_ID" ]] || validate_project_id "$HOST_PROJECT_ID"  || die "invalid HOST_PROJECT_ID"
[[ -z "$COMPOSER_BUCKET" ]] || validate_bucket_name "$COMPOSER_BUCKET" || die "invalid COMPOSER_BUCKET (pass the name without gs://)"

command -v gcloud >/dev/null 2>&1  || die "gcloud not found"
command -v python3 >/dev/null 2>&1 || die "python3 not found"

ERR_FILE="$(mktemp)" || die "mktemp failed"
CUSTOM_ROLES_FILE="$(mktemp)" || { rm -f -- "$ERR_FILE"; die "mktemp failed"; }
CUSTOM_PERMS_FILE="$(mktemp)" || { rm -f -- "$ERR_FILE" "$CUSTOM_ROLES_FILE"; die "mktemp failed"; }
trap 'rm -f -- "$ERR_FILE" "$CUSTOM_ROLES_FILE" "$CUSTOM_PERMS_FILE"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

PASS=0
WARN=0
FAIL=0
SKIP=0
START_SEC=$SECONDS

progress() {
  if [[ "$SHOW_PROGRESS" -eq 1 ]]; then
    printf '[%s] %s\n' "$(date +%H:%M:%S)" "$1" >&2
  fi
}

ok()   { printf '  [OK]   %s\n' "$1"; PASS=$((PASS + 1)); }
warn() { printf '  [WARN] %s\n' "$1"; WARN=$((WARN + 1)); }
fail() { printf '  [FAIL] %s\n' "$1"; FAIL=$((FAIL + 1)); }
skip() { printf '  [SKIP] %s\n' "$1"; SKIP=$((SKIP + 1)); }
info() { printf '  [INFO] %s\n' "$1"; }

header() {
  printf '\n==================================================================\n'
  printf '%s\n' "$1"
  printf '==================================================================\n'
}

# Replace environment-specific identifiers with placeholders so that a diff
# between two environments shows only real permission differences.
normalize_text() {
  if [[ "$RAW_MODE" -eq 1 ]]; then
    cat
    return 0
  fi
  python3 -c '
import sys
pairs = [
    (sys.argv[1], "<ENV_SA>"),
    (sys.argv[2], "<COMPOSER_AGENT>"),
    (sys.argv[3], "<CLOUD_SERVICES_AGENT>"),
    (sys.argv[4], "<COMPOSER_BUCKET>"),
    (sys.argv[5], "<HOST_PROJECT>"),
    (sys.argv[6], "<SERVICE_PROJECT>"),
    (sys.argv[7], "<PROJECT_NUMBER>"),
    (sys.argv[8], "<SA_PROJECT>"),
]
pairs = [(k, v) for k, v in pairs if k]
pairs.sort(key=lambda kv: len(kv[0]), reverse=True)
text = sys.stdin.read()
for old, new in pairs:
    text = text.replace(old, new)
sys.stdout.write(text)
' "$ENV_SA" "$COMPOSER_AGENT" "$CLOUD_SERVICES_AGENT" "$COMPOSER_BUCKET" "$HOST_PROJECT_ID" "$PROJECT_ID" "$PROJECT_NUMBER" "$SA_PROJECT_ID"
}

raw_err() { tr '\r\n' '  ' < "$ERR_FILE" | cut -c1-300; }
err()     { raw_err | normalize_text; }

print_list() {
  if [[ -n "$1" ]]; then
    local line
    while IFS= read -r line; do
      printf '    - %s\n' "$line"
    done <<< "$1"
  else
    printf '    (none)\n'
  fi
}

# --- Embedded Python parsers. Each exits 3 on empty or unexpected JSON. ---
read -r -d '' PY_PROJECT_META <<'PY' || true
import json, sys
raw = sys.stdin.read().strip()
if not raw:
    sys.exit(3)
data = json.loads(raw)
if not isinstance(data, dict) or not data.get("projectNumber"):
    sys.exit(3)
print(str(data["projectNumber"]) + "|" + str(data.get("lifecycleState", "UNKNOWN")))
PY

read -r -d '' PY_COMPOSER_META <<'PY' || true
import json, re, sys
raw = sys.stdin.read().strip()
if not raw:
    sys.exit(3)
data = json.loads(raw)
if not isinstance(data, dict) or not isinstance(data.get("config"), dict):
    sys.exit(3)
cfg = data["config"]
node = cfg.get("nodeConfig") or {}
sw = cfg.get("softwareConfig") or {}
enc = cfg.get("encryptionConfig") or {}
rec = cfg.get("recoveryConfig") or {}
sched_snap = rec.get("scheduledSnapshotsConfig") or {}

sa = str(node.get("serviceAccount") or "")
bucket = ""
m = re.match(r"^gs://([^/]+)", str(cfg.get("dagGcsPrefix") or ""))
if m:
    bucket = m.group(1)

snap_bucket = ""
if sched_snap.get("enabled"):
    m_snap = re.match(r"^gs://([^/]+)", str(sched_snap.get("snapshotLocation") or ""))
    if m_snap:
        snap_bucket = m_snap.group(1)

host_proj = ""
for value, pattern in (
    (str(node.get("subnetwork") or ""), r"^projects/([^/]+)/regions/"),
    (str(node.get("network") or ""), r"^projects/([^/]+)/global/networks/"),
):
    m2 = re.match(pattern, value)
    if m2:
        host_proj = m2.group(1)
        break

img = str(sw.get("imageVersion") or "")
state = str(data.get("state") or "UNKNOWN")
lineage = "true" if (sw.get("cloudDataLineageIntegration") or {}).get("enabled") else "false"
cmek = "true" if enc.get("kmsKeyName") else "false"

# Key names ONLY (never print values or envVariables to avoid leaking secrets).
overrides = sw.get("airflowConfigOverrides") or {}
metric_keys = sorted(k for k in overrides if k.startswith(("statsd-", "metrics-")))
log_keys = sorted(k for k in overrides if k.startswith("logging-"))

print("|".join([
    sa, bucket, host_proj, img, state, lineage, cmek, snap_bucket,
    ",".join(metric_keys), ",".join(log_keys)
]))
PY

read -r -d '' PY_SA_STATUS <<'PY' || true
import json, sys
raw = sys.stdin.read().strip()
if not raw:
    sys.exit(3)
data = json.loads(raw)
if not isinstance(data, dict) or "email" not in data:
    sys.exit(3)
print("DISABLED" if data.get("disabled", False) else "ENABLED")
PY

read -r -d '' PY_ROLE_LINES <<'PY' || true
def role_lines(policy, member):
    lines = set()
    if not isinstance(policy, dict):
        return lines
    for binding in policy.get("bindings", []) or []:
        role = str(binding.get("role", ""))
        cond = binding.get("condition") or {}
        title = str(cond.get("title", "")).replace("\n", " ").strip()
        expr = str(cond.get("expression", "")).replace("\n", " ").strip()
        for m in binding.get("members", []) or []:
            if m == member:
                if title or expr:
                    detail = title
                    if expr:
                        detail = (detail + " | expr=" + expr) if detail else ("expr=" + expr)
                    lines.add(role + " (CONDITIONAL: " + detail + ")")
                else:
                    lines.add(role)
            elif isinstance(m, str) and m.startswith("deleted:" + member + "?"):
                lines.add(role + " (DELETED PRINCIPAL: binding has no effect)")
    return lines
PY

read -r -d '' PY_ROLES <<'PY' || true
import json, sys
member = sys.argv[1]
raw = sys.stdin.read().strip()
if not raw:
    sys.exit(3)
data = json.loads(raw)
if not isinstance(data, dict):
    sys.exit(3)
for line in sorted(role_lines(data, member)):
    print(line)
PY
PY_ROLES="${PY_ROLE_LINES}"$'\n'"${PY_ROLES}"

read -r -d '' PY_ANCESTORS <<'PY' || true
import json, sys
member = sys.argv[1]
raw = sys.stdin.read().strip()
if not raw:
    sys.exit(3)
data = json.loads(raw)
if not isinstance(data, list):
    sys.exit(3)
counts = {}
for entry in data:
    if not isinstance(entry, dict):
        sys.exit(3)
    kind = str(entry.get("type", ""))
    if kind == "project":
        continue
    counts[kind] = counts.get(kind, 0) + 1
    label = "{}[{}]".format(kind, counts[kind])
    for line in sorted(role_lines(entry.get("policy"), member)):
        print(label + " :: " + line)
PY
PY_ANCESTORS="${PY_ROLE_LINES}"$'\n'"${PY_ANCESTORS}"

read -r -d '' PY_ANCESTOR_IDS <<'PY' || true
import json, sys
raw = sys.stdin.read().strip()
if not raw:
    sys.exit(3)
data = json.loads(raw)
if not isinstance(data, list):
    sys.exit(3)
ids, counts = [], {}
for entry in data:
    if not isinstance(entry, dict):
        sys.exit(3)
    kind = str(entry.get("type", ""))
    if kind == "project":
        continue
    counts[kind] = counts.get(kind, 0) + 1
    ids.append("{}[{}]={}".format(kind, counts[kind], entry.get("id", "?")))
print(" ".join("{}={}".format(k, counts[k]) for k in sorted(counts)) or "none")
print(" ".join(ids) or "none")
PY

read -r -d '' PY_BINDINGS <<'PY' || true
import json, sys
raw = sys.stdin.read().strip()
if not raw:
    sys.exit(3)
data = json.loads(raw)
if not isinstance(data, dict):
    sys.exit(3)
bindings = data.get("bindings", [])
if not bindings:
    print("    (no bindings on this resource)")
    sys.exit(0)
rows = set()
for binding in bindings:
    role = str(binding.get("role", ""))
    cond = binding.get("condition") or {}
    title = str(cond.get("title", "")).replace("\n", " ").strip()
    expr = str(cond.get("expression", "")).replace("\n", " ").strip()
    suffix = ""
    if title or expr:
        suffix = " (CONDITIONAL: " + title + ((" | expr=" + expr) if expr else "") + ")"
    for m in binding.get("members", []) or []:
        rows.add("    - {}{} :: {}".format(role, suffix, m))
for row in sorted(rows):
    print(row)
PY

read -r -d '' PY_CUSTOM_ROLE <<'PY' || true
import json, sys
raw = sys.stdin.read().strip()
if not raw:
    sys.exit(3)
data = json.loads(raw)
if not isinstance(data, dict) or "name" not in data:
    sys.exit(3)
stage = str(data.get("stage", "UNKNOWN"))
deleted = "True" if data.get("deleted", False) else "False"
perms = sorted(set(str(p) for p in data.get("includedPermissions", []) or []))
print("    stage={} deleted={} permission_count={}".format(stage, deleted, len(perms)))
for p in perms:
    print("      - " + p)
PY

read -r -d '' PY_DENY <<'PY' || true
import json, sys
raw = sys.stdin.read().strip()
if not raw:
    sys.exit(3)
data = json.loads(raw)
if not isinstance(data, list):
    sys.exit(3)
rows = []
for policy in data:
    if isinstance(policy, dict):
        name = str(policy.get("name", "(unnamed)"))
        display = str(policy.get("displayName", "")).replace("\n", " ").strip()
        rows.append("{}|{}".format(name, display))
for r in sorted(rows):
    print(r)
PY

# Inspects a deny policy's rules for Composer/Logging/Monitoring/Storage/IAM blocks.
read -r -d '' PY_DENY_RULES <<'PY' || true
import json, sys
raw = sys.stdin.read().strip()
if not raw:
    sys.exit(3)
data = json.loads(raw)
if not isinstance(data, dict):
    sys.exit(3)
watched = ("logging.", "monitoring.", "storage.", "composer.", "iam.", "datalineage.", "compute.")
hits = []
for rule in data.get("rules", []) or []:
    dr = rule.get("denyRule") or {}
    perms = dr.get("deniedPermissions") or []
    matched = sorted(p for p in perms if any(w in str(p) for w in watched))
    if matched:
        principals = ",".join(sorted(str(x) for x in (dr.get("deniedPrincipals") or [])))
        exceptions = ",".join(sorted(str(x) for x in (dr.get("exceptionPrincipals") or [])))
        hits.append("deniedPermissions={} | deniedPrincipals={} | exceptions={}".format(
            ",".join(matched), principals or "(none)", exceptions or "(none)"
        ))
for h in sorted(set(hits)):
    print(h)
PY

strip_scope() {
  local line
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    printf '%s\n' "${line#* :: }"
  done <<< "$1"
}

record_custom_roles() {
  local roles_list="$1" line role_id
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    role_id="${line%% *}"
    if [[ "$role_id" == projects/*/roles/* || "$role_id" == organizations/*/roles/* ]]; then
      printf '%s\n' "$role_id" >> "$CUSTOM_ROLES_FILE"
    fi
  done <<< "$roles_list"
}

# 0 = bound unconditionally, 2 = bound only with a condition, 1 = not bound.
check_role_state() {
  local roles_list="$1" target="$2" line found_cond=0
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    [[ "$line" == *"DELETED PRINCIPAL"* ]] && continue
    if [[ "$line" == "$target" ]]; then
      return 0
    elif [[ "$line" == "${target} (CONDITIONAL:"* ]]; then
      found_cond=1
    fi
  done <<< "$roles_list"
  [[ "$found_cond" -eq 1 ]] && return 2
  return 1
}

# Checks whether an account has an effective capability via ANY unconditional
# predefined role in the provided list OR an expanded non-deleted custom role
# containing the exact GCP permission.
# Args: combined_role_lines, permission_name, predefined_roles_csv, parents_known
has_effective_perm() {
  local roles_list="$1" perm="$2" predefined_csv="$3"
  local r IFS_OLD="$IFS"
  IFS=','
  for r in $predefined_csv; do
    IFS="$IFS_OLD"
    if check_role_state "$roles_list" "$r"; then
      return 0
    fi
    IFS=','
  done
  IFS="$IFS_OLD"

  # Check non-deleted custom roles bound unconditionally to this principal
  local line role_id
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    [[ "$line" == *"DELETED PRINCIPAL"* || "$line" == *"CONDITIONAL:"* ]] && continue
    role_id="${line%% *}"
    if [[ "$role_id" == projects/*/roles/* || "$role_id" == organizations/*/roles/* ]]; then
      if grep -Fxq "${role_id}|${perm}" "$CUSTOM_PERMS_FILE" 2>/dev/null; then
        return 0
      fi
    fi
  done <<< "$roles_list"
  return 1
}

assert_required_role() {
  local roles_list="$1" inherited="$2" target="$3" scope="$4" where="$5" parents_known="$6" rc=0 irc=0
  check_role_state "$roles_list" "$target" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    ok "${scope}: ${target} is granted on ${where}."
    return 0
  fi
  if [[ "$rc" -eq 2 ]]; then
    warn "${scope}: ${target} is granted on ${where} ONLY with an IAM condition; check that the condition still holds."
    return 0
  fi
  if [[ "$parents_known" -ne 1 ]]; then
    warn "${scope}: ${target} is not granted directly on ${where}. Parent folder/organization grants were not read, so it may still be inherited."
    return 0
  fi
  check_role_state "$inherited" "$target" || irc=$?
  if [[ "$irc" -eq 0 ]]; then
    ok "${scope}: ${target} is inherited from a parent folder/organization."
  elif [[ "$irc" -eq 2 ]]; then
    warn "${scope}: ${target} is inherited ONLY with an IAM condition; check that the condition still holds."
  else
    fail "${scope}: ${target} is not granted on ${where} or on any parent folder/organization. (Grants via groups are not detected.)"
  fi
}

assert_runtime_perm() {
  local combined_roles="$1" perm="$2" predefined_csv="$3" purpose="$4" parents_known="$5"
  if has_effective_perm "$combined_roles" "$perm" "$predefined_csv"; then
    ok "<ENV_SA> runtime permission (${purpose}): ${perm} covered."
  elif [[ "$parents_known" -ne 1 ]]; then
    warn "<ENV_SA> runtime permission (${purpose}): ${perm} not found in project roles (parents not read)."
  else
    fail "<ENV_SA> runtime permission (${purpose}): ${perm} NOT covered by direct, inherited, or custom roles."
  fi
}

flag_special() {
  local roles_list="$1" who="$2"
  if [[ "$roles_list" == *"DELETED PRINCIPAL"* ]]; then
    fail "${who}: a binding exists for a DELETED principal with this email. The account was deleted (and possibly recreated); that grant no longer applies."
  fi
  if [[ "$roles_list" == *"CONDITIONAL:"* ]]; then
    warn "${who}: has conditional binding(s); review the printed expression(s)."
  fi
}

progress "Starting read-only Composer 3 permission check (${PROJECT_ID} / ${ENV_NAME}, ${LOCATION})"

# --- Step A: project metadata ---
progress "[1/11] Reading project metadata (gcloud projects describe)..."
PROJ_STATE="UNKNOWN"
if proj_desc=$(gcloud projects describe "$PROJECT_ID" --quiet --format=json 2>"$ERR_FILE"); then
  if proj_meta=$(python3 -c "$PY_PROJECT_META" <<< "$proj_desc" 2>"$ERR_FILE"); then
    discovered_num="${proj_meta%%|*}"
    PROJ_STATE="${proj_meta#*|}"
    validate_project_num "$discovered_num" || die "unexpected projectNumber from API: ${discovered_num}"
    if [[ -n "$PROJECT_NUMBER" && "$PROJECT_NUMBER" != "$discovered_num" ]]; then
      die "PROJECT_NUMBER mismatch: ${PROJECT_ID} is ${discovered_num}, but the override was ${PROJECT_NUMBER}"
    fi
    PROJECT_NUMBER="$discovered_num"
  else
    die "could not parse project metadata for ${PROJECT_ID}"
  fi
else
  [[ -n "$PROJECT_NUMBER" ]] || die "cannot describe project ${PROJECT_ID} (needs resourcemanager.projects.get, e.g. roles/browser; or pass PROJECT_NUMBER=...): $(raw_err)"
fi

# --- Step B: Composer environment metadata ---
progress "[2/11] Reading Composer environment details (gcloud composer environments describe)..."
IMAGE_VERSION="(unknown)"
ENV_STATE="(unknown)"
LINEAGE_ENABLED="unknown"
CMEK_ENABLED="unknown"
SNAP_BUCKET=""
METRIC_OVERRIDE_KEYS=""
LOG_OVERRIDE_KEYS=""
DISCOVERED_HOST_PROJECT=""
if env_desc=$(gcloud composer environments describe "$ENV_NAME" --location="$LOCATION" --project="$PROJECT_ID" --quiet --format=json 2>"$ERR_FILE"); then
  if env_meta=$(python3 -c "$PY_COMPOSER_META" <<< "$env_desc" 2>"$ERR_FILE"); then
    IFS='|' read -r disc_sa disc_bucket disc_host disc_img disc_state disc_lin disc_cmek disc_snap disc_mkeys disc_lkeys <<< "$env_meta"
    if [[ -z "$ENV_SA" && -n "$disc_sa" ]]; then ENV_SA="$disc_sa"; fi
    if [[ -z "$COMPOSER_BUCKET" && -n "$disc_bucket" ]]; then COMPOSER_BUCKET="$disc_bucket"; fi
    if [[ -n "$disc_host" && "$disc_host" != "$PROJECT_ID" ]]; then DISCOVERED_HOST_PROJECT="$disc_host"; fi
    if [[ -n "$disc_img" ]]; then IMAGE_VERSION="$disc_img"; fi
    if [[ -n "$disc_state" ]]; then ENV_STATE="$disc_state"; fi
    LINEAGE_ENABLED="$disc_lin"
    CMEK_ENABLED="$disc_cmek"
    SNAP_BUCKET="$disc_snap"
    METRIC_OVERRIDE_KEYS="$disc_mkeys"
    LOG_OVERRIDE_KEYS="$disc_lkeys"
  else
    die "could not parse the Composer environment description for ${ENV_NAME}"
  fi
else
  [[ -n "$ENV_SA" ]] || die "cannot describe Composer environment ${ENV_NAME} in ${LOCATION} (needs composer.environments.get; or pass ENV_SA=...): $(raw_err)"
fi

if [[ -z "$ENV_SA" ]]; then
  ENV_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
fi
if [[ -z "$HOST_PROJECT_ID" && -n "$DISCOVERED_HOST_PROJECT" ]]; then
  HOST_PROJECT_ID="$DISCOVERED_HOST_PROJECT"
fi

# Determine which project owns ENV_SA (handles cross-project service accounts cleanly)
SA_PROJECT_ID="$PROJECT_ID"
IS_CROSS_PROJECT_SA=0
if [[ "$ENV_SA" =~ @([a-z][a-z0-9-]{4,28}[a-z0-9])\.iam\.gserviceaccount\.com$ ]]; then
  sa_owner_proj="${BASH_REMATCH[1]}"
  if [[ "$sa_owner_proj" != "$PROJECT_ID" ]]; then
    SA_PROJECT_ID="$sa_owner_proj"
    IS_CROSS_PROJECT_SA=1
  fi
fi

# Validate all API-discovered identifiers before reusing in gcloud args.
validate_sa_email "$ENV_SA" || die "unexpected environment service account: ${ENV_SA}"
[[ -z "$HOST_PROJECT_ID" ]] || validate_project_id "$HOST_PROJECT_ID" || die "unexpected host project: ${HOST_PROJECT_ID}"
[[ -z "$COMPOSER_BUCKET" ]] || validate_bucket_name "$COMPOSER_BUCKET" || die "unexpected bucket: ${COMPOSER_BUCKET}"
[[ -z "$SNAP_BUCKET"     ]] || validate_bucket_name "$SNAP_BUCKET"     || die "unexpected snapshot bucket: ${SNAP_BUCKET}"

COMPOSER_AGENT="service-${PROJECT_NUMBER}@cloudcomposer-accounts.iam.gserviceaccount.com"
CLOUD_SERVICES_AGENT="${PROJECT_NUMBER}@cloudservices.gserviceaccount.com"
ACTIVE_ACCOUNT="$(gcloud config get-value account --quiet 2>/dev/null || printf '(unknown)')"

# --- Header: lines start with '# ' so they can be excluded from a diff. ---
printf '# ==================================================================\n'
printf '# Cloud Composer 3 permission snapshot (read-only, no log access)\n'
printf '#   Running as          : %s\n' "$ACTIVE_ACCOUNT"
printf '#   Project             : %s (%s)\n' "$PROJECT_ID" "$PROJECT_NUMBER"
printf '#   Environment         : %s (%s)\n' "$ENV_NAME" "$LOCATION"
printf '#   Image version       : %s (state=%s)\n' "$IMAGE_VERSION" "$ENV_STATE"
printf '#   Environment SA      : %s (owner=%s)\n' "$ENV_SA" "$SA_PROJECT_ID"
printf '#   Composer agent      : %s\n' "$COMPOSER_AGENT"
printf '#   Google APIs agent   : %s\n' "$CLOUD_SERVICES_AGENT"
printf '#   Shared VPC host     : %s\n' "${HOST_PROJECT_ID:-(none detected)}"
printf '#   Environment bucket  : %s\n' "${COMPOSER_BUCKET:-(not discovered)}"
printf '#   Data Lineage / CMEK : lineage=%s cmek=%s\n' "$LINEAGE_ENABLED" "$CMEK_ENABLED"
printf '#   Output mode         : %s\n' "$([[ "$RAW_MODE" -eq 1 ]] && printf 'raw' || printf 'normalized for diff')"
printf '# ==================================================================\n'

header "1. Project, SA status, and monitoring/logging override keys"
progress "[3/11] Checking environment service account status..."
printf '  Project lifecycleState : %s\n' "$PROJ_STATE"
SA_STATE="UNKNOWN"
if sa_json=$(gcloud iam service-accounts describe "$ENV_SA" --project="$SA_PROJECT_ID" --quiet --format=json 2>"$ERR_FILE"); then
  if SA_STATE=$(python3 -c "$PY_SA_STATUS" <<< "$sa_json" 2>"$ERR_FILE"); then
    printf '  <ENV_SA> status        : %s\n' "$SA_STATE"
  else
    SA_STATE="UNKNOWN"
    skip "Could not parse the service account description."
  fi
else
  skip "Cannot describe <ENV_SA>: $(err)"
fi
printf '  Data Lineage enabled   : %s\n' "$LINEAGE_ENABLED"
printf '  CMEK enabled           : %s\n' "$CMEK_ENABLED"
printf '  Cross-project ENV_SA   : %s\n' "$([[ "$IS_CROSS_PROJECT_SA" -eq 1 ]] && printf 'true' || printf 'false')"
printf '  statsd/metrics keys    : %s\n' "${METRIC_OVERRIDE_KEYS:-(none)}"
printf '  logging override keys  : %s\n' "${LOG_OVERRIDE_KEYS:-(none)}"

header "2. Roles granted on the service project (<SERVICE_PROJECT>)"
progress "[4/11] Reading service project IAM policy (${PROJECT_ID})..."
ENV_ROLES=""
AGENT_ROLES=""
CS_ROLES=""
PROJ_IAM_OK=0
if proj_iam=$(gcloud projects get-iam-policy "$PROJECT_ID" --quiet --format=json 2>"$ERR_FILE"); then
  PROJ_IAM_OK=1
  printf -- '--- <ENV_SA> ---\n'
  if ENV_ROLES=$(python3 -c "$PY_ROLES" "serviceAccount:${ENV_SA}" <<< "$proj_iam" 2>"$ERR_FILE"); then
    record_custom_roles "$ENV_ROLES"
    print_list "$ENV_ROLES" | normalize_text
  else
    PROJ_IAM_OK=0
  fi
  printf '\n--- <COMPOSER_AGENT> ---\n'
  if AGENT_ROLES=$(python3 -c "$PY_ROLES" "serviceAccount:${COMPOSER_AGENT}" <<< "$proj_iam" 2>"$ERR_FILE"); then
    record_custom_roles "$AGENT_ROLES"
    print_list "$AGENT_ROLES" | normalize_text
  else
    PROJ_IAM_OK=0
  fi
  printf '\n--- <CLOUD_SERVICES_AGENT> ---\n'
  if CS_ROLES=$(python3 -c "$PY_ROLES" "serviceAccount:${CLOUD_SERVICES_AGENT}" <<< "$proj_iam" 2>"$ERR_FILE"); then
    record_custom_roles "$CS_ROLES"
    print_list "$CS_ROLES" | normalize_text
  else
    PROJ_IAM_OK=0
  fi
  if [[ "$PROJ_IAM_OK" -ne 1 ]]; then
    skip "Could not parse the IAM policy of <SERVICE_PROJECT>."
  fi
else
  skip "Cannot read the IAM policy of <SERVICE_PROJECT>: $(err)"
fi

header "3. IAM policy set on the environment service account itself"
progress "[5/11] Reading service account-level IAM policy..."
SA_LEVEL_AGENT_ROLES=""
SA_LEVEL_CS_ROLES=""
SA_IAM_OK=0
if sa_iam=$(gcloud iam service-accounts get-iam-policy "$ENV_SA" --project="$SA_PROJECT_ID" --quiet --format=json 2>"$ERR_FILE"); then
  if sa_bindings=$(python3 -c "$PY_BINDINGS" <<< "$sa_iam" 2>"$ERR_FILE"); then
    SA_IAM_OK=1
    printf '%s\n' "$sa_bindings" | normalize_text
    SA_LEVEL_AGENT_ROLES=$(python3 -c "$PY_ROLES" "serviceAccount:${COMPOSER_AGENT}" <<< "$sa_iam" 2>/dev/null || true)
    SA_LEVEL_CS_ROLES=$(python3 -c "$PY_ROLES" "serviceAccount:${CLOUD_SERVICES_AGENT}" <<< "$sa_iam" 2>/dev/null || true)
  else
    skip "Could not parse the IAM policy of <ENV_SA>."
  fi
else
  skip "Cannot read the IAM policy of <ENV_SA>: $(err)"
fi

header "4. Roles inherited from parent folders / organization"
progress "[6/11] Reading parent folder/organization IAM policies (can take a few seconds)..."
PARENTS_OK=0
INH_ENV=""
INH_AGENT=""
INH_CS=""
if anc_json=$(gcloud projects get-ancestors-iam-policy "$PROJECT_ID" --quiet --format=json 2>"$ERR_FILE"); then
  if anc_meta=$(python3 -c "$PY_ANCESTOR_IDS" <<< "$anc_json" 2>"$ERR_FILE"); then
    printf '  Parent levels : %s\n' "$(sed -n '1p' <<< "$anc_meta")"
    printf '# Parent IDs    : %s\n' "$(sed -n '2p' <<< "$anc_meta")"
    PARENTS_OK=1
    printf -- '--- <ENV_SA> ---\n'
    if inh_out=$(python3 -c "$PY_ANCESTORS" "serviceAccount:${ENV_SA}" <<< "$anc_json" 2>"$ERR_FILE"); then
      print_list "$inh_out" | normalize_text
      INH_ENV="$(strip_scope "$inh_out")"
      record_custom_roles "$INH_ENV"
    else
      PARENTS_OK=0
    fi
    printf '\n--- <COMPOSER_AGENT> ---\n'
    if inh_out=$(python3 -c "$PY_ANCESTORS" "serviceAccount:${COMPOSER_AGENT}" <<< "$anc_json" 2>"$ERR_FILE"); then
      print_list "$inh_out" | normalize_text
      INH_AGENT="$(strip_scope "$inh_out")"
      record_custom_roles "$INH_AGENT"
    else
      PARENTS_OK=0
    fi
    printf '\n--- <CLOUD_SERVICES_AGENT> ---\n'
    if inh_out=$(python3 -c "$PY_ANCESTORS" "serviceAccount:${CLOUD_SERVICES_AGENT}" <<< "$anc_json" 2>"$ERR_FILE"); then
      print_list "$inh_out" | normalize_text
      INH_CS="$(strip_scope "$inh_out")"
      record_custom_roles "$INH_CS"
    else
      PARENTS_OK=0
    fi
  fi
  if [[ "$PARENTS_OK" -ne 1 ]]; then
    skip "Could not parse the parent folder/organization IAM policies."
  fi
else
  skip "Cannot read parent folder/organization IAM policies (needs getIamPolicy on each parent): $(err)"
fi

header "5. Roles granted on the Shared VPC host project (<HOST_PROJECT>)"
HOST_AGENT_ROLES=""
HOST_IAM_OK=0
if [[ -n "$HOST_PROJECT_ID" ]]; then
  progress "[7/11] Reading Shared VPC host project IAM policy (${HOST_PROJECT_ID})..."
  if host_iam=$(gcloud projects get-iam-policy "$HOST_PROJECT_ID" --quiet --format=json 2>"$ERR_FILE"); then
    HOST_IAM_OK=1
    printf -- '--- <COMPOSER_AGENT> ---\n'
    if HOST_AGENT_ROLES=$(python3 -c "$PY_ROLES" "serviceAccount:${COMPOSER_AGENT}" <<< "$host_iam" 2>"$ERR_FILE"); then
      record_custom_roles "$HOST_AGENT_ROLES"
      print_list "$HOST_AGENT_ROLES" | normalize_text
    else
      HOST_IAM_OK=0
    fi
    printf '\n--- <ENV_SA> ---\n'
    if host_env_roles=$(python3 -c "$PY_ROLES" "serviceAccount:${ENV_SA}" <<< "$host_iam" 2>"$ERR_FILE"); then
      record_custom_roles "$host_env_roles"
      print_list "$host_env_roles" | normalize_text
    else
      HOST_IAM_OK=0
    fi
    if [[ "$HOST_IAM_OK" -ne 1 ]]; then
      skip "Could not parse the IAM policy of <HOST_PROJECT>."
    fi
  else
    skip "Cannot read the IAM policy of <HOST_PROJECT> (a network admin may need to run this): $(err)"
  fi
else
  progress "[7/11] Skipping Shared VPC host project check (none detected)."
  printf '    (no Shared VPC host project detected; pass HOST_PROJECT_ID=<id> if there is one)\n'
fi

header "6. Roles granted on the environment bucket (gs://<COMPOSER_BUCKET>)"
BUCKET_ENV_ROLES=""
if [[ -n "$COMPOSER_BUCKET" ]]; then
  progress "[8/11] Reading environment bucket IAM policy (gs://${COMPOSER_BUCKET})..."
  if bucket_iam=$(gcloud storage buckets get-iam-policy "gs://${COMPOSER_BUCKET}" --project="$PROJECT_ID" --quiet --format=json 2>"$ERR_FILE"); then
    printf -- '--- <ENV_SA> ---\n'
    if BUCKET_ENV_ROLES=$(python3 -c "$PY_ROLES" "serviceAccount:${ENV_SA}" <<< "$bucket_iam" 2>"$ERR_FILE"); then
      record_custom_roles "$BUCKET_ENV_ROLES"
      print_list "$BUCKET_ENV_ROLES" | normalize_text
      flag_special "$BUCKET_ENV_ROLES" "<ENV_SA> (bucket)"
    else
      skip "Could not parse the bucket IAM policy for <ENV_SA>."
    fi
    printf '\n--- <COMPOSER_AGENT> ---\n'
    if b_agent=$(python3 -c "$PY_ROLES" "serviceAccount:${COMPOSER_AGENT}" <<< "$bucket_iam" 2>"$ERR_FILE"); then
      record_custom_roles "$b_agent"
      print_list "$b_agent" | normalize_text
      flag_special "$b_agent" "<COMPOSER_AGENT> (bucket)"
    else
      skip "Could not parse the bucket IAM policy for <COMPOSER_AGENT>."
    fi
    if [[ -n "$SNAP_BUCKET" && "$SNAP_BUCKET" != "$COMPOSER_BUCKET" ]]; then
      info "Scheduled snapshots use a separate bucket; verify <ENV_SA> also has object read/write access there."
    fi
    info "'(none)' is normal: bucket access usually comes from project-level roles."
  else
    skip "Cannot read the IAM policy of gs://<COMPOSER_BUCKET>: $(err)"
  fi
else
  progress "[8/11] Skipping bucket IAM check (bucket not discovered)."
  printf '    (bucket not discovered; pass COMPOSER_BUCKET=<name> to include it)\n'
fi

header "7. Permissions inside custom roles used above"
progress "[9/11] Expanding custom role permissions (if any)..."
DELETED_CUSTOM_ROLES=""
DISABLED_CUSTOM_ROLES=""
describe_custom_role() {
  local full_role="$1" norm_role r_json r_out p
  norm_role=$(printf '%s' "$full_role" | normalize_text)
  progress "       -> describing custom role: ${full_role}"
  printf '  Role: %s\n' "$norm_role"
  if [[ "$full_role" =~ ^projects/([a-z][a-z0-9-]{4,28}[a-z0-9])/roles/([A-Za-z0-9_.]+)$ ]]; then
    r_json=$(gcloud iam roles describe "${BASH_REMATCH[2]}" --project="${BASH_REMATCH[1]}" --quiet --format=json 2>"$ERR_FILE") \
      || { skip "Cannot describe custom role ${norm_role}: $(err)"; return 0; }
  elif [[ "$full_role" =~ ^organizations/([0-9]{1,20})/roles/([A-Za-z0-9_.]+)$ ]]; then
    r_json=$(gcloud iam roles describe "${BASH_REMATCH[2]}" --organization="${BASH_REMATCH[1]}" --quiet --format=json 2>"$ERR_FILE") \
      || { skip "Cannot describe custom role ${norm_role}: $(err)"; return 0; }
  else
    skip "Unrecognized custom role name: ${norm_role}"
    return 0
  fi
  if r_out=$(python3 -c "$PY_CUSTOM_ROLE" <<< "$r_json" 2>"$ERR_FILE"); then
    printf '%s\n' "$r_out"
    if [[ "$r_out" == *"deleted=True"* ]]; then
      DELETED_CUSTOM_ROLES+="${norm_role}"$'\n'
    else
      # Record effective permissions for non-deleted custom roles
      while IFS= read -r p; do
        if [[ "$p" == "      - "* ]]; then
          printf '%s|%s\n' "$full_role" "${p#      - }" >> "$CUSTOM_PERMS_FILE"
        fi
      done <<< "$r_out"
    fi
    if [[ "$r_out" == *"stage=DISABLED"* ]]; then DISABLED_CUSTOM_ROLES+="${norm_role}"$'\n'; fi
  else
    skip "Could not parse custom role ${norm_role}."
  fi
}
if [[ -s "$CUSTOM_ROLES_FILE" ]]; then
  while IFS= read -r custom_role; do
    [[ -z "$custom_role" ]] && continue
    describe_custom_role "$custom_role"
  done < <(sort -u "$CUSTOM_ROLES_FILE")
else
  printf '    (no custom roles are granted to these accounts)\n'
fi

header "8. Required & Composer-related APIs in <SERVICE_PROJECT>"
progress "[10/11] Listing enabled APIs in ${PROJECT_ID} (can take a few seconds)..."
APIS_OK=0
ENABLED_APIS=""
if ENABLED_APIS=$(gcloud services list --enabled --project="$PROJECT_ID" --quiet --format="value(config.name)" 2>"$ERR_FILE"); then
  APIS_OK=1
  for api in \
    artifactregistry.googleapis.com \
    bigquery.googleapis.com \
    cloudbuild.googleapis.com \
    cloudkms.googleapis.com \
    cloudresourcemanager.googleapis.com \
    composer.googleapis.com \
    compute.googleapis.com \
    datalineage.googleapis.com \
    dataplex.googleapis.com \
    iam.googleapis.com \
    iamcredentials.googleapis.com \
    logging.googleapis.com \
    monitoring.googleapis.com \
    pubsub.googleapis.com \
    secretmanager.googleapis.com \
    servicedirectory.googleapis.com \
    sqladmin.googleapis.com \
    storage.googleapis.com; do
    if grep -Fxq "$api" <<< "$ENABLED_APIS"; then
      printf '    %-36s : enabled\n' "$api"
    else
      printf '    %-36s : not enabled\n' "$api"
    fi
  done
else
  skip "Cannot list enabled APIs: $(err)"
fi

header "9. Deny policies attached to the project (<PROJECT_NUMBER>)"
progress "[11/11] Listing project-level IAM deny policies..."
DENY_HITS=""
if deny_json=$(gcloud iam policies list \
    --attachment-point="cloudresourcemanager.googleapis.com/projects/${PROJECT_NUMBER}" \
    --kind=denypolicies \
    --project="$PROJECT_ID" \
    --quiet \
    --format=json 2>"$ERR_FILE"); then
  if deny_rows=$(python3 -c "$PY_DENY" <<< "$deny_json" 2>"$ERR_FILE"); then
    if [[ -z "$deny_rows" ]]; then
      printf '    (none attached to the project)\n'
    else
      while IFS='|' read -r d_name d_disp; do
        [[ -z "$d_name" ]] && continue
        norm_d=$(printf '%s' "$d_name" | normalize_text)
        printf '    - %s%s\n' "$norm_d" "${d_disp:+ (${d_disp})}"
        d_id="${d_name##*/}"
        if [[ "$d_id" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]]; then
          if d_detail=$(gcloud iam policies get "$d_id" \
              --attachment-point="cloudresourcemanager.googleapis.com/projects/${PROJECT_NUMBER}" \
              --kind=denypolicies \
              --project="$PROJECT_ID" \
              --quiet \
              --format=json 2>"$ERR_FILE"); then
            if rule_hits=$(python3 -c "$PY_DENY_RULES" <<< "$d_detail" 2>"$ERR_FILE"); then
              if [[ -n "$rule_hits" ]]; then
                DENY_HITS+="${norm_d}: ${rule_hits}"$'\n'
                printf '%s\n' "$rule_hits" | sed 's/^/        RULE: /' | normalize_text
              fi
            fi
          else
            warn "Deny policy ${norm_d} exists, but could not inspect rules (needs roles/iam.denyReviewer): $(err)"
          fi
        fi
      done <<< "$deny_rows"
      warn "Project-level deny policies exist; confirm none block Composer, Logging, Monitoring, Storage, or IAM."
    fi
  else
    skip "Could not parse the deny policy list."
  fi
else
  skip "Cannot list deny policies: $(err)"
fi
info "Deny policies on parent folders and the organization are not listed."

header "10. Composer 3 Required Accounts, Logging & Heartbeat Checks"
if [[ "$PROJ_STATE" == "ACTIVE" ]]; then
  ok "Project is ACTIVE."
elif [[ "$PROJ_STATE" == "UNKNOWN" ]]; then
  skip "Project state was not read."
else
  fail "Project lifecycleState is ${PROJ_STATE} (expected ACTIVE)."
fi

case "$SA_STATE" in
  ENABLED)  ok "<ENV_SA> is enabled." ;;
  DISABLED) fail "<ENV_SA> is DISABLED." ;;
  *)        skip "<ENV_SA> enabled/disabled state was not read." ;;
esac

if [[ -n "$METRIC_OVERRIDE_KEYS" ]]; then
  warn "Airflow statsd/metrics config overrides detected (${METRIC_OVERRIDE_KEYS}) — custom statsd overrides break Composer Scheduler heartbeat & metrics."
else
  ok "No Airflow statsd/metrics config overrides found (heartbeats/metrics relay intact)."
fi

if [[ "$PROJ_IAM_OK" -eq 1 ]]; then
  ALL_ENV_ROLES="${ENV_ROLES}"$'\n'"${INH_ENV}"
  ALL_ENV_STORAGE_ROLES="${ALL_ENV_ROLES}"$'\n'"${BUCKET_ENV_ROLES}"

  flag_special "$ENV_ROLES" "<ENV_SA>"
  assert_required_role "$ENV_ROLES" "$INH_ENV" "roles/composer.worker" "<ENV_SA>" "the service project" "$PARENTS_OK"

  # Explicit effective runtime permission checks (Composer 3 logs, heartbeats/metrics, storage, lineage)
  assert_runtime_perm "$ALL_ENV_ROLES" "logging.logEntries.create" \
    "roles/composer.worker,roles/logging.logWriter,roles/logging.admin,roles/editor,roles/owner" \
    "Airflow/task logs" "$PARENTS_OK"
  assert_runtime_perm "$ALL_ENV_ROLES" "monitoring.timeSeries.create" \
    "roles/composer.worker,roles/monitoring.metricWriter,roles/monitoring.editor,roles/monitoring.admin,roles/editor,roles/owner" \
    "heartbeats & monitoring metrics" "$PARENTS_OK"
  assert_runtime_perm "$ALL_ENV_ROLES" "monitoring.timeSeries.list" \
    "roles/composer.worker,roles/monitoring.viewer,roles/monitoring.editor,roles/monitoring.admin,roles/viewer,roles/editor,roles/owner" \
    "monitoring metric queries" "$PARENTS_OK"
  assert_runtime_perm "$ALL_ENV_STORAGE_ROLES" "storage.objects.list" \
    "roles/composer.worker,roles/storage.objectAdmin,roles/storage.admin,roles/storage.objectUser,roles/editor,roles/owner" \
    "DAGs/bucket sync" "$PARENTS_OK"
  assert_runtime_perm "$ALL_ENV_ROLES" "composer.environments.get" \
    "roles/composer.worker,roles/composer.user,roles/composer.admin,roles/composer.environmentAndStorageObjectViewer,roles/viewer,roles/editor,roles/owner" \
    "environment metadata" "$PARENTS_OK"
  if [[ "$LINEAGE_ENABLED" == "true" ]]; then
    assert_runtime_perm "$ALL_ENV_ROLES" "datalineage.events.create" \
      "roles/composer.worker,roles/datalineage.producer,roles/datalineage.admin,roles/editor,roles/owner" \
      "Data Lineage integration" "$PARENTS_OK"
  fi

  flag_special "$AGENT_ROLES" "<COMPOSER_AGENT>"
  assert_required_role "$AGENT_ROLES" "$INH_AGENT" "roles/composer.serviceAgent" "<COMPOSER_AGENT>" "the service project" "$PARENTS_OK"
  info "roles/composer.ServiceAgentV2Ext is a Composer 2 requirement; Composer 3 does not need it."

  flag_special "$CS_ROLES" "<CLOUD_SERVICES_AGENT>"
  cs_rc=0
  check_role_state "$CS_ROLES" "roles/editor" || cs_rc=$?
  if [[ "$cs_rc" -eq 0 ]]; then
    ok "<CLOUD_SERVICES_AGENT>: roles/editor is granted (the documented default)."
  else
    warn "<CLOUD_SERVICES_AGENT>: roles/editor is not granted unconditionally on the service project. Google recommends keeping this default."
  fi
else
  skip "Role and runtime permission checks were not performed (service project IAM policy not read)."
fi

if [[ "$IS_CROSS_PROJECT_SA" -eq 1 ]]; then
  if [[ "$SA_IAM_OK" -eq 1 ]]; then
    assert_required_role "$SA_LEVEL_AGENT_ROLES" "" "roles/iam.serviceAccountUser" "<COMPOSER_AGENT> on cross-project <ENV_SA>" "<ENV_SA>" 1
    assert_required_role "$SA_LEVEL_CS_ROLES" "" "roles/iam.serviceAccountUser" "<CLOUD_SERVICES_AGENT> on cross-project <ENV_SA>" "<ENV_SA>" 1
  else
    skip "Cross-project <ENV_SA> detected, but SA-level IAM policy could not be read."
  fi
fi

if [[ -z "$HOST_PROJECT_ID" ]]; then
  info "No Shared VPC host project detected; the Shared VPC role check does not apply."
elif [[ "$HOST_IAM_OK" -eq 1 ]]; then
  flag_special "$HOST_AGENT_ROLES" "<COMPOSER_AGENT> (host project)"
  assert_required_role "$HOST_AGENT_ROLES" "" "roles/composer.sharedVpcAgent" "<COMPOSER_AGENT>" "the host project" 0
else
  skip "roles/composer.sharedVpcAgent was not checked (host project IAM policy not read)."
fi

if [[ -n "$DELETED_CUSTOM_ROLES" ]]; then
  while IFS= read -r r; do
    [[ -z "$r" ]] && continue
    fail "Custom role ${r} is DELETED: bindings to it grant no permissions."
  done <<< "$DELETED_CUSTOM_ROLES"
fi
if [[ -n "$DISABLED_CUSTOM_ROLES" ]]; then
  while IFS= read -r r; do
    [[ -z "$r" ]] && continue
    warn "Custom role ${r} is in stage DISABLED."
  done <<< "$DISABLED_CUSTOM_ROLES"
fi

if [[ -n "$DENY_HITS" ]]; then
  fail "Project-level IAM Deny policy matches Composer/Logging/Monitoring/Storage/IAM permissions (see Section 9)."
fi

if [[ "$APIS_OK" -eq 1 ]]; then
  for req_api in \
    composer.googleapis.com \
    logging.googleapis.com \
    monitoring.googleapis.com \
    storage.googleapis.com \
    compute.googleapis.com \
    cloudresourcemanager.googleapis.com \
    pubsub.googleapis.com \
    servicedirectory.googleapis.com \
    sqladmin.googleapis.com; do
    if grep -Fxq "$req_api" <<< "$ENABLED_APIS"; then
      ok "Required Composer 3 API enabled: ${req_api}"
    else
      fail "Required Composer 3 API NOT enabled: ${req_api}"
    fi
  done
  if [[ "$LINEAGE_ENABLED" == "true" ]]; then
    if grep -Fxq "datalineage.googleapis.com" <<< "$ENABLED_APIS"; then
      ok "Feature API enabled (Data Lineage): datalineage.googleapis.com"
    else
      fail "Data Lineage is enabled on this environment, but datalineage.googleapis.com is NOT enabled."
    fi
  fi
  if [[ "$CMEK_ENABLED" == "true" ]]; then
    if grep -Fxq "cloudkms.googleapis.com" <<< "$ENABLED_APIS"; then
      ok "Feature API enabled (CMEK): cloudkms.googleapis.com"
    else
      fail "CMEK is enabled on this environment, but cloudkms.googleapis.com is NOT enabled."
    fi
  fi
else
  skip "Required API checks were not performed (enabled APIs list not read)."
fi

printf '\nSummary: PASS=%d | WARN=%d | FAIL=%d | SKIP=%d\n' "$PASS" "$WARN" "$FAIL" "$SKIP"
if [[ "$SKIP" -gt 0 ]]; then
  printf 'INCOMPLETE: %d check(s) could not be performed. The usual cause is a missing viewer\n' "$SKIP"
  printf 'permission for the person running the script; it is not evidence of a problem.\n'
fi
printf 'Not covered: grants made through groups, deny policies above the project, VPC-SC\n'
printf 'perimeters, and the Google-managed tenant project where Composer 3 components run.\n'

ELAPSED=$((SECONDS - START_SEC))
progress "Done in ${ELAPSED}s (PASS=${PASS} WARN=${WARN} FAIL=${FAIL} SKIP=${SKIP})."

if [[ "$FAIL" -gt 0 ]]; then
  exit 1
elif [[ "$SKIP" -gt 0 ]]; then
  exit 3
fi
exit 0
