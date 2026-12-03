#!/usr/bin/env bash
# Launch the prediction stack on RunPod against the data volume.
#   scripts/launch_predict.sh test      # run the T-01..T-15 suite on a CPU pod
#   scripts/launch_predict.sh market    # build whole-market panel + universe (m1x) — CPU
#   scripts/launch_predict.sh stage1    # Stage-1 pipeline (features->LGBM->backtest->gates) — CPU
#   scripts/launch_predict.sh stage2    # Stage-2 GRU+CNN+FinBERT — GPU
#   scripts/launch_predict.sh predict   # latest-date scores -> target book -> suggestions — CPU
#
# USE_MARKET=1 (default) points stage1/predict at the m1x whole-market universe;
# KEEP_POD=1 leaves the pod alive for inspection.
#
# VOLUME CONTRACT: the pod mounts the one data volume (crimtr8kbf) at /workspace and
# writes ONLY under /workspace/results/Top150. Its inputs are read STRICTLY via S3
# GETs into container-local /scratch (the prefetch block in pod_bootstrap_predict.sh),
# never from the mount. Every path handed to the pod is asserted under that prefix
# below, the code bundle goes up through res_s3 (which cannot write outside it), and
# the bootstrap re-checks the same paths before it runs anything.
. "$(dirname "$0")/_common.sh"
REPO_ROOT="$ROOT"

# MongoDB settings for the pod-side publish (predict) come from the repo-root
# .env — the same file the laptop-side publisher and the backend read. Parsed
# line by line, never sourced: a URI holding Atlas's literal <db_password>
# would otherwise be read by the shell as two redirections. Shell values win.
load_env_file() {
  local line k v
  [ -f "$1" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in *=*) ;; *) continue ;; esac
    k="${line%%=*}"; v="${line#*=}"
    k="${k#export }"; k="${k%"${k##*[![:space:]]}"}"
    v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
    case "$v" in
      \"*\") v="${v#\"}"; v="${v%\"}" ;;
      \'*\') v="${v#\'}"; v="${v%\'}" ;;
    esac
    [ -n "${!k:-}" ] || export "$k=$v"
  done < "$1"
}
load_env_file "$ROOT/.env"
# JSON string literal (quotes included) — for values that may carry odd characters.
jstr() { python3 -c 'import json, sys; print(json.dumps(sys.argv[1]))' "$1"; }

JOB="${1:-stage1}"
case "$JOB" in test|market|stage1|stage2|stage3|predict|exp) ;; *)
  echo "unknown job '$JOB' (test|market|stage1|stage2|stage3|predict|exp)" >&2; exit 2 ;; esac
: "${RUNPOD_API_KEY:?set in runpod/.env}"

