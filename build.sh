#!/bin/bash
# ado-lab: Azure DevOps Server + build agent + Kubernetes target on Proxmox.
# Runs next to cka-lab without touching it (own IDs, IPs, template, state).
#   ./build.sh            all stages in order
#   ./build.sh <stage>... one or more stages in the order given; every stage is safe to re-run
set -euo pipefail
KIT_DIR=$(cd "$(dirname "$0")" && pwd)
. "$KIT_DIR/lib/common.sh"

STAGES=(preflight media template linux k8s agentvm windows agent pipeline snapshot status)
REG="$AGENT_IP:$REGISTRY_PORT"

usage() {
  cat <<U
Usage: $0 [stage ...]
Stages: ${STAGES[*]} destroy
  preflight  checks storage, IDs, IPs, RAM; creates the SSH key and passwords
  media      downloads Windows Server 2025 eval ISO, VirtIO ISO, Azure DevOps Server,
             SQL Express bootstrapper and the Ubuntu cloud image (skips what exists)
  template   Ubuntu 24.04 cloud-init template $TEMPLATE_ID
  linux      clones $AGENT_NAME, $CP_NAME, $WK_NAME and waits for cloud-init
  k8s        kubeadm v$K8S_MINOR cluster on $CP_NAME + $WK_NAME, flannel, deployer account
  agentvm    Docker, registry ($REG), kubectl on $AGENT_NAME
  windows    creates $ADO_NAME and waits for the unattended Windows/SQL/Azure DevOps install
  agent      installs and registers the Azure Pipelines agent on $AGENT_NAME
  pipeline   demo project, repo, k8s service connection, YAML pipeline, first run
  snapshot   'clean' snapshot of all four VMs
  status     VMs, URLs and credentials
  destroy    same as ./teardown.sh
U
}

# ---------------------------------------------------------------- preflight
st_preflight() {
  hdr preflight
  [ "$(id -u)" = 0 ] || die "run as root on the Proxmox host"
  command -v qm >/dev/null || die "qm not found: run this on the Proxmox host"
  for s in "$DISK_STORAGE" "$ISO_STORAGE"; do
    pvesm status | awk 'NR>1{print $1, $3}' | grep -q "^$s active" || die "storage '$s' not active"
  done
  mkdir -p "$ISO_DIR" "$IMPORT_DIR"
  command -v genisoimage >/dev/null || { log "installing genisoimage"; apt-get install -y -qq genisoimage >/dev/null; }
  net_defaults; log "gateway $GATEWAY, DNS $DNS"
  for v in $(lab_vms) "$TEMPLATE_ID:$TEMPLATE_NAME"; do guard_vm "${v%%:*}" "${v#*:}"; done
  for v in $(lab_vms); do
    id=${v%%:*}
    case $id in $ADO_ID) ip=$ADO_IP;; $AGENT_ID) ip=$AGENT_IP;; $CP_ID) ip=$CP_IP;; $WK_ID) ip=$WK_IP;; esac
    if ! vm_exists "$id" && ping -c1 -W1 "$ip" >/dev/null 2>&1; then die "$ip answers ping but VM $id does not exist yet: IP in use?"; fi
  done
  local need=$(( (ADO_MEM + AGENT_MEM + CP_MEM + WK_MEM) / 1024 ))
  local avail=$(( $(awk '/MemAvailable/{print $2}' /proc/meminfo) / 1024 / 1024 ))
  local running=0
  for v in $(lab_vms); do vm_running "${v%%:*}" && running=1; done
  if [ $running = 0 ] && [ "$avail" -lt $((need + 4)) ]; then
    warn "lab needs ~${need} GiB, host has ${avail} GiB available"
  else log "RAM: lab needs ~${need} GiB, ${avail} GiB available"; fi
  mkdir -p "$STATE"; chmod 700 "$STATE"
  [ -f "$SSH_KEY" ] || ssh-keygen -q -t ed25519 -N '' -C ado-lab -f "$SSH_KEY"
  ensure_pw win-admin-password >/dev/null
  log "preflight OK"
}

