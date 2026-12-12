#!/bin/bash
# Runs as root on the agent VM. Args: COLLECTION_URL USER POOL AGENT_NAME VERSION [FALLBACK]
# Password comes in env ADO_PASSWORD (or a PAT in ADO_PAT). Installs and registers the
# Azure Pipelines agent as a systemd service running as user 'azdo'.
set -euo pipefail
URL=$1; USERNAME=$2; POOL=$3; NAME=$4; VER=${5:-}; FALLBACK=${6:-4.260.0}
D=/opt/azagent
if [ -z "$VER" ]; then
  VER=$(curl -fsSL https://api.github.com/repos/microsoft/azure-pipelines-agent/releases/latest | jq -r .tag_name | sed 's/^v//') || true
  [[ "$VER" =~ ^4\. ]] || VER=$FALLBACK
fi
if [ ! -x "$D/config.sh" ] || [ "$(cat $D/.ado-lab-version 2>/dev/null)" != "$VER" ]; then
  [ -f "$D/svc.sh" ] && (cd $D && ./svc.sh stop >/dev/null 2>&1; ./svc.sh uninstall >/dev/null 2>&1) || true
  rm -rf "$D"; mkdir -p "$D"
  curl -fsSL "https://download.agent.dev.azure.com/agent/$VER/vsts-agent-linux-x64-$VER.tar.gz" | tar xz -C "$D"
  echo "$VER" > "$D/.ado-lab-version"
  "$D/bin/installdependencies.sh" >/dev/null
  chown -R azdo: "$D"
fi
cd "$D"
if [ ! -f .agent ]; then
  if [ -n "${ADO_PAT:-}" ]; then AUTH=(--auth pat --token "$ADO_PAT")
  else AUTH=(--auth alt --userName "$USERNAME" --password "$ADO_PASSWORD"); fi
  SSL=(); [[ "$URL" == https:* ]] && SSL=(--sslskipcertvalidation)   # lab: self-signed cert on ado-server
  sudo -u azdo ./config.sh --unattended --url "$URL" "${AUTH[@]}" "${SSL[@]}" --pool "$POOL" \
    --agent "$NAME" --replace --acceptTeeEula --work _work
  ./svc.sh install azdo >/dev/null
fi
./svc.sh start >/dev/null 2>&1 || true
./svc.sh status | grep -E 'Active:' || true
echo "agent $NAME v$VER registered in pool $POOL"