DC="${RUNPOD_DATACENTER:-EU-RO-1}"
CPU_IMAGE="${RUNPOD_IMAGE:-python:3.11-slim}"
GPU_IMAGE="${RUNPOD_GPU_IMAGE:-runpod/pytorch:2.4.0-py3.11-cuda12.4.1-devel-ubuntu22.04}"
# RunPod REST API. v1 (rest.runpod.io/v1) was retired 2026-11-15 and its hostname stopped
# resolving, so every create and pod listing failed "Could not resolve host". v2 is the same
# Bearer key on a different host, with a different create body (see build_payload below).
RUNPOD_API="https://api.runpod.io/v2"
# v1 took a list of CPU flavors / GPU types and rented whichever was free; v2's `cpu.id` and
# `gpu.id` name ONE, so the create loop below walks these lists itself. Both env overrides may
# still be the old JSON-array form (["cpu3c","cpu5c"]); they are reduced to '|'-separated lists.
FLAVORS="${RUNPOD_CPU_FLAVORS:-cpu3c|cpu3g|cpu3m|cpu5c|cpu5g|cpu5m}"
GPU_TYPES="${RUNPOD_GPU_TYPES:-NVIDIA GeForce RTX 4090|NVIDIA RTX A5000|NVIDIA A40}"
to_list() { printf '%s' "$1" | python3 -c '
import json, re, sys
s = sys.stdin.read().strip()
try:
    v = json.loads(s)
    items = v if isinstance(v, list) else [v]
except Exception:
    items = re.split(r"[|,]", s) if ("|" in s or "," in s) else s.split()
print("|".join(str(x).strip() for x in items if str(x).strip()))'; }
FLAVORS="$(to_list "$FLAVORS")"
GPU_TYPES="$(to_list "$GPU_TYPES")"
VCPU="${RUNPOD_VCPU:-8}"        # stage1/market hold multi-GB panels: 8 vCPU -> 16 GB
# Container disk is host-local scratch; all data lives on the network volume, so this only
# holds the image + pip deps (~2 GB). It is a real placement constraint: EU-RO-1 refused
# 20 GB at every vCPU count on 2026-08-27 while 10 GB placed instantly. (The GPU path keeps
# 40 GB — the PyTorch image alone is ~20 GB.)
CPU_DISK="${RUNPOD_CONTAINER_DISK_GB:-10}"
# GPU FALLBACK for the CPU jobs (test/market/stage1/stage3/predict). EU-RO-1 CPU capacity
# disappears for hours and the volume pins us to that datacenter, so a CPU-only launcher can
# miss the open. GPU hosts are a separate pool, usually free when CPU is not, and carry far
# more RAM (A4500: 12 vCPU / 62 GB for ~$0.25/hr vs 8 vCPU / 16 GB on CPU). These jobs are
# pandas/LightGBM and never touch CUDA — the GPU is bought purely for the host slot, and it
# runs the CPU image + CPU pip set, not the PyTorch image. GPU_FALLBACK=0 disables.
GPU_FALLBACK="${GPU_FALLBACK:-1}"
GPU_FALLBACK_TYPES="${RUNPOD_GPU_FALLBACK_TYPES:-NVIDIA RTX A4500|NVIDIA RTX 4000 Ada Generation|NVIDIA GeForce RTX 3090|NVIDIA RTX A6000|NVIDIA GeForce RTX 4090|NVIDIA A40}"
# pymongo+dnspython+certifi: the pod-side publish (tools/pod_publish.sh) after predict
PIP_CPU="pandas pyarrow numpy PyYAML scipy lightgbm scikit-learn optuna pytest pymongo dnspython certifi"
PIP_GPU="pandas pyarrow numpy PyYAML scipy lightgbm scikit-learn optuna pytest transformers==4.44.2 sentencepiece"

# Pods are named top150-predict-<job>. Until 2026-09-17 they were
# investopediaclaude-predict-<job> — the SAME name the InvestOpediaClaude repo
# gives its own pods on the same account and volume — so this check SKIPped on
# the sibling's pods and killpod.sh deleted them. Exact match on the parsed name.
POD_NAME="top150-predict-${JOB}"
RUNNING=$(curl -sS --max-time 30 "$RUNPOD_API/pods" \
  -H "Authorization: Bearer ${RUNPOD_API_KEY}" 2>/dev/null) || RUNNING=""
if printf '%s' "$RUNNING" | POD_NAME="$POD_NAME" python3 -c '
import json, os, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
pods = d if isinstance(d, list) else d.get("pods", d.get("data", []))
sys.exit(0 if any(p.get("name") == os.environ["POD_NAME"] for p in pods) else 1)
'; then
  echo "SKIP: pod ${POD_NAME} already running"; exit 0
fi

# Every path the pod receives. All of them — outputs AND the score dirs it reads
# back — live under VOL_RESULTS; the volume root is the download system's.
OUT_DIR="${OUT_DIR:-$VOL_RESULTS/derived/${JOB}}"
SCORES_DIR="${SCORES_DIR:-$VOL_RESULTS/derived/stage2}"
SCORES_DIR_ALT="${SCORES_DIR_ALT:-$VOL_RESULTS/derived/stage1}"
LEDGER_PATH="${LEDGER_PATH:-$VOL_RESULTS/ledger/trials.parquet}"
MODEL_DIR="${MODEL_DIR:-$VOL_RESULTS/models}"
MARKET_DIR="${MARKET_DIR:-$VOL_RESULTS/m1x150}"
for _k in OUT_DIR SCORES_DIR SCORES_DIR_ALT LEDGER_PATH MODEL_DIR MARKET_DIR; do
  _p="${!_k}"
  case "/$_p/" in *"/../"*|*"/./"*)
    echo "REFUSING: $_k=$_p has a '.' or '..' segment" >&2; exit 2 ;; esac
  case "$_p" in "$VOL_RESULTS"/?*) ;; *)
    echo "REFUSING: $_k=$_p is outside $VOL_RESULTS — the pod may only write under results/Top150" >&2
    exit 2 ;; esac