# ---------------------------------------------------------------- media
fetch_iso() { # url file label
  local url=$1 f="$ISO_DIR/$2" label=$3
  if is_iso "$f"; then log "$label present: $f"; return 0; fi
  log "downloading $label"
  if download "$url" "$f" && is_iso "$f"; then log "$label OK ($(du -h "$f" | cut -f1))"; return 0; fi
  rm -f "$f" "$f.part"; return 1
}
fetch_exe() { # url dest label
  local url=$1 f=$2 label=$3
  if is_pe "$f"; then log "$label present"; return 0; fi
  log "downloading $label"
  if download "$url" "$f" && is_pe "$f"; then log "$label OK ($(du -h "$f" | cut -f1))"; return 0; fi
  rm -f "$f" "$f.part"; return 1
}
st_media() {
  hdr media
  local M="$STATE/media"; mkdir -p "$M"
  if vm_exists "$ADO_ID"; then
    log "$ADO_NAME ($ADO_ID) already exists: Windows-side media not needed"
    st_media_ubuntu; return
  fi
  fetch_iso "$WIN_ISO_URL" "$WIN_ISO_FILE" "Windows Server 2025 evaluation ISO (~6 GB)" || die "Windows ISO download failed.
  Download it by hand (free, needs the short registration form):
    https://www.microsoft.com/evalcenter/evaluate-windows-server-2025  ->  ISO, English (United States)
  then copy it to the host as  $ISO_DIR/$WIN_ISO_FILE  and re-run: ./build.sh media"
  fetch_iso "$VIRTIO_ISO_URL" "$VIRTIO_ISO_FILE" "VirtIO drivers ISO" || die "VirtIO ISO download failed; get virtio-win.iso and save it as $ISO_DIR/$VIRTIO_ISO_FILE"
  fetch_exe "$ADO_INSTALLER_URL" "$M/ados.exe" "Azure DevOps Server installer" || die "Azure DevOps Server download failed; download the EXE from
    https://learn.microsoft.com/azure/devops/server/download/azuredevopsserver  and save it as $M/ados.exe"
  if [ -n "$ADO_PATCH_URL" ]; then
    fetch_exe "$ADO_PATCH_URL" "$M/ados-patch.exe" "Azure DevOps Server patch" || warn "patch not downloaded (link is not a direct EXE); skipping it. Apply it later from Windows Update / the release notes."
  fi
  fetch_exe "$SQL_ADV_URL" "$M/SQLEXPRADV_x64_ENU.exe" "SQL Server 2022 Express Advanced (~800 MB)" \
    || warn "SQL Express Advanced not downloaded on the host; Windows will try itself"
  fetch_exe "$SQL_SSEI_URL" "$M/sql-ssei.exe" "SQL Server 2022 Express bootstrapper" || warn "SQL Express bootstrapper not downloaded"
  st_media_ubuntu
}
st_media_ubuntu() {
  vm_exists "$TEMPLATE_ID" && { log "template $TEMPLATE_ID exists: Ubuntu image not needed"; return; }
  if [ ! -s "$IMPORT_DIR/$UBUNTU_IMG_FILE" ]; then
    log "downloading Ubuntu 24.04 cloud image"; download "$UBUNTU_IMG_URL" "$IMPORT_DIR/$UBUNTU_IMG_FILE" || die "Ubuntu image download failed"
  else log "Ubuntu cloud image present"; fi
}

# ---------------------------------------------------------------- template
st_template() {
  hdr template
  guard_vm "$TEMPLATE_ID" "$TEMPLATE_NAME"
  if vm_exists "$TEMPLATE_ID"; then log "template $TEMPLATE_ID exists"; return; fi
  [ -s "$IMPORT_DIR/$UBUNTU_IMG_FILE" ] || st_media
  qm create "$TEMPLATE_ID" --name "$TEMPLATE_NAME" --ostype l26 --machine q35 --cpu host \
    --memory 2048 --cores 2 --net0 "virtio,bridge=$BRIDGE" --scsihw virtio-scsi-single \
    --scsi0 "$DISK_STORAGE:0,import-from=$IMPORT_DIR/$UBUNTU_IMG_FILE,discard=on,ssd=1,iothread=1" \
    --ide2 "$DISK_STORAGE:cloudinit" --boot order=scsi0 --serial0 socket --vga serial0 \
    --agent enabled=1 --tags "$TAG"
  qm template "$TEMPLATE_ID"
  log "template $TEMPLATE_ID ready"
}

