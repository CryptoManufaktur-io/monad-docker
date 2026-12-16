#!/bin/bash
# Single entrypoint for every container in this stack. The first argument is the role:
#
#   host-init     (root, privileged) reserve hugepages, raise UDP buffers, provide the TrieDB block device
#   host-release  (root, privileged) undo everything host-init did at runtime
#   prepare       (monad)            keys, node.toml, TrieDB format, snapshot restore, forkpoint
#   bft | execution | rpc            the three Monad processes (same flags as the systemd units)
#   cruft                            hourly artifact cleanup (the monad-cruft timer)
#   mpt-info                         print TrieDB state
#   bench                            fio matrix: plain file vs loop device (scratch image, never the node's TrieDB)
#   shell | <anything else>          exec it
#
# Nothing here writes to the host filesystem or its configuration. host-init/host-release only touch
# runtime kernel state (loop device, hugepage count, socket buffer sysctls, one device node in /dev), all of
# which is recorded and put back by host-release, and which disappears on reboot anyway.
set -Eeuo pipefail

HOME_DIR=/home/monad
BFT_DIR=${HOME_DIR}/monad-bft
STATE_DIR=${HOME_DIR}/.docker-state
IMG_DIR=/triedb-img
DB=${TRIEDB_PATH:-/hostdev/triedb}   # where the TrieDB device appears inside the Monad containers
NODE=${TRIEDB_NODE:-/dev/monad/triedb}   # host-side device node created by host-init

NETWORK=${NETWORK:-mainnet}
case "${NETWORK}" in
  mainnet|testnet) CHAIN=${CHAIN:-monad_${NETWORK}} ;;
  *) echo "NETWORK must be mainnet or testnet (got '${NETWORK}')" >&2; exit 1 ;;
esac
BUCKET=${BUCKET_URL:-https://bucket.monadinfra.com}

log()  { printf '\033[0;36m[%s] %s\033[0m\n' "$(date -u '+%F %T')" "$*" >&2; }
warn() { printf '\033[0;33m[%s] WARNING: %s\033[0m\n' "$(date -u '+%F %T')" "$*" >&2; }
die()  { printf '\033[0;31m[%s] ERROR: %s\033[0m\n' "$(date -u '+%F %T')" "$*" >&2; exit 1; }
is_true() { case "${1,,}" in true|yes|1|on) return 0 ;; *) return 1 ;; esac; }
first_cpu() { local c="${1:-}"; c="${c%%,*}"; echo "${c%%-*}"; }
# io_uring SQPOLL threads are pinned to the first CPU of the owning service's cpuset, like the systemd units do
SQ_CPU_EXEC=${SQ_CPU_EXEC:-$(first_cpu "${EXEC_CPUS:-}")}
BFT_SQ_CPU=${BFT_SQ_CPU:-$(first_cpu "${BFT_CPUS:-}")}

# --------------------------------------------------------------------------------------------------
# host-init / host-release
# --------------------------------------------------------------------------------------------------
HP_DIR=/sys/kernel/mm/hugepages
SYSCTLS=(net.core.rmem_max net.core.rmem_default net.core.wmem_max net.core.wmem_default)
SYSCTL_WANT=62500000

prev_get() { [ -f "${STATE_DIR}/host.prev" ] && sed -n "s/^$1=//p" "${STATE_DIR}/host.prev" | head -1 || true; }
prev_set() { grep -q "^$1=" "${STATE_DIR}/host.prev" 2>/dev/null || echo "$1=$2" >> "${STATE_DIR}/host.prev"; }

