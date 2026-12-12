#!/bin/bash
# ado-lab teardown. Only touches the IDs/files named in config.env, never cka-lab.
#   ./teardown.sh               VMs 301/302/310/311 with snapshots and disks; template and media kept
#   ./teardown.sh --all         also template 9100, downloaded media and .state/ (passwords, kubeconfigs)
#   ./teardown.sh --all --yes   no confirmation prompt
set -euo pipefail
KIT_DIR=$(cd "$(dirname "$0")" && pwd)
. "$KIT_DIR/lib/common.sh"
ALL=0; YES=0
for a in "$@"; do case $a in --all) ALL=1;; --yes|-y) YES=1;; *) echo "usage: $0 [--all] [--yes]"; exit 1;; esac; done

ids="$(lab_vms)"; [ $ALL = 1 ] && ids="$ids $TEMPLATE_ID:$TEMPLATE_NAME"
for v in $ids; do guard_vm "${v%%:*}" "${v#*:}"; done

echo "This destroys:"
for v in $ids; do vm_exists "${v%%:*}" && echo "  VM ${v%%:*} ${v#*:}"; done
[ $ALL = 1 ] && echo "  media in $ISO_DIR (ado-*), $IMPORT_DIR/$UBUNTU_IMG_FILE, $STATE"
echo "cka-lab VMs, template 9000 and their snapshots are not touched."
if [ $YES = 0 ]; then read -r -p "Type 'teardown' to continue: " x; [ "$x" = teardown ] || { echo aborted; exit 1; }; fi

for v in $ids; do
  id=${v%%:*}; vm_exists "$id" || continue
  log "destroying $id ${v#*:}"
  qm set "$id" --protection 0 >/dev/null 2>&1 || true
  vm_running "$id" && qm stop "$id" --skiplock 1 >/dev/null 2>&1 || true
  qm destroy "$id" --purge 1 --destroy-unreferenced-disks 1 >/dev/null
done
rm -f "$ISO_DIR/ado-unattend.iso"

if [ $ALL = 1 ]; then
  rm -f "$ISO_DIR/$WIN_ISO_FILE" "$ISO_DIR/$VIRTIO_ISO_FILE" "$IMPORT_DIR/$UBUNTU_IMG_FILE" "$ISO_DIR"/*.part
  rm -rf "$STATE"
  log "media and .state removed"
else
  rm -f "$STATE/collection-url"
fi

left=$(zfs list -H -o name -t volume 2>/dev/null | grep -E "/(vm|base)-($ADO_ID|$AGENT_ID|$CP_ID|$WK_ID|$TEMPLATE_ID)-" || true)
[ $ALL = 0 ] && left=$(echo "$left" | grep -v -- "-$TEMPLATE_ID-" || true)
if [ -n "$left" ]; then warn "leftover volumes:"; echo "$left"; else log "no leftover ado-lab volumes"; fi