done
unset _k _p

echo "Bundling prediction stack ..."
TMP_TGZ="$(mktemp "${TMPDIR:-/tmp}/predict-bundle.XXXXXX").tgz"   # explicit X's: GNU mktemp needs them
( cd "$REPO_ROOT" && tar czf "$TMP_TGZ" \
    --exclude='__pycache__' --exclude='.pytest_cache' \
    src configs tests tools requirements.txt )

ENV_COMMON=$(cat <<JSON
    "JOB": "${JOB}",
    "USE_MARKET": "${USE_MARKET:-1}",
    "KEEP_POD": "${KEEP_POD:-}",
    "RUNPOD_TERMINATE_KEY": "${RUNPOD_API_KEY}",
    "OUT_DIR": "${OUT_DIR}",
    "SCORES_DIR": "${SCORES_DIR}",
    "NO_CPCV": "${NO_CPCV:-}",
    "LEDGER_PATH": "${LEDGER_PATH}",
    "MODEL_DIR": "${MODEL_DIR}",
    "REFIT": "${REFIT:-auto}",
    "SCORES_DIR_ALT": "${SCORES_DIR_ALT}",
    "VARIANTS_B64": "${VARIANTS_B64:-}",
    "SYSTEM_CONFIG": "${SYSTEM_CONFIG:-}"
JSON
)
# The pod ALWAYS pulls its inputs via read-only S3 GETs into /scratch, never from
# the mount — so no job process opens a file under /workspace/data or /workspace/m1.
ENV_COMMON="${ENV_COMMON},
    \"SRC_VOLUME_ID\": \"${SRC_VOLUME_ID}\",
    \"AWS_ACCESS_KEY_ID\": \"${AWS_ACCESS_KEY_ID}\",
    \"AWS_SECRET_ACCESS_KEY\": \"${AWS_SECRET_ACCESS_KEY}\",
    \"RUNPOD_S3_ENDPOINT\": \"${RUNPOD_S3_ENDPOINT}\",
    \"RUNPOD_S3_REGION\": \"${RUNPOD_S3_REGION}\",
    \"MARKET_DIR\": \"${MARKET_DIR}\",
    \"UNIVERSE_SIZE\": \"${UNIVERSE_SIZE:-151}\""
# Pod-side publish: the predict pod (daily book) and the stage3 pod (quarterly
# research refresh) get the MongoDB credentials from .env at the repo root and
# publish the bundle themselves; nothing comes down to a laptop.
# PUBLISH_MONGO=0 launches without them (the laptop mirror still works).
if { [ "$JOB" = "predict" ] || [ "$JOB" = "stage3" ]; } && [ "${PUBLISH_MONGO:-1}" = "1" ]; then
  : "${MONGO_URI:?set MONGO_URI in .env at the repo root for the pod-side publish, or PUBLISH_MONGO=0}"
  ENV_COMMON="${ENV_COMMON},
    \"PUBLISH_MONGO\": \"1\",
    \"MONGO_URI\": $(jstr "$MONGO_URI"),
    \"DB_PASSWORD\": $(jstr "${DB_PASSWORD:-}"),
    \"MONGO_DB\": $(jstr "${MONGO_DB:-Top150}"),
    \"BUNDLE\": $(jstr "${BUNDLE:-top150}")"
else
  ENV_COMMON="${ENV_COMMON},
    \"PUBLISH_MONGO\": \"0\""
fi

# Last line of defence before the payload names a volume to mount: the one data
# volume, and never a retired one.
if [ "$RUNPOD_VOLUME_ID" != "$SRC_VOLUME_ID" ]; then
  echo "REFUSING: pod would mount $RUNPOD_VOLUME_ID, not the data volume $SRC_VOLUME_ID" >&2
  exit 2