# ---------------------------------------------------------------- linux VMs
mk_linux() { # id name ip cores mem disk order
  local id=$1 name=$2 ip=$3 cores=$4 mem=$5 disk=$6 order=$7
  guard_vm "$id" "$name"
  if ! vm_exists "$id"; then
    log "cloning $name ($id, $ip)"
    qm clone "$TEMPLATE_ID" "$id" --name "$name" --full 1 --storage "$DISK_STORAGE" >/dev/null
    qm set "$id" --cores "$cores" --memory "$mem" --balloon 0 \
      --ciuser "$LUSER" --sshkeys "$SSH_KEY.pub" --ipconfig0 "ip=$ip/$PREFIX,gw=$GATEWAY" \
      --nameserver "$DNS" --searchdomain "$SEARCH_DOMAIN" --ciupgrade 0 \
      --onboot 1 --startup "order=$order" --tags "$TAG" >/dev/null
    qm resize "$id" scsi0 "${disk}G" >/dev/null
  fi
  vm_running "$id" || qm start "$id"
}
st_linux() {
  hdr linux
  net_defaults
  vm_exists "$TEMPLATE_ID" || st_template
  mk_linux "$CP_ID"    "$CP_NAME"    "$CP_IP"    "$CP_CORES"    "$CP_MEM"    "$CP_DISK"    11
  mk_linux "$WK_ID"    "$WK_NAME"    "$WK_IP"    "$WK_CORES"    "$WK_MEM"    "$WK_DISK"    12
  mk_linux "$AGENT_ID" "$AGENT_NAME" "$AGENT_IP" "$AGENT_CORES" "$AGENT_MEM" "$AGENT_DISK" 14
  for ip in "$CP_IP" "$WK_IP" "$AGENT_IP"; do
    log "waiting for SSH + cloud-init on $ip"; wait_ssh "$ip" 900
    rsh "$ip" 'cloud-init status --wait >/dev/null 2>&1 || true'
  done
  log "Linux VMs up"
}

# ---------------------------------------------------------------- k8s
st_k8s() {
  hdr k8s
  for ip in "$CP_IP" "$WK_IP"; do
    log "node prep on $ip"
    rcp "$ip" "$KIT_DIR/linux/k8s-node.sh"
    rsudo "$ip" bash /tmp/k8s-node.sh "$K8S_MINOR" "$REG"
  done
  rcp "$CP_IP" "$KIT_DIR/linux/k8s-cp.sh" "$KIT_DIR/linux/k8s-deployer.sh"
  rsudo "$CP_IP" bash /tmp/k8s-cp.sh "$CP_IP" "$POD_CIDR"
  if ! rsudo "$CP_IP" kubectl --kubeconfig /etc/kubernetes/admin.conf get node "$WK_NAME" >/dev/null 2>&1; then
    log "joining $WK_NAME"
    rsudo "$CP_IP" cat /root/join.sh | rsudo "$WK_IP" bash -s
  fi
  log "waiting for nodes Ready"
  rsudo "$CP_IP" kubectl --kubeconfig /etc/kubernetes/admin.conf wait --for=condition=Ready node --all --timeout=300s
  rsudo "$CP_IP" bash /tmp/k8s-deployer.sh "$CP_IP" "$K8S_NAMESPACE" > "$STATE/kubeconfig-deployer"
  rsudo "$CP_IP" cat /etc/kubernetes/admin.conf > "$STATE/kubeconfig-admin"
  chmod 600 "$STATE"/kubeconfig-*
  log "cluster ready; kubeconfigs in $STATE"
}

# ---------------------------------------------------------------- agent VM base
st_agentvm() {
  hdr agentvm
  rcp "$AGENT_IP" "$KIT_DIR/linux/agentvm.sh"
  rsudo "$AGENT_IP" bash /tmp/agentvm.sh "$REG" "$ADO_IP" "$WIN_HOSTNAME" "$K8S_MINOR"
}

