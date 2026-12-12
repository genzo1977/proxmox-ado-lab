#!/bin/bash
# Runs on the agent VM. Creates the demo project, pushes the sample repo, creates the
# Kubernetes service connection, authorises it and the agent queue, creates the YAML
# pipeline and (unless NO_RUN=1) runs it and waits for the result. Idempotent.
# Env: ADO_URL ADO_USER ADO_PASSWORD PROJECT SC_NAME KCFG K8S_URL REG NS NODEPORT POOL SRC
set -euo pipefail
: "${ADO_URL:?}" "${ADO_USER:?}" "${ADO_PASSWORD:?}" "${PROJECT:?}" "${SC_NAME:?}" "${KCFG:?}" "${K8S_URL:?}" "${REG:?}" "${NS:?}" "${NODEPORT:?}" "${POOL:?}" "${SRC:?}"
AUTH=(-k --anyauth -u "$ADO_USER:$ADO_PASSWORD")   # lab: self-signed cert on ado-server
api() { # METHOD path [json]  -> body on stdout; on non-2xx prints status + body to stderr
  local m=$1 p=$2 d=${3:-} out code
  out=$(mktemp)
  if [ -n "$d" ]; then
    code=$(curl -sS "${AUTH[@]}" -X "$m" -H 'Content-Type: application/json' --data-binary "$d" -o "$out" -w '%{http_code}' "$ADO_URL/$p") || code=000
  else
    code=$(curl -sS "${AUTH[@]}" -X "$m" -o "$out" -w '%{http_code}' "$ADO_URL/$p") || code=000
  fi
  if [[ "$code" != 2* ]]; then
    echo "[bootstrap] $m $p -> HTTP $code: $(head -c 800 "$out")" >&2; rm -f "$out"; return 1
  fi
  cat "$out"; rm -f "$out"
}
say() { echo "[bootstrap] $*"; }

# --- project -------------------------------------------------------------------------
PID=$(api GET "_apis/projects/$PROJECT?api-version=6.0" 2>/dev/null | jq -r .id) || PID=""
if [ -z "$PID" ] || [ "$PID" = null ]; then
  say "creating project $PROJECT"
  TPL=$(api GET "_apis/process/processes?api-version=6.0" | jq -r '.value[] | select(.name=="Agile") | .id')
  OP=$(api POST "_apis/projects?api-version=6.0" "$(jq -n --arg n "$PROJECT" --arg t "$TPL" \
       '{name:$n, description:"ado-lab demo: build a container, deploy to Kubernetes", visibility:"private",
         capabilities:{versioncontrol:{sourceControlType:"Git"}, processTemplate:{templateTypeId:$t}}}')" | jq -r .id)
  for i in $(seq 120); do
    st=$(api GET "_apis/operations/$OP?api-version=6.0" | jq -r .status)
    [ "$st" = succeeded ] && break
    [ "$st" = failed ] && { echo "project creation failed" >&2; exit 1; }
    sleep 5
  done
  PID=$(api GET "_apis/projects/$PROJECT?api-version=6.0" | jq -r .id)
fi
say "project id $PID"

