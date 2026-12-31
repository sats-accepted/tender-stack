# Spec: specs/architecture.md: starts, stops and reaches the regtest guest; sourced after `vm`, the guest's runner, is set.
# shellcheck shell=bash

usage() {
  cat >&2 <<'EOF'
usage: regtest-vm up [--dir DIR] [--offset N] [--client-bind IPV4] [--keep] [--timeout S]
       regtest-vm down [--dir DIR]
       regtest-vm ssh [--dir DIR] [-- COMMAND...]
       regtest-vm ports [--offset N] [--client-bind IPV4]

up      boots the network on a new disk (--keep reuses the last one), waits
        until it is ready, and prints the env file a client sources. Client
        ports (esplora, lsp_p2p, rgs, vss) bind --client-bind (default
        127.0.0.1, refusing 0.0.0.0); admin ports stay on 127.0.0.1. Each
        port is its default plus N.
down    powers the guest off.
ssh     runs a command in the guest as root, over a key made at each up.
ports   prints the forwards for N and checks them, starting nothing.

DIR defaults to $XDG_STATE_HOME/tender-stack-regtest (~/.local/state/tender-stack-regtest).
EOF
  exit 2
}

# name, guest port, host port before the offset.
forwards=(
  "bitcoind_rpc 18443 18443"
  "esplora 3002 3002"
  "lsp_p2p 19735 19735"
  "lsp_grpc 13537 13537"
  "payer_p2p 29735 29735"
  "payer_grpc 23537 23537"
  "rgs 18011 18011"
  "vss 8080 8080"
  "ssh 22 18022"
)

# Linux gives outgoing connections ports from 32768 by default (ip-sysctl.rst, ip_local_port_range).
max_port=32767

die() {
  echo "regtest-vm: $*" >&2
  exit 1
}

bind_addr() {
  case $1 in
    esplora | lsp_p2p | rgs | vss) echo "$client_bind" ;;
    *) echo "127.0.0.1" ;;
  esac
}

# Prints "name guest bind host" per forward, failing on a port out of range.
ports() {
  local offset=$1 name guest host
  for f in "${forwards[@]}"; do
    read -r name guest host <<< "$f"
    host=$((host + offset))
    ((host >= 1024 && host <= max_port)) || die "--offset $offset puts $name on port $host, outside 1024-$max_port"
    echo "$name $guest $(bind_addr "$name") $host"
  done
}

# Fails naming the first forward whose host port something already listens on.
check_free() {
  local name guest bind host listening
  while read -r name guest bind host; do
    listening=$(ss -Hltn "sport = :$host") || die "ss cannot list listening sockets, so port $host cannot be checked"
    [ -z "$listening" ] || die "port $host for $name is in use: choose another --offset"
  done
}

host_port() {
  local offset=$1 want=$2 name guest bind host
  while read -r name guest bind host; do
    if [ "$name" = "$want" ]; then
      echo "$host"
      return
    fi
  done < <(ports "$offset")
  die "no forward named $want"
}

dir=${XDG_STATE_HOME:-$HOME/.local/state}/tender-stack-regtest
offset=0
client_bind=127.0.0.1
keep=0
timeout=300
command=${1:-}
[ -n "$command" ] || usage
shift
rest=()
while [ $# -gt 0 ]; do
  case $1 in
    --dir | --offset | --client-bind | --timeout)
      [ $# -ge 2 ] || usage
      case $1 in
        --dir) dir=$2 ;;
        --offset) offset=$2 ;;
        --client-bind) client_bind=$2 ;;
        --timeout) timeout=$2 ;;
      esac
      shift 2
      ;;
    --keep) keep=1; shift ;;
    --) shift; rest=("$@"); break ;;
    *) usage ;;
  esac
done
[[ $offset =~ ^-?(0|[1-9][0-9]*)$ ]] || die "--offset takes an integer, not $offset"
octet='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
[[ $client_bind =~ ^${octet}\.${octet}\.${octet}\.${octet}$ ]] || die "--client-bind takes an IPv4 address, not $client_bind"
[ "$client_bind" != "0.0.0.0" ] || die "--client-bind refuses 0.0.0.0: name a specific interface address"
[[ $timeout =~ ^[1-9][0-9]*$ ]] || die "--timeout takes a positive number of seconds, not $timeout"
[ ! -d "$dir" ] || dir=$(realpath "$dir")
# QEMU's -virtfs takes the shared paths in a comma-separated list.
[[ $dir != *,* ]] || die "--dir cannot hold a comma: $dir"

# Only a directory the launcher made is emptied: it holds this marker.
marker=.regtest-vm

# The recorded pid, if it is still a QEMU running this directory's disk.
guest_pid() {
  local pid
  [ -s "$dir/pid" ] || return 1
  pid=$(< "$dir/pid")
  kill -0 "$pid" 2> /dev/null || return 1
  tr '\0' ' ' < "/proc/$pid/cmdline" 2> /dev/null | grep -qF "$dir/disk.qcow2" || return 1
  echo "$pid"
}