fi
for _v in $RETIRED_VOLUMES; do
  if [ "$RUNPOD_VOLUME_ID" = "$_v" ]; then echo "REFUSING: $_v is a retired volume" >&2; exit 2; fi
done
BOOTSTRAP_ON_POD="$VOL_RESULTS/code/predict/bootstrap.sh"

# REST v2 create body: exactly one of `cpu`/`gpu`; the volume goes in mounts.network; v1's
# dockerStartCmd is `cmd` (neither image's ENTRYPOINT matters: it is the whole command).
# v2 rejects unknown fields with 422, so nothing v1-only may ride along here.
# stage2 runs the PyTorch image on a GPU; every other job runs the CPU image + CPU pip set,
# on a CPU flavor or — the capacity fallback — on a GPU host bought purely for the slot.
build_payload() {   # $1: "cpu" or "gpu"  $2: CPU flavor id or GPU type id
  local COMPUTE IMAGE DISK PIP
  if [ "$1" = "cpu" ]; then
    COMPUTE="\"cpu\": {\"id\": \"$2\", \"vcpuCount\": ${VCPU}}"
  else
    COMPUTE="\"gpu\": {\"id\": \"$2\", \"count\": 1}"
  fi
  if [ "$JOB" = "stage2" ]; then
    IMAGE="$GPU_IMAGE"; DISK="${RUNPOD_CONTAINER_DISK_GB:-40}"; PIP="$PIP_GPU"
  else
    IMAGE="$CPU_IMAGE"; DISK="$CPU_DISK"; PIP="$PIP_CPU"
  fi
  cat <<JSON
{
  "name": "${POD_NAME}",
  ${COMPUTE},
  "cloud": "SECURE",
  "image": "${IMAGE}",
  "mounts": {"network": [{"volumeId": "${RUNPOD_VOLUME_ID}", "path": "/workspace"}]},
  "disk": ${DISK},
  "dataCenterIds": ["${DC}"],
  "cmd": ["bash", "${BOOTSTRAP_ON_POD}"],
  "env": { "PIP_PACKAGES": "${PIP}", ${ENV_COMMON} }
}
JSON
}
if [ "$JOB" = "stage2" ]; then
  PAYLOAD=$(build_payload gpu "${GPU_TYPES%%|*}")
else
  PAYLOAD=$(build_payload cpu "${FLAVORS%%|*}")
fi

# The payload must be valid JSON — a stray quote in a secret would otherwise
# surface as an opaque HTTP 400 from RunPod. DRY_RUN stops here, showing the
# pod's env with secrets redacted.
if ! printf '%s' "$PAYLOAD" | python3 -c '
import json, sys
p = json.load(sys.stdin)
if len(sys.argv) > 1:
    env = p["env"]
    for k in list(env):
        if any(s in k for s in ("KEY", "SECRET", "PASSWORD", "URI")) and env[k]:
            env[k] = "<redacted>"
    print(json.dumps(p, indent=2))
' ${DRY_RUN:+show}; then
  echo "pod payload is not valid JSON — check the env values (quotes?)" >&2
  exit 2
fi
if [ -n "${DRY_RUN:-}" ]; then
  echo "DRY_RUN: payload valid; would upload $(du -h "$TMP_TGZ" | cut -f1) bundle + bootstrap and launch the $JOB pod"
  rm -f "$TMP_TGZ"
  exit 0
fi
res_s3 cp "$TMP_TGZ" code/predict/bundle.tgz --only-show-errors
res_s3 cp "$REPO_ROOT/scripts/pod_bootstrap_predict.sh" code/predict/bootstrap.sh --only-show-errors
rm -f "$TMP_TGZ"