# ---------------------------------------------------------------- windows
win_status() { win_ps "$ADO_ID" 'Get-Content C:\lab\status.txt -ErrorAction SilentlyContinue' 2>/dev/null | tr -d '\r' | tail -1; }
st_windows() {
  hdr windows
  net_defaults
  local pw; pw=$(ensure_pw win-admin-password)
  local M="$STATE/media"
  guard_vm "$ADO_ID" "$ADO_NAME"
  if ! vm_exists "$ADO_ID"; then
    is_iso "$ISO_DIR/$WIN_ISO_FILE" && is_iso "$ISO_DIR/$VIRTIO_ISO_FILE" && is_pe "$M/ados.exe" || st_media
    log "building the unattend ISO"
    local U; U=$(mktemp -d); mkdir -p "$U/media"
    sed -e "s|@@PASSWORD@@|$pw|g" -e "s|@@HOSTNAME@@|$WIN_HOSTNAME|g" \
        -e "s|@@TZ@@|$WIN_TIMEZONE|g" -e "s|@@INDEX@@|$WIN_IMAGE_INDEX|g" \
        "$KIT_DIR/windows/autounattend.xml.tpl" > "$U/autounattend.xml"
    cp "$KIT_DIR/windows/setup.ps1" "$U/lab-setup.ps1"
    cat > "$U/lab.json" <<J
{ "ip": "$ADO_IP", "prefix": $PREFIX, "gw": "$GATEWAY", "dns": "$DNS", "password": "$pw",
  "collection": "$ADO_COLLECTION", "sqlMaxMemMb": $SQL_MAX_MEM_MB, "sqlAdvUrl": "$SQL_ADV_URL" }
J
    cp "$M/ados.exe" "$U/media/"
    for f in sql-ssei.exe SQLEXPRADV_x64_ENU.exe ados-patch.exe; do [ -f "$M/$f" ] && cp "$M/$f" "$U/media/"; done
    genisoimage -quiet -J -r -iso-level 3 -V ADOLAB -o "$ISO_DIR/ado-unattend.iso" "$U"
    rm -rf "$U"; chmod 600 "$ISO_DIR/ado-unattend.iso"
    log "creating $ADO_NAME ($ADO_ID)"
    qm create "$ADO_ID" --name "$ADO_NAME" --ostype win11 --machine q35 --bios seabios --cpu host \
      --sockets 1 --cores "$ADO_CORES" --memory "$ADO_MEM" --balloon 0 \
      --net0 "virtio,bridge=$BRIDGE" \
      --sata0 "$DISK_STORAGE:$ADO_DISK,discard=on,ssd=1" \
      --ide2 "$ISO_STORAGE:iso/$WIN_ISO_FILE,media=cdrom" \
      --ide0 "$ISO_STORAGE:iso/$VIRTIO_ISO_FILE,media=cdrom" \
      --sata1 "$ISO_STORAGE:iso/ado-unattend.iso,media=cdrom" \
      --boot 'order=sata0;ide2' --agent enabled=1 --vga std \
      --onboot 1 --startup order=13,up=120 --tags "$TAG" >/dev/null
  fi
  vm_running "$ADO_ID" || qm start "$ADO_ID"
  # Resume after a failure: push the kit's current setup.ps1 into the VM and reboot it;
  # setup.ps1 skips the stages already marked done.
  if win_status | grep -q ' FAILED:'; then
    log "previous run failed; updating C:\\lab\\setup.ps1 from the kit and rebooting $ADO_NAME"
    # Files copied from the unattend CD are read-only, so write next to it and swap.
    pvesh create "/nodes/$(hostname)/qemu/$ADO_ID/agent/file-write" --file 'C:\Windows\Temp\ado-lab-setup.ps1' \
      --content "$(cat "$KIT_DIR/windows/setup.ps1")" >/dev/null
    win_ps "$ADO_ID" 'Get-ChildItem C:\lab -Recurse -File | ForEach-Object { $_.IsReadOnly = $false }; Copy-Item -Force C:\Windows\Temp\ado-lab-setup.ps1 C:\lab\setup.ps1; Set-Content C:\lab\status.txt "$(Get-Date -Format s) resuming after update"; (Get-Item C:\lab\setup.ps1).Length' \
      || die "could not update C:\\lab\\setup.ps1 inside $ADO_NAME"
    echo
    qm reboot "$ADO_ID"
    sleep 30
  fi
  log "unattended install running: Windows, SQL Express, Azure DevOps Server (60-120 min on this pool)"
  log "watch it in the Proxmox console of VM $ADO_ID if you like; it logs on and works by itself"
  local start=$SECONDS beat=$SECONDS last="" s
  while :; do
    s=$(win_status || true)
    if [ -n "$s" ] && [ "$s" != "$last" ]; then log "  $ADO_NAME: ${s#* }"; last=$s; fi
    case "$s" in
      *" DONE") break;;
      *" FAILED:"*) win_ps "$ADO_ID" 'Get-Content C:\lab\setup.log -Tail 40' || true
                    case "$s" in *TfsConfig*) log "errors from the newest TfsConfig log:"
                      win_ps "$ADO_ID" "\$l = Get-ChildItem 'C:\ProgramData\Microsoft\Azure DevOps\Server Configuration\Logs' -Filter *.log | Sort-Object LastWriteTime | Select-Object -Last 1; \$l.FullName; Select-String -Path \$l.FullName -Pattern '\[E\]|Error|Exception|failed' | Select-Object -Last 40 | ForEach-Object { \$_.Line }" || true;;
                    esac
                    die "Windows setup failed. Fix the cause, then 'qm reboot $ADO_ID' (it resumes at logon) and re-run ./build.sh windows";;
    esac
    if [ -z "$last" ] && (( SECONDS - beat >= 300 )); then
      log "  $ADO_NAME: Windows Setup in progress ($(( (SECONDS-start)/60 )) min, no guest agent yet)"; beat=$SECONDS; fi
    (( SECONDS - start > WIN_TIMEOUT_MIN*60 )) && die "timed out after $WIN_TIMEOUT_MIN min; check the VM console and C:\\lab\\setup.log"
    sleep 15
  done
  # The install is done: remove the install media from the VM.
  qm set "$ADO_ID" --boot order=sata0 >/dev/null
  qm set "$ADO_ID" --delete ide0,ide2,sata1 >/dev/null 2>&1 || true
  rm -f "$ISO_DIR/ado-unattend.iso"
  detect_collection_url
  log "Azure DevOps Server is up: $(state_get collection-url)"
}