stop() {
  local pid
  pid=$(guest_pid) || { rm -f "$dir/pid"; return 0; }
  ssh_guest -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=2 -- poweroff || true
  for _ in $(seq 30); do kill -0 "$pid" 2> /dev/null || break; sleep 1; done
  kill "$pid" 2> /dev/null || true
  for _ in $(seq 10); do kill -0 "$pid" 2> /dev/null || break; sleep 1; done
  rm -f "$dir/pid"
}

ssh_guest() {
  local opts=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do opts+=("$1"); shift; done
  [ $# -gt 0 ] && shift
  [ -s "$dir/offset" ] || die "no guest was started from $dir"
  ssh -F /dev/null -i "$dir/id" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR "${opts[@]}" -p "$(host_port "$(< "$dir/offset")" ssh)" root@127.0.0.1 "$@"
}

case $command in
  ports)
    mapping=$(ports "$offset")
    echo "$mapping"
    check_free <<< "$mapping"
    ;;

  up)
    pid=$(guest_pid) && die "a guest from $dir is running (pid $pid): regtest-vm down first"
    mapping=$(ports "$offset")
    check_free <<< "$mapping"
    if [ -e "$dir" ] && [ ! -e "$dir/$marker" ] && [ -n "$(ls -A "$dir")" ]; then
      die "$dir holds files regtest-vm did not make: choose another --dir"
    fi
    mkdir -p "$dir"
    dir=$(realpath "$dir")
    [[ $dir != *,* ]] || die "--dir cannot hold a comma: $dir"
    touch "$dir/$marker"
    rm -rf "$dir/export" "$dir/control" "$dir/tmp" "$dir/env" "$dir/pid"
    [ "$keep" = 1 ] || rm -f "$dir/disk.qcow2"
    mkdir -p "$dir/export" "$dir/control" "$dir/tmp"
    rm -f "$dir/id" "$dir/id.pub"
    ssh-keygen -q -t ed25519 -N '' -C regtest -f "$dir/id"
    cp "$dir/id.pub" "$dir/control/authorized_keys"
    echo "$offset" > "$dir/offset"

    hostfwd=()
    while read -r name guest bind host; do
      hostfwd+=("hostfwd=tcp:$bind:$host-:$guest")
    done <<< "$mapping"
    net=$(IFS=,; echo "${hostfwd[*]}")

    # The runner appends QEMU_OPTS and QEMU_KERNEL_PARAMS, and QEMU would load a caller's libraries.
    env -u LD_LIBRARY_PATH -u QEMU_OPTS -u QEMU_KERNEL_PARAMS \
      QEMU_NET_OPTS="$net" NIX_DISK_IMAGE="$dir/disk.qcow2" \
      REGTEST_EXPORT="$dir/export" REGTEST_CONTROL="$dir/control" \
      TMPDIR="$dir/tmp" USE_TMPDIR=1 \
      setsid "$vm" < /dev/null > "$dir/console.log" 2>&1 &
    started=$!
    echo "$started" > "$dir/pid"

    deadline=$((SECONDS + timeout))
    until [ -s "$dir/export/ready" ]; do
      # Until it execs QEMU, the runner's command line names no disk, so only its pid is checked here.
      kill -0 "$started" 2> /dev/null || die "the guest exited before it was ready; see $dir/console.log"
      if ((SECONDS >= deadline)); then
        stop
        die "not ready after $timeout s, so the guest was stopped; see $dir/console.log"
      fi
      sleep 1
    done

    {
      while read -r name guest bind host; do
        case $name in
          bitcoind_rpc) echo "REGTEST_BITCOIND_RPC=$bind:$host" ;;
          esplora) echo "REGTEST_ESPLORA_URL=http://$bind:$host" ;;
          rgs) echo "REGTEST_RGS_URL=http://$bind:$host/snapshot/v2" ;;
          vss) echo "REGTEST_VSS_URL=http://$bind:$host/vss" ;;
          lsp_p2p) echo "REGTEST_LSP_P2P=$bind:$host" ;;
          lsp_grpc) echo "REGTEST_LSP_GRPC=$bind:$host" ;;
          payer_p2p) echo "REGTEST_PAYER_P2P=$bind:$host" ;;
          payer_grpc) echo "REGTEST_PAYER_GRPC=$bind:$host" ;;
        esac
      done <<< "$mapping"
      echo "REGTEST_BITCOIND_RPC_USER=harness"
      echo "REGTEST_BITCOIND_RPC_PASSWORD=regtest"
      echo "REGTEST_LSP_NODE_ID=$(< "$dir/export/lsp/node-id")"
      echo "REGTEST_LSP_TLS_CERT=$dir/export/lsp/tls.crt"
      echo "REGTEST_LSP_MACAROON=$dir/export/lsp/admin.macaroon"
      echo "REGTEST_PAYER_NODE_ID=$(< "$dir/export/payer/node-id")"
      echo "REGTEST_PAYER_TLS_CERT=$dir/export/payer/tls.crt"
      echo "REGTEST_PAYER_MACAROON=$dir/export/payer/admin.macaroon"
    } | while IFS='=' read -r key value; do
      printf 'export %s=%q\n' "$key" "$value"
    done > "$dir/env"
    echo "$dir/env"
    ;;

  down)
    stop
    ;;

  ssh)
    ssh_guest -- "${rest[@]}"
    ;;

  *) usage ;;
esac