echo "Creating ${JOB} pod in ${DC} ..."
# v2 status codes (POST /v2/pods): 201 placed; 400 = this combination could not be placed
# (try the next candidate); 422 = the body breaks the contract (never retry); 401/403/409 =
# key, permission or account-limit problems that no other flavor or GPU will fix; 000 = the
# request never reached RunPod (DNS/network).
post_create() {   # $1: "cpu"|"gpu"  $2: flavor id or GPU type id
  PAYLOAD=$(build_payload "$1" "$2")
  RESP=$(curl -sS -w $'\n%{http_code}' -X POST "$RUNPOD_API/pods" \
    -H "Authorization: Bearer ${RUNPOD_API_KEY}" -H 'Content-Type: application/json' \
    -d "$PAYLOAD") || true
  CODE=$(printf '%s' "$RESP" | tail -n1); BODY=$(printf '%s' "$RESP" | sed '$d')
  [ -n "$CODE" ] || CODE="000"
  [ "$CODE" = "201" ] || [ "$CODE" = "200" ]
}
try_list() {   # $1: "cpu"|"gpu"  $2: '|'-separated candidates. Stops on anything but a 400.
  local OLDIFS="$IFS" C
  IFS='|'
  for C in $2; do
    IFS="$OLDIFS"; [ -n "$C" ] || { IFS='|'; continue; }
    if post_create "$1" "$C"; then PLACED_ON="$(printf '%s' "$1" | tr a-z A-Z) $C"; IFS="$OLDIFS"; return 0; fi
    [ "$CODE" = "400" ] || { IFS="$OLDIFS"; return 1; }
    echo "  $C: not placeable in ${DC} (HTTP 400)" >&2
    IFS='|'
  done
  IFS="$OLDIFS"; return 1
}
PLACED_ON=""
if [ "$JOB" = "stage2" ]; then
  try_list gpu "$GPU_TYPES" || true
else
  try_list cpu "$FLAVORS" || true
  [ -n "$PLACED_ON" ] && PLACED_ON="$PLACED_ON ${VCPU}vCPU"
  # stage2 genuinely wants its GPU image, so the fallback applies only to the CPU jobs.
  # Only a capacity refusal justifies it — a bad payload or key must still fail loudly.
  if [ -z "$PLACED_ON" ] && [ "$GPU_FALLBACK" = "1" ] && [ "$CODE" = "400" ]; then
    echo "  no CPU capacity in ${DC} — falling back to the cheapest available GPU" >&2
    try_list gpu "$GPU_FALLBACK_TYPES" || true
  fi
fi
if [ -z "$PLACED_ON" ]; then
  echo "pod create failed (HTTP $CODE):" >&2; echo "$BODY" >&2
  case "$CODE" in
    000) echo "Never reached $RUNPOD_API (DNS/network) — nothing was tried on RunPod's side." >&2 ;;
    422) echo "RunPod rejected the request body (contract violation; see 'errors' above)." >&2 ;;
    400) [ "$GPU_FALLBACK" = "1" ] && echo "No CPU flavor or fallback GPU was free in ${DC}." >&2 ;;
  esac
  exit 1
fi
# Parse the TOP-LEVEL pod id. The old one-line sed was greedy (`.*"id"` matches the LAST
# "id" in the body), so a response carrying a nested networkVolume.id returned the VOLUME id
# instead of the pod id — observed 2026-08-27, when this printed 8qik4zxpxq for pod
# yqpva5puop0bwf. Anything downstream (watchdog, kill-and-retry) then targets a pod that does
# not exist and can duplicate a healthy running job.
POD_ID=$(printf '%s' "$BODY" | jq -r '.id // empty' 2>/dev/null)
[ -n "$POD_ID" ] || POD_ID=$(printf '%s' "$BODY" | \
  python3 -c 'import json,sys; print(json.load(sys.stdin).get("id",""))' 2>/dev/null)
if [ -z "$POD_ID" ]; then
  echo "could not parse pod id from create response:" >&2; echo "$BODY" >&2; exit 1
fi
printf '%s\tpredict-%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$JOB" "$POD_ID" \
  >> "$ROOT/runpod/launched-pods.log"
echo "launched predict-${JOB} pod: ${POD_ID}  [${PLACED_ON}]"
echo "log:     .claude/skills/top150-pipeline/scripts/podlog150 predict-${JOB}-${POD_ID}"
echo "outputs: $RESULTS/${OUT_DIR#"$VOL_RESULTS"/}/"