reserve_hugepages() {
  local want_1g=${HUGEPAGES_1G:-4} want_2m=${HUGEPAGES_2M:-2048}
  local f1=${HP_DIR}/hugepages-1048576kB/nr_hugepages f2=${HP_DIR}/hugepages-2048kB/nr_hugepages
  [ -w "$f2" ] || die "cannot write ${f2}; host-init must run privileged"
  prev_set hp_1g "$(cat "$f1")"; prev_set hp_2m "$(cat "$f2")"
  local f want cur
  for pair in "${f1}:${want_1g}" "${f2}:${want_2m}"; do
    f=${pair%%:*}; want=${pair##*:}
    cur=$(cat "$f")
    [ "$cur" -ge "$want" ] && continue
    # Gigantic pages need contiguous free memory. Page cache from earlier work fragments it, so drop it
    # (it refills on its own) and compact between attempts.
    for _ in 1 2 3 4 5 6; do
      echo "$want" > "$f" 2>/dev/null || true
      cur=$(cat "$f"); [ "$cur" -ge "$want" ] && break
      sync; echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
      echo 1 > /proc/sys/vm/compact_memory 2>/dev/null || true; sleep 2
    done
    [ "$cur" -ge "$want" ] || die "could only reserve ${cur} of ${want} hugepages at ${f}. Memory is too fragmented: reboot the host or lower HUGEPAGES_* in .env"
  done
  log "hugepages: 1G=$(cat "$f1") 2M=$(cat "$f2")  (before: 1G=$(prev_get hp_1g) 2M=$(prev_get hp_2m))"
}

tune_sysctls() {
  is_true "${TUNE_SYSCTLS:-true}" || { log "sysctl tuning disabled"; return 0; }
  local k cur
  for k in "${SYSCTLS[@]}"; do
    [ -w "/proc/sys/${k//.//}" ] || { warn "/proc/sys/${k//.//} not writable, skipping (host-init needs host networking)"; continue; }
    cur=$(cat "/proc/sys/${k//.//}"); prev_set "$k" "$cur"
    [ "$cur" -lt "$SYSCTL_WANT" ] && echo "$SYSCTL_WANT" > "/proc/sys/${k//.//}"
  done
  log "socket buffers: rmem_max=$(cat /proc/sys/net/core/rmem_max) wmem_max=$(cat /proc/sys/net/core/wmem_max)"
}

provide_loop_device() {
  local size_gb=${TRIEDB_SIZE_GB:-1600} ss=${TRIEDB_SECTOR_SIZE:-512}
  local img=${IMG_DIR}/triedb.img want have loopdev
  want=$((size_gb * 1024 * 1024 * 1024))
  if [ ! -f "$img" ]; then
    local avail; avail=$(df --output=avail -B1 "${IMG_DIR}" | tail -1)
    [ "$avail" -gt $((want + want / 20)) ] || die "not enough space for a ${size_gb} GB TrieDB image: $((avail / 1024 / 1024 / 1024)) GB free. Lower TRIEDB_SIZE_GB."
    log "creating ${size_gb} GB TrieDB image ${img} (preallocate=${TRIEDB_PREALLOCATE:-true})"
    if is_true "${TRIEDB_PREALLOCATE:-true}"; then fallocate -l "$want" "$img"; else truncate -s "$want" "$img"; fi
  else
    have=$(stat -c %s "$img")
    if [ "$have" -lt "$want" ]; then warn "image is $((have / 1024 / 1024 / 1024)) GiB, TRIEDB_SIZE_GB asks for ${size_gb}: run './ethd down && ./ethd grow' to extend it (data is kept)."
    elif [ "$have" -gt "$want" ]; then warn "image is $((have / 1024 / 1024 / 1024)) GiB, TRIEDB_SIZE_GB says ${size_gb}. Images never shrink; using the existing one."; fi
  fi
  loopdev=$(losetup -j "$img" -O NAME -n | head -1)
  if [ -z "$loopdev" ]; then
    local dio=on; is_true "${LOOP_DIRECT_IO:-true}" || dio=off
    loopdev=$(losetup --find --show --direct-io="$dio" --sector-size "$ss" "$img") || die "losetup failed. Is the loop module available? (modprobe loop on the host)"
    log "attached ${img} as ${loopdev} (direct-io=${dio}, sector size ${ss})"
  else
    log "image already attached as ${loopdev}"
  fi
  if is_true "${LOOP_DIRECT_IO:-true}"; then
    [ "$(cat "/sys/block/$(basename "$loopdev")/loop/dio" 2>/dev/null || echo 0)" = 1 ] \
      || die "${loopdev} is not in direct-io mode: the backing filesystem would add a page cache between Monad and the disk. Set LOOP_DIRECT_IO=false to allow it anyway."
  fi
  echo "$loopdev"
}

provide_real_device() {
  local dev=${TRIEDB_DEVICE:-}
  [ -n "$dev" ] || die "TRIEDB_MODE=device needs TRIEDB_DEVICE (e.g. /dev/nvme1n1p1)"
  dev=$(readlink -f "$dev")
  [ -b "$dev" ] || die "${dev} is not a block device"
  findmnt -rn -S "$dev" >/dev/null 2>&1 && die "${dev} is mounted"
  [ -z "$(lsblk -rno MOUNTPOINTS "$dev")" ] || die "${dev} (or a partition of it) is mounted"
  local ss; ss=$(blockdev --getss "$dev")
  [ "$ss" = 512 ] || warn "${dev} has ${ss} byte sectors; Monad docs ask for 512 (nvme format --lbaf=0)"
  echo "$dev"
}

cmd_host_init() {
  mkdir -p "${STATE_DIR}"
  reserve_hugepages
  tune_sysctls
  local dev
  case "${TRIEDB_MODE:-loop}" in
    loop)   dev=$(provide_loop_device) ;;
    device) dev=$(provide_real_device) ;;
    *) die "TRIEDB_MODE must be loop or device" ;;
  esac
  local mm; mm=$(lsblk -dno MAJ:MIN "$dev" | tr -d ' ')
  mkdir -p "$(dirname "$NODE")"; rm -f "$NODE"
  mknod -m 0666 "$NODE" b "${mm%%:*}" "${mm##*:}"   # same permissions as the udev rule in the install guide
  chown -R 10001:10001 "${HOME_DIR}"
  echo "$dev" > "${STATE_DIR}/triedb.backing"
  log "TrieDB device: ${NODE} -> ${dev} (${mm}), $(blockdev --getsize64 "$dev" | awk '{printf "%.0f GB", $1/1e9}')"
  if is_true "${HOST_INIT_KEEPALIVE:-false}"; then
    # Stay up so Docker's restart policy re-runs this after a host reboot (loop device, hugepages and the /dev node
    # are gone then). The healthcheck turns green only once everything above is in place.
    touch /tmp/ready
    trap 'exit 0' TERM INT
    sleep infinity & wait
  fi
}

