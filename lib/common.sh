# shellcheck shell=bash
# Shared helpers for build.sh / teardown.sh. Sourced, not executed.

KIT_DIR=${KIT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}
STATE="$KIT_DIR/.state"
# shellcheck source=../config.env
. "$KIT_DIR/config.env"

C_G=$'\e[32m'; C_Y=$'\e[33m'; C_R=$'\e[31m'; C_B=$'\e[1m'; C_0=$'\e[0m'
log()  { echo "${C_G}[$(date +%H:%M:%S)]${C_0} $*"; }
warn() { echo "${C_Y}[$(date +%H:%M:%S)] WARN:${C_0} $*" >&2; }
die()  { echo "${C_R}[$(date +%H:%M:%S)] ERROR:${C_0} $*" >&2; exit 1; }
hdr()  { echo; echo "${C_B}=== $* ===${C_0}"; }

# All lab VMs: id:name
lab_vms() {
  echo "$ADO_ID:$ADO_NAME $AGENT_ID:$AGENT_NAME $CP_ID:$CP_NAME $WK_ID:$WK_NAME"
}
linux_vms() { echo "$AGENT_ID:$AGENT_NAME $CP_ID:$CP_NAME $WK_ID:$WK_NAME"; }

vm_exists() { qm status "$1" >/dev/null 2>&1; }
vm_name()   { qm config "$1" 2>/dev/null | awk '/^name:/{print $2}'; }
vm_running(){ qm status "$1" 2>/dev/null | grep -q running; }

# Refuse to touch a VM ID whose name does not match what this kit expects.
guard_vm() { # id name
  local id=$1 want=$2 have
  vm_exists "$id" || return 0
  have=$(vm_name "$id")
  [ "$have" = "$want" ] || die "VM $id exists with name '$have', expected '$want'. Refusing to touch it. Change the IDs in config.env."
}

state_get() { cat "$STATE/$1" 2>/dev/null; }
state_set() { umask 077; mkdir -p "$STATE"; printf '%s' "$2" > "$STATE/$1"; }

gen_pw() { # 20 chars, alnum, with guaranteed classes (Windows complexity), no shell/XML specials
  local p; p=$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | cut -c1-16)
  echo "${p}Ab9x"
}

ensure_pw() { # name -> echoes value, creating it once
  local f=$1
  [ -s "$STATE/$f" ] || state_set "$f" "$(gen_pw)"
  state_get "$f"
}

net_defaults() {
  [ -n "$GATEWAY" ] || GATEWAY=$(ip -4 route show default | awk '{print $3; exit}')
  [ -n "$DNS" ]     || DNS=$(awk '/^nameserver/{print $2; exit}' /etc/resolv.conf)
  [ -n "$GATEWAY" ] || die "Could not determine the gateway; set GATEWAY in config.env"
  [ -n "$DNS" ]     || die "Could not determine DNS; set DNS in config.env"
  case "$DNS" in 127.*) DNS=$GATEWAY;; esac
}

SSH_KEY="$STATE/id_ed25519"
SSH_OPTS=(-i "$SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=8 -o BatchMode=yes)
LUSER=labadmin
rsh()  { local ip=$1; shift; ssh "${SSH_OPTS[@]}" "$LUSER@$ip" "$@"; }
rsudo(){ local ip=$1; shift; ssh "${SSH_OPTS[@]}" "$LUSER@$ip" sudo "$@"; }
rcp()  { scp -q "${SSH_OPTS[@]}" "${@:2}" "$LUSER@$1:/tmp/"; }

wait_ssh() { # ip [timeout_s]
  local ip=$1 t=${2:-600} s=$SECONDS
  until rsh "$ip" true 2>/dev/null; do
    (( SECONDS - s > t )) && die "SSH to $ip did not come up in ${t}s"
    sleep 5
  done
}

# Run a command in a Windows guest through qemu-guest-agent; prints stdout.
win_ps() { # id 'powershell code'
  local out
  out=$(qm guest exec "$1" --timeout 120 -- powershell.exe -NoProfile -NonInteractive -Command "$2" 2>/dev/null) || return 1
  printf '%s' "$out" | perl -MJSON::PP -0e 'my $d=decode_json(<STDIN>); print $d->{"out-data"}//""; exit($d->{exitcode}//1)'
}

download() { # url dest  (resumable, follows redirects)
  local url=$1 dest=$2
  mkdir -p "$(dirname "$dest")"
  curl -fL --retry 5 --retry-delay 5 --connect-timeout 20 -C - -o "$dest.part" "$url" || return 1
  mv -f "$dest.part" "$dest"
}

is_iso() { [ -s "$1" ] && [ "$(dd if="$1" bs=1 skip=32769 count=5 2>/dev/null)" = "CD001" ]; }
is_pe()  { [ -s "$1" ] && [ "$(head -c2 "$1")" = "MZ" ]; }