# --- repo: push the sample app ---------------------------------------------------------
REPO=$(api GET "$PROJECT/_apis/git/repositories/$PROJECT?api-version=6.0")
RID=$(echo "$REPO" | jq -r .id)
HEADS=$(api GET "$PROJECT/_apis/git/repositories/$RID/refs?filter=heads/main&api-version=6.0" | jq '.count')
if [ "$HEADS" = 0 ]; then
  say "pushing sample app to $PROJECT repo"
  W=$(mktemp -d); cp -r "$SRC"/. "$W"/
  sed -i "s#__REGISTRY__#$REG#g; s#__NODEPORT__#$NODEPORT#g; s#__POOL__#$POOL#g; s#__SC__#$SC_NAME#g; s#__NS__#$NS#g" \
    "$W/azure-pipelines.yml" "$W"/k8s/*.yaml
  cd "$W"
  git init -q -b main && git add -A
  git -c user.name="ado-lab" -c user.email="ado-lab@lab.local" commit -qm "Sample app: build image, deploy to Kubernetes"
  U=$(python3 -c 'import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1],safe=""))' "$ADO_USER")
  P=$(python3 -c 'import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1],safe=""))' "$ADO_PASSWORD")
  REMOTE=$(echo "$ADO_URL/$PROJECT/_git/$PROJECT" | sed "s#://#://$U:$P@#")
  git -c credential.helper= -c http.sslVerify=false push -q "$REMOTE" main
  cd /; rm -rf "$W"
fi

# --- service connection (kubeconfig) -------------------------------------------------
SCID=$(api GET "$PROJECT/_apis/serviceendpoint/endpoints?endpointNames=$SC_NAME&api-version=6.0-preview.4" | jq -r '.value[0].id // empty')
if [ -z "$SCID" ]; then
  say "creating service connection $SC_NAME"
  CTX=$(awk '/^current-context:/{print $2}' "$KCFG")
  BODY=$(jq -n --arg n "$SC_NAME" --arg u "$K8S_URL" --rawfile k "$KCFG" --arg c "$CTX" --arg pid "$PID" --arg pn "$PROJECT" '{
    name:$n, type:"kubernetes", url:$u, isShared:false, isReady:true,
    authorization:{scheme:"Kubernetes", parameters:{kubeconfig:$k, clusterContext:$c}},
    data:{authorizationType:"Kubeconfig", acceptUntrustedCerts:"true"},
    serviceEndpointProjectReferences:[{projectReference:{id:$pid, name:$pn}, name:$n}] }')
  SCID=$(api POST "_apis/serviceendpoint/endpoints?api-version=6.0-preview.4" "$BODY" | jq -r .id)
fi
api PATCH "$PROJECT/_apis/pipelines/pipelinePermissions/endpoint/$SCID?api-version=6.1-preview.1" '{"allPipelines":{"authorized":true}}' >/dev/null || say "WARN: could not pre-authorise the service connection (approve it on the first run)"

QID=$(api GET "$PROJECT/_apis/distributedtask/queues?queueName=$POOL&api-version=6.0-preview.1" | jq -r '.value[0].id // empty')
[ -n "$QID" ] && api PATCH "$PROJECT/_apis/pipelines/pipelinePermissions/queue/$QID?api-version=6.1-preview.1" '{"allPipelines":{"authorized":true}}' >/dev/null || true

# --- pipeline (classic build-definitions API pointing at the YAML file; works on every ADO Server) ---
QID=${QID:-$(api GET "$PROJECT/_apis/distributedtask/queues?queueName=$POOL&api-version=6.0-preview.1" | jq -r '.value[0].id // empty')}
[ -n "$QID" ] || { echo "agent queue $POOL not found in $PROJECT" >&2; exit 1; }
DID=$(api GET "$PROJECT/_apis/build/definitions?name=$PROJECT&api-version=6.0" | jq -r '.value[0].id // empty')
if [ -z "$DID" ]; then
  say "creating pipeline $PROJECT"
  RURL=$(echo "$REPO" | jq -r .remoteUrl)
  BODY=$(jq -n --arg n "$PROJECT" --argjson q "$QID" --arg r "$RID" --arg rn "$PROJECT" --arg ru "$RURL" '{
    name:$n, path:"\\", type:"build", quality:"definition",
    queue:{id:$q},
    process:{type:2, yamlFilename:"/azure-pipelines.yml"},
    repository:{id:$r, name:$rn, type:"TfsGit", url:$ru, defaultBranch:"refs/heads/main", clean:"false", checkoutSubmodules:false},
    triggers:[{settingsSourceType:2, triggerType:"continuousIntegration", branchFilters:[], pathFilters:[], batchChanges:false, maxConcurrentBuildsPerBranch:1}]
  }')
  DID=$(api POST "$PROJECT/_apis/build/definitions?api-version=6.0" "$BODY" | jq -r .id)
fi
say "pipeline id $DID"
[ "${NO_RUN:-0}" = 1 ] && exit 0

# --- run and wait ---------------------------------------------------------------------
BID=$(api POST "$PROJECT/_apis/build/builds?api-version=6.0" "$(jq -n --argjson d "$DID" '{definition:{id:$d}, sourceBranch:"refs/heads/main"}')" | jq -r .id)
say "run $BID queued: $ADO_URL/$PROJECT/_build/results?buildId=$BID"
st=""; res=""
for i in $(seq 180); do
  B=$(api GET "$PROJECT/_apis/build/builds/$BID?api-version=6.0") || { sleep 10; continue; }
  st=$(echo "$B" | jq -r .status); res=$(echo "$B" | jq -r '.result // empty')
  [ "$st" = completed ] && break
  [ $((i % 6)) = 0 ] && say "  still $st ..."
  sleep 10
done
say "run $BID: status=$st result=${res:-n/a}"
if [ "${res:-}" != succeeded ]; then
  api GET "$PROJECT/_apis/build/builds/$BID/timeline?api-version=6.0" 2>/dev/null \
    | jq -r '.records[]? | select(.result=="failed") | "  failed: \(.type) \(.name)" , (.issues[]? | "    \(.type): \(.message)")' || true
  exit 1
fi