cmd_host_release() {
  log "releasing host state"
  if [ "${TRIEDB_MODE:-loop}" = loop ] && [ -f "${IMG_DIR}/triedb.img" ]; then
    local l; for l in $(losetup -j "${IMG_DIR}/triedb.img" -O NAME -n); do
      losetup -d "$l" || die "${l} is busy: stop the services first"; log "detached ${l}"
    done
  fi
  rm -f "$NODE"; rmdir "$(dirname "$NODE")" 2>/dev/null || true
  local v
  if [ -f "${STATE_DIR}/host.prev" ] && ! is_true "${KEEP_HUGEPAGES:-false}"; then
    v=$(prev_get hp_1g); [ -n "$v" ] && echo "$v" > "${HP_DIR}/hugepages-1048576kB/nr_hugepages" || true
    v=$(prev_get hp_2m); [ -n "$v" ] && echo "$v" > "${HP_DIR}/hugepages-2048kB/nr_hugepages" || true
    log "hugepages: 1G=$(cat "${HP_DIR}/hugepages-1048576kB/nr_hugepages") 2M=$(cat "${HP_DIR}/hugepages-2048kB/nr_hugepages")"
  fi
  local k
  for k in "${SYSCTLS[@]}"; do
    v=$(prev_get "$k"); [ -n "$v" ] && echo "$v" > "/proc/sys/${k//.//}" 2>/dev/null || true
  done
  is_true "${KEEP_HUGEPAGES:-false}" || rm -f "${STATE_DIR}/host.prev"
  log "done"
}

# --------------------------------------------------------------------------------------------------
# prepare
# --------------------------------------------------------------------------------------------------
keystore_password() {
  local pwfile=${HOME_DIR}/.keystore-password
  if [ -n "${KEYSTORE_PASSWORD:-}" ]; then printf '%s' "$KEYSTORE_PASSWORD"; return; fi
  if [ ! -s "$pwfile" ]; then
    ( umask 077; head -c 32 /dev/urandom | base64 | tr -d '\n' > "$pwfile" )
    warn "generated a keystore password at ${pwfile} (inside the monad-home volume). Back it up with the key backups."
  fi
  cat "$pwfile"
}