win_run_file() { # local.ps1 args... : copy into the VM and run it as SYSTEM
  local f=$1; shift
  pvesh create "/nodes/$(hostname)/qemu/$ADO_ID/agent/file-write" --file "C:\\Windows\\Temp\\$(basename "$f")" \
    --content "$(cat "$f")" >/dev/null
  local out
  out=$(qm guest exec "$ADO_ID" --timeout 300 -- powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\\Windows\\Temp\\$(basename "$f")" "$@") || return 1
  printf '%s' "$out" | perl -MJSON::PP -0e 'my $d=decode_json(<STDIN>); print $d->{"out-data"}//""; print STDERR $d->{"err-data"}//""; exit($d->{exitcode}//1)'
}

ensure_https() {
  log "HTTPS binding on $ADO_NAME (the agent refuses Basic auth over http)"
  win_run_file "$KIT_DIR/windows/https.ps1" "$ADO_IP" || die "could not add the HTTPS binding on $ADO_NAME"
  echo
  local u; u=$(state_get collection-url); u=${u/http:/https:}
  for i in $(seq 20); do
    curl -kfsS --anyauth -u "Administrator:$(state_get win-admin-password)" -o /dev/null "$u/_apis/projects?api-version=6.0" 2>/dev/null \
      && { state_set collection-url-https "$u"; log "Azure DevOps answers on $u"; return 0; }
    sleep 5
  done
  die "Azure DevOps does not answer on $u"
}

detect_collection_url() {
  local pw u; pw=$(state_get win-admin-password)
  for u in "http://$ADO_IP/$ADO_COLLECTION" "http://$ADO_IP/tfs/$ADO_COLLECTION"; do
    for i in $(seq 40); do
      if curl -fsS --anyauth -u "Administrator:$pw" -o /dev/null "$u/_apis/projects?api-version=6.0" 2>/dev/null; then
        state_set collection-url "$u"; return 0; fi
      sleep 6
    done
  done
  die "Azure DevOps answers on neither http://$ADO_IP/$ADO_COLLECTION nor /tfs/$ADO_COLLECTION"
}

# ---------------------------------------------------------------- pipelines agent
st_agent() {
  hdr agent
  [ -n "$(state_get collection-url)" ] || detect_collection_url
  ensure_https
  rcp "$AGENT_IP" "$KIT_DIR/linux/agent.sh"
  local pat=""; [ -s "$STATE/agent-pat" ] && pat=$(state_get agent-pat)
  rsh "$AGENT_IP" "sudo ADO_PASSWORD='$(state_get win-admin-password)' ADO_PAT='$pat' bash /tmp/agent.sh \
    '$(state_get collection-url-https)' Administrator '$ADO_AGENT_POOL' '$AGENT_NAME' '$AGENT_VERSION' '$AGENT_VERSION_FALLBACK'"
}

# ---------------------------------------------------------------- demo pipeline
st_pipeline() {
  hdr pipeline
  [ -n "$(state_get collection-url)" ] || detect_collection_url
  [ -s "$STATE/kubeconfig-deployer" ] || die "no deployer kubeconfig: run ./build.sh k8s first"
  [ -n "$(state_get collection-url-https)" ] || ensure_https
  rsh "$AGENT_IP" 'rm -rf /tmp/ado-lab-src'
  scp -q -r "${SSH_OPTS[@]}" "$KIT_DIR/sample-app" "$LUSER@$AGENT_IP:/tmp/ado-lab-src"
  rcp "$AGENT_IP" "$KIT_DIR/ado/bootstrap.sh" "$STATE/kubeconfig-deployer"
  rsh "$AGENT_IP" "chmod 600 /tmp/kubeconfig-deployer; ADO_URL='$(state_get collection-url-https)' ADO_USER=Administrator \
    ADO_PASSWORD='$(state_get win-admin-password)' PROJECT='$ADO_PROJECT' SC_NAME='$ADO_SERVICE_CONNECTION' \
    KCFG=/tmp/kubeconfig-deployer K8S_URL='https://$CP_IP:6443' REG='$REG' NS='$K8S_NAMESPACE' \
    NODEPORT='$DEMO_NODEPORT' POOL='$ADO_AGENT_POOL' SRC=/tmp/ado-lab-src NO_RUN='${NO_RUN:-0}' \
    bash /tmp/bootstrap.sh; rc=\$?; rm -f /tmp/kubeconfig-deployer; exit \$rc" \
    || die "pipeline bootstrap or first run failed; open $(state_get collection-url)/$ADO_PROJECT/_build"
  if [ "${NO_RUN:-0}" != 1 ]; then
    if curl -fsS -m 10 "http://$WK_IP:$DEMO_NODEPORT/" | grep -q 'Hello from Azure DevOps'; then
      log "demo app answers on http://$WK_IP:$DEMO_NODEPORT/"
    else warn "demo app not answering yet on http://$WK_IP:$DEMO_NODEPORT/"; fi
  fi
}

# ---------------------------------------------------------------- snapshot
st_snapshot() {
  hdr snapshot
  for v in $(lab_vms); do
    id=${v%%:*}; guard_vm "$id" "${v#*:}"; vm_exists "$id" || continue
    if qm listsnapshot "$id" | grep -qw clean; then qm delsnapshot "$id" clean; fi
    qm snapshot "$id" clean --description "ado-lab clean state $(date -I)" >/dev/null
    log "snapshot 'clean' of $id"
  done
}

# ---------------------------------------------------------------- status
st_status() {
  hdr status
  for v in $(lab_vms) "$TEMPLATE_ID:$TEMPLATE_NAME"; do
    id=${v%%:*}
    printf '  %-5s %-24s %s\n' "$id" "${v#*:}" "$(qm status "$id" 2>/dev/null | awk '{print $2}' || echo absent)"
  done
  local url; url=$(state_get collection-url); url=${url:-http://$ADO_IP/$ADO_COLLECTION}
  cat <<S

  Azure DevOps Server  $url/$ADO_PROJECT
                       sign in as Administrator (or $WIN_HOSTNAME\\Administrator)
  Windows password     $(state_get win-admin-password)   (also RDP to $ADO_IP)
  Demo app             http://$WK_IP:$DEMO_NODEPORT/  (any node IP works)
  Registry             http://$REG/v2/_catalog
  kubectl (admin)      KUBECONFIG=$STATE/kubeconfig-admin kubectl get nodes
  SSH                  ssh -i $SSH_KEY $LUSER@<$AGENT_IP|$CP_IP|$WK_IP>
S
}

case "${1:-all}" in
  all)  for s in "${STAGES[@]}"; do "st_$s"; done ;;
  destroy) exec "$KIT_DIR/teardown.sh" "${@:2}" ;;
  -h|--help|help) usage ;;
  *) for s in "$@"; do printf '%s\n' "${STAGES[@]}" | grep -qx "$s" || { usage; exit 1; }; done
     case " $* " in *" preflight "*|" status ") ;; *) st_preflight >/dev/null;; esac
     for s in "$@"; do "st_$s"; done ;;
esac