ensure_keys() {
  local pw; pw=$(keystore_password)
  mkdir -p "${HOME_DIR}/backup"; chmod 700 "${HOME_DIR}/backup"
  local t
  for t in secp bls; do
    if [ ! -f "${BFT_DIR}/config/id-${t}" ]; then
      log "creating ${t} key"
      ( umask 077; monad-keystore create --key-type "$t" --keystore-path "${BFT_DIR}/config/id-${t}" --password "$pw" > "${HOME_DIR}/backup/${t}-backup" )
    fi
  done
  grep -h "public key" "${HOME_DIR}/backup/secp-backup" "${HOME_DIR}/backup/bls-backup" > "${HOME_DIR}/pubkey-secp-bls" 2>/dev/null || true
}

public_ip() {
  [ -n "${PUBLIC_IP:-}" ] && { echo "$PUBLIC_IP"; return; }
  curl -s4 --max-time 15 https://ifconfig.me || die "cannot determine the public IP; set PUBLIC_IP in .env"
}

ensure_node_toml() {
  local toml=${BFT_DIR}/config/node.toml
  [ -f "$toml" ] && return 0
  local base=${CONFIG_URL:-${BUCKET}/config/${NETWORK}/latest}
  log "writing node.toml from ${base}/full-node-node.toml"
  curl -fsSL "${base}/full-node-node.toml" -o "${toml}.tmp"
  local ip pw sig; ip=$(public_ip); pw=$(keystore_password)
  sed -i -E "s|^(beneficiary *=).*|\1 \"${BENEFICIARY_ADDRESS:-0x0000000000000000000000000000000000000000}\"|; s|^(node_name *=).*|\1 \"${NODE_NAME}\"|" "${toml}.tmp"
  # The name record fields differ between releases (0.16 vs 0.17), so apply whatever the signer prints.
  sig=$(monad-sign-name-record --ip "$ip" --tcp-port "${CONSENSUS_PORT:-8000}" --authenticated-udp-port "${AUTH_PORT:-8001}" \
        --keystore-path "${BFT_DIR}/config/id-secp" --password "$pw" --self-record-seq-num 1)
  local k v
  while IFS='=' read -r k v; do
    k=$(echo "$k" | tr -d ' '); v=${v# }
    [[ "$k" == self_* ]] || continue
    if grep -qE "^${k} *=" "${toml}.tmp"; then sed -i -E "s|^(${k} *=).*|\1 ${v}|" "${toml}.tmp"
    else sed -i -E "/^\[peer_discovery\]/a ${k} = ${v}" "${toml}.tmp"; fi
  done <<< "$sig"
  grep -q '<[A-Z_]*>' "${toml}.tmp" && die "node.toml still has unfilled placeholders: $(grep -o '<[A-Z_]*>' "${toml}.tmp" | sort -u | tr '\n' ' ')"
  mv "${toml}.tmp" "$toml"
  log "node.toml ready (node_name=${NODE_NAME}, ip=${ip})"
}

mpt_finalized() { # prints the latest finalized version, or nothing when the device holds no Monad DB
  monad-mpt --storage "$DB" 2>/dev/null | sed -n 's/.*Latest finalized is \([0-9]*\),.*/\1/p' | head -1 || true
}

guard_device_wipe() { # only ever wipe our own loop image, or a real device that is verifiably blank
  [ "${TRIEDB_MODE:-loop}" = loop ] && return 0
  local dev; dev=$(cat "${STATE_DIR}/triedb.backing")
  if blkid -p "$dev" >/dev/null 2>&1; then
    die "${dev} carries a filesystem/RAID signature ($(blkid -p -o value -s TYPE "$dev")); refusing to format it. Wipe it yourself if that is intended."
  fi
}

fetch_forkpoint() {
  local dir=${BFT_DIR}/config/forkpoint t url
  t=$(TZ=America/New_York date -d '-1 minutes' +%Y%m%d%H%M)
  url="${BUCKET}/forkpoint/${NETWORK}/forkpoint_${t}01.toml"
  if curl -fsS --max-time 30 "$url" -o "${dir}/forkpoint.toml.new"; then mv "${dir}/forkpoint.toml.new" "${dir}/forkpoint.toml"; log "forkpoint refreshed"
  else rm -f "${dir}/forkpoint.toml.new"; warn "no forkpoint at ${url}; the node fetches REMOTE_FORKPOINT_URL on start"; fi
  curl -fsS --max-time 30 "${BUCKET}/validators/${NETWORK}/validators.toml" -o "${BFT_DIR}/config/validators/validators.toml" \
    || warn "could not fetch validators.toml; the node fetches REMOTE_VALIDATORS_URL on start"
}

restore_snapshot() {
  local dest=${BFT_DIR}/snapshots host=${BUCKET}/snapshots/${NETWORK}
  mkdir -p "$dest"; cd "$dest"
  local need=${REQUIRED_SPACE_GB:-100} avail; avail=$(df --output=avail -BG "$dest" | tail -1 | tr -dc 0-9)
  [ "$avail" -ge "$need" ] || die "only ${avail} GB free for the snapshot, need ${need}"
  local latest base url sum
  if [ -n "${SNAPSHOT_URL:-}" ]; then latest=${SNAPSHOT_URL##*/}; base=${latest%.tar.zst}; url=$SNAPSHOT_URL; sum=${SNAPSHOT_CHECKSUM_URL:-${SNAPSHOT_URL}.sha256}
  else latest=$(curl -fsSL "${host}/latest.txt" | tr -d '[:space:]'); base=${latest%.tar.zst}; url="${host}/${base}.tar.zst"; sum="${host}/${base}.checksum"; fi
  log "snapshot: ${url}"
  local t0 t1 t2 t3 t4
  t0=$(date +%s)
  [ -f "${base}.tar.zst" ] && [ ! -f "${base}.tar.zst.aria2" ] || aria2c -x "${MAX_CONNECTIONS:-8}" -s "${MAX_CONNECTIONS:-8}" --continue=true --summary-interval=30 -o "${base}.tar.zst" "$url"
  curl -fsSL "$sum" -o "${base}.checksum"
  t1=$(date +%s)
  sha256sum -c "${base}.checksum" || die "snapshot checksum mismatch"
  t2=$(date +%s)
  if [ -f ".extracted-${base}" ]; then log "already extracted"; else
    log "extracting"
    unzstd -c "${base}.tar.zst" | tar -xf - -C "$dest"
    : > ".extracted-${base}"
  fi
  t3=$(date +%s)
  local block_id=${SNAPSHOT_BLOCK_ID:-}
  [ -n "$block_id" ] || block_id=$(unzstd -c "${base}.tar.zst" | tar -tf - | sed 's#^\./##' | awk -F/ '{print $1}' | grep -E '^[0-9]+$' | sort -n | tail -1)
  [ -n "$block_id" ] || die "cannot determine the snapshot block id"
  log "formatting TrieDB and importing block ${block_id}"
  guard_device_wipe
  monad-mpt --storage "$DB" --truncate --state-machine monad --yes
  monad-mpt --storage "$DB" --state-machine monad --yes --create-empty
  # The loader's peak memory follows --load-buffer-size (tool default 5GiB). Small hosts need less.
  local lbs=${LOAD_BUFFER_SIZE:-}
  if [ -z "$lbs" ] && [ "$(awk '/MemTotal/{print int($2/1048576)}' /proc/meminfo)" -lt 48 ]; then lbs=1GiB; fi
  log "load buffer size: ${lbs:-tool default}"
  monad-cli --db "$DB" --load-binary-snapshot "$dest" --version "$block_id" ${SQ_CPU_EXEC:+--sq-thread-cpu "$SQ_CPU_EXEC"} ${lbs:+--load-buffer-size "$lbs"}
  t4=$(date +%s)
  mkdir -p "${STATE_DIR}"
  printf '{"snapshot":"%s","block":%s,"download_s":%d,"verify_s":%d,"extract_s":%d,"import_s":%d,"triedb_mode":"%s"}\n' \
    "$base" "$block_id" $((t1 - t0)) $((t2 - t1)) $((t3 - t2)) $((t4 - t3)) "${TRIEDB_MODE:-loop}" | tee "${STATE_DIR}/restore-timings.json"
  rm -rf "${dest:?}/${block_id}" "${dest}/.extracted-${base}"   # extracted copy; the .tar.zst stays for repeat imports
  is_true "${KEEP_SNAPSHOT:-true}" || rm -f "${dest}/${base}".tar.zst "${dest}/${base}".checksum
  find "$dest" -maxdepth 1 -name '*.tar.zst' -type f | sort -V | head -n -1 | xargs -r rm -f
  fetch_forkpoint
}

cmd_prepare() {
  [ -b "$DB" ] || die "${DB} is not a block device inside the container. host-init did not run, or the devices: mapping is wrong."
  mkdir -p "${BFT_DIR}/config/forkpoint" "${BFT_DIR}/config/validators" "${BFT_DIR}/ledger" "${BFT_DIR}/wal" "${STATE_DIR}"
  ensure_keys
  ensure_node_toml
  local fin; fin=$(mpt_finalized)
  if [ -z "$fin" ]; then
    if is_true "${SNAPSHOT_RESTORE:-true}"; then log "TrieDB is empty: restoring from snapshot"; restore_snapshot
    else guard_device_wipe; log "TrieDB is empty and SNAPSHOT_RESTORE=false: formatting only"; monad-mpt --storage "$DB" --truncate --state-machine monad --yes; fi
  elif [ "$fin" = 18446744073709551615 ]; then
    if is_true "${SNAPSHOT_RESTORE:-true}"; then log "TrieDB is formatted but has no data: restoring from snapshot"; restore_snapshot; fi
  else
    log "TrieDB already holds data (latest finalized ${fin}), nothing to do"
  fi
  : > "${STATE_DIR}/prepared"
}

# --------------------------------------------------------------------------------------------------
# services
# --------------------------------------------------------------------------------------------------
# A node that was down for more than a couple of minutes must start from a fresh forkpoint, or it can crash-loop with
# "high qc too far ahead of block tree root" (see cmd_soft_reset). The newest ledger file tells how long it was down.
auto_soft_reset() {
  is_true "${AUTO_SOFT_RESET:-true}" || return 0
  local newest age
  newest=$(find "${BFT_DIR}/ledger/headers" -type f -printf '%T@\n' 2>/dev/null | sort -n | tail -1)
  if [ -z "$newest" ]; then log "no ledger files yet: fresh forkpoint"; cmd_soft_reset; return; fi
  age=$(( $(date +%s) - ${newest%.*} ))
  if [ "$age" -gt "${SOFT_RESET_AFTER_S:-120}" ]; then log "last ledger write ${age}s ago: fresh forkpoint"; cmd_soft_reset
  else log "last ledger write ${age}s ago: keeping local forkpoint"; fi
}

cmd_bft() {
  auto_soft_reset
  exec monad-node \
    --secp-identity "${BFT_DIR}/config/id-secp" --bls-identity "${BFT_DIR}/config/id-bls" \
    --node-config "${BFT_DIR}/config/node.toml" --forkpoint-config "${BFT_DIR}/config/forkpoint/forkpoint.toml" \
    --wal-path "${BFT_DIR}/wal" --mempool-ipc-path "${BFT_DIR}/mempool.sock" \
    --control-panel-ipc-path "${BFT_DIR}/controlpanel.sock" --statesync-ipc-path "${BFT_DIR}/statesync.sock" \
    --ledger-path "${BFT_DIR}/ledger" --triedb-path "$DB" --triedb-stats-path "${BFT_DIR}/triedb-stats" \
    --otel-endpoint "${OTEL_ENDPOINT:-http://127.0.0.1:4317}" \
    ${BFT_SQ_CPU:+--statesync-sq-thread-cpu "$BFT_SQ_CPU"} \
    --record-metrics-interval-seconds 1 \
    --validators-path "${BFT_DIR}/config/validators/validators.toml" \
    --persisted-peers-path "${BFT_DIR}/config/peers.toml" \
    --keystore-password "$(keystore_password)"
}

cmd_execution() {
  local extra=()
  is_true "${ENABLE_TRACE_CALLS:-false}" && extra+=(--trace-calls)
  # shellcheck disable=SC2206
  extra+=(${EXECUTION_EXTRA_FLAGS:-})
  exec monad \
    --chain "$CHAIN" --db "$DB" --block-db "${BFT_DIR}/ledger" \
    --statesync "${BFT_DIR}/statesync.sock" --db-stats-file "${BFT_DIR}/triedb-stats" \
    ${SQ_CPU_EXEC:+--sq-thread-cpu "$SQ_CPU_EXEC"} \
    --log-level "${EXEC_LOG_LEVEL:-INFO}" "${extra[@]}"
}

cmd_rpc() {
  local extra=()
  [ -n "${ARCHIVE_URL:-}" ] && extra+=(--archive-url "$ARCHIVE_URL")
  is_true "${WS_ENABLED:-false}" && extra+=(--ws-enabled --ws-port "${WS_PORT:-8081}")
  exec monad-rpc \
    --ipc-path "${BFT_DIR}/mempool.sock" --triedb-path "$DB" \
    --rpc-addr "${RPC_BIND:-127.0.0.1}" --rpc-port "${RPC_PORT:-8080}" \
    --metrics-listen-addr "${RPC_METRICS_BIND:-127.0.0.1:9144}" \
    --otel-endpoint "${OTEL_ENDPOINT:-http://127.0.0.1:4317}" \
    --allow-unprotected-txs --node-config "${BFT_DIR}/config/node.toml" "${extra[@]}"
}

cmd_cruft() { # the monad-cruft timer, hourly
  while true; do
    /opt/monad/scripts/clear-old-artifacts.sh || warn "cleanup run failed"
    sleep 3600
  done
}

cmd_mpt_info() { monad-mpt --storage "$DB"; }

# Monad's "soft reset": a node that was down for a few minutes can end up with a local forkpoint newer than its TrieDB
# (bft keeps writing forkpoints while it crash-loops), so it never statesyncs. Drop the local forkpoint and take a fresh one.
cmd_soft_reset() {
  log "soft reset: removing local forkpoints, fetching fresh forkpoint and validators"
  rm -f "${BFT_DIR}"/config/forkpoint/forkpoint.* 2>/dev/null || true
  fetch_forkpoint
  [ -s "${BFT_DIR}/config/forkpoint/forkpoint.toml" ] || die "no forkpoint.toml after the fetch; retry in a minute"
}

# Extend the TrieDB image in place and let monad-mpt take up the new space. Node must be stopped.
cmd_grow() {
  local size_gb=${TRIEDB_SIZE_GB:-1788} img=${IMG_DIR}/triedb.img want have
  [ "${TRIEDB_MODE:-loop}" = loop ] || die "grow is for loop mode. For a real device: extend it, then run monad-mpt --storage <dev> --grow"
  [ -f "$img" ] || die "no image yet: just run ./ethd up"
  want=$((size_gb * 1024 * 1024 * 1024)); have=$(stat -c %s "$img")
  # Re-runnable: an interrupted grow leaves the image extended but the database not yet grown.
  if [ "$want" -gt "$have" ]; then
    local avail; avail=$(df --output=avail -B1 "${IMG_DIR}" | tail -1)
    [ "$avail" -gt $((want - have)) ] || die "not enough free space for the extra $(((want - have) / 1024 / 1024 / 1024)) GiB"
    log "extending ${img}: $((have / 1024 / 1024 / 1024)) -> ${size_gb} GiB"
    if is_true "${TRIEDB_PREALLOCATE:-true}"; then fallocate -l "$want" "$img"; else truncate -s "$want" "$img"; fi
  else
    log "image is already ${size_gb} GiB; only the database needs to take the space"
  fi
  local l; l=$(losetup -j "$img" -O NAME -n | head -1)
  [ -n "$l" ] || die "image is not attached: grow runs after host-init"
  losetup -c "$l"
  log "loop device now $(blockdev --getsize64 "$l") bytes; running monad-mpt --grow"
  monad-mpt --storage "$l" --grow --yes </dev/null 2>&1 | grep -v '^ *0x'
  monad-mpt --storage "$l" | sed -n 1,6p
}

# --------------------------------------------------------------------------------------------------
# bench: same fio matrix against (a) a plain file on the volume filesystem and (b) a loop device on a
# scratch image of the same file. Never touches the node's TrieDB image.
# --------------------------------------------------------------------------------------------------
cmd_bench() {
  local size=${BENCH_SIZE_GB:-32} secs=${BENCH_SECONDS:-30} img=${IMG_DIR}/bench.img out=${HOME_DIR}/bench-results
  mkdir -p "$out"
  [ -f "$img" ] || fallocate -l "${size}G" "$img"
  local dio=on; is_true "${LOOP_DIRECT_IO:-true}" || dio=off
  loopdev=$(losetup --find --show --direct-io="$dio" --sector-size "${TRIEDB_SECTOR_SIZE:-512}" "$img")
  # shellcheck disable=SC2064
  trap "losetup -d ${loopdev} 2>/dev/null || true; rm -f ${img}" EXIT
  log "bench image ${img} (${size} GB) attached as ${loopdev}; filling it with data so reads hit the device"
  fio --name=fill --filename="$img" --rw=write --bs=1M --direct=1 --ioengine=io_uring --iodepth=16 --size="${size}G" --output-format=terse >/dev/null
  local stamp; stamp=$(date -u +%Y%m%dT%H%M%SZ)
  local jobs=(
    "randread-4k-qd32:--rw=randread --bs=4k --iodepth=32 --numjobs=4"
    "randwrite-4k-qd32:--rw=randwrite --bs=4k --iodepth=32 --numjobs=4"
    "randread-4k-qd1:--rw=randread --bs=4k --iodepth=1 --numjobs=1"
    "randrw70-4k-qd16:--rw=randrw --rwmixread=70 --bs=4k --iodepth=16 --numjobs=4"
    "seqread-1m-qd8:--rw=read --bs=1M --iodepth=8 --numjobs=1"
  )
  local target name j label args
  printf '\n%-28s %-14s %10s %10s %10s %10s\n' target job "r-IOPS" "w-IOPS" "p50(us)" "p99(us)" | tee "${out}/${stamp}.txt"
  for target in "file:${img}" "loop:${loopdev}"; do
    name=${target%%:*}
    for j in "${jobs[@]}"; do
      label=${j%%:*}; args=${j#*:}
      # shellcheck disable=SC2086
      fio --name="${name}-${label}" --filename="${target#*:}" --direct=1 --ioengine=io_uring --size="${size}G" \
          --runtime="$secs" --time_based --group_reporting --randrepeat=0 $args --output-format=json > "${out}/${stamp}-${name}-${label}.json"
      jq -r --arg t "$name" --arg l "$label" '.jobs[0] as $j |
        ($j.read.iops|floor) as $ri | ($j.write.iops|floor) as $wi |
        (if $j.read.iops > 0 then $j.read.clat_ns.percentile["50.000000"] else $j.write.clat_ns.percentile["50.000000"] end) as $p50 |
        (if $j.read.iops > 0 then $j.read.clat_ns.percentile["99.000000"] else $j.write.clat_ns.percentile["99.000000"] end) as $p99 |
        [$t, $l, $ri, $wi, ($p50/1000|floor), ($p99/1000|floor)] | @tsv' "${out}/${stamp}-${name}-${label}.json" \
        | awk -F'\t' '{printf "%-28s %-14s %10s %10s %10s %10s\n",$1,$2,$3,$4,$5,$6}' | tee -a "${out}/${stamp}.txt"
    done
  done
  log "raw fio JSON and table in the monad-home volume: ${out}/${stamp}*"
}

# --------------------------------------------------------------------------------------------------
# After a host reboot Docker starts these containers at once, before host-init has recreated the device.
wait_for_device() {
  local i=0 max=${DEVICE_WAIT_S:-900}
  until [ -b "$DB" ]; do
    [ "$i" -ge "$max" ] && die "${DB} did not appear within ${max}s: is host-init running? (docker compose ps host-init)"
    [ "$i" -eq 0 ] && log "waiting for the TrieDB device ${DB} (host-init)"
    sleep 2; i=$((i + 2))
  done
}

role=${1:-shell}; shift || true
case "$role" in prepare|bft|execution|rpc|mpt-info) wait_for_device ;; esac
case "$role" in
  host-init)    cmd_host_init ;;
  host-release) cmd_host_release ;;
  prepare)      cmd_prepare ;;
  bft)          cmd_bft ;;
  execution)    cmd_execution ;;
  rpc)          cmd_rpc ;;
  cruft)        cmd_cruft ;;
  mpt-info)     cmd_mpt_info ;;
  soft-reset)   cmd_soft_reset ;;
  grow)         cmd_grow ;;
  bench)        cmd_bench ;;
  shell)        exec bash "$@" ;;
  *)            exec "$role" "$@" ;;
esac
