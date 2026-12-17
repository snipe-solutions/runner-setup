#!/bin/sh
# Sizes each runner from the CPUs and memory Docker can use on this machine
# and writes the per-runner limits to .env (RUNNER_CPUS, RUNNER_MEMORY).
#
#   ./configure-limits.sh       # use RUNNER_COUNT from .env
#   ./configure-limits.sh 3     # set RUNNER_COUNT=3 and size the runners for it
#
# Then apply with `docker compose up -d`.
#
# The budget is what the Docker engine reports, not the host: with Docker
# Desktop that is the VM's CPUs and memory (Settings -> Resources), so raise
# those first if the runners should get more. RUNNER_RESERVED_CPUS and
# RUNNER_RESERVED_MEMORY_GB in .env are kept back for everything else on the
# engine (default 1 CPU and 1 GB).
#
# CPU is overcommitted: each runner may use RUNNER_CPU_OVERCOMMIT times its
# equal share (default 2), capped at all CPUs left after the reserve. Runners
# rarely all peak at once, and when they do the kernel splits the CPUs evenly,
# so this only lets a busy runner use what idle ones leave over.
#
# Memory is the equal share, but at least RUNNER_MIN_MEMORY_GB (default 3, about
# what a job with a local Supabase stack needs). When that floor kicks in, the
# limits add up to more than Docker has and the script warns: if every runner
# then peaks at once, the Docker VM runs out of memory.
#
# Run this again after changing the runner count or Docker's resources.
set -eu

# awk formats and parses numbers per LC_NUMERIC: under e.g. a German locale it
# prints 7,0 (which Docker Compose rejects) and reads 1.5 as 1. Docker and
# .env always use a dot, so pin the C locale.
LC_ALL=C
export LC_ALL

cd "$(dirname "$0")"
env_file=.env

if [ ! -f "$env_file" ]; then
  echo "no $env_file found: copy .env.example to .env and fill it in first" >&2
  exit 1
fi

env_get() {
  sed -n "s/^$1=//p" "$env_file" | tail -n 1
}

# Replaces KEY=... in .env, or appends it if the key is not set yet.
# The new content is written back into the existing file instead of moving a
# new file over it, so .env keeps its owner, group and permissions even when
# this runs as root (e.g. via sudo).
env_set() {
  tmp=$(mktemp)
  trap 'rm -f "$tmp"' EXIT
  awk -v key="$1" -v value="$2" '
    index($0, key "=") == 1 { if (!done) print key "=" value; done = 1; next }
    { print }
    END { if (!done) print key "=" value }
  ' "$env_file" >"$tmp"
  cat "$tmp" >"$env_file"
  rm -f "$tmp"
  trap - EXIT
}

is_number() {
  case $1 in
    '' | *[!0-9.]* | *.*.*) return 1 ;;
  esac
}

count_arg=${1:-}
count=${count_arg:-$(env_get RUNNER_COUNT)}
count=${count:-1}
reserved_cpus=$(env_get RUNNER_RESERVED_CPUS)
reserved_cpus=${reserved_cpus:-1}
reserved_mem_gb=$(env_get RUNNER_RESERVED_MEMORY_GB)
reserved_mem_gb=${reserved_mem_gb:-1}
cpu_overcommit=$(env_get RUNNER_CPU_OVERCOMMIT)
cpu_overcommit=${cpu_overcommit:-2}
min_mem_gb=$(env_get RUNNER_MIN_MEMORY_GB)
min_mem_gb=${min_mem_gb:-3}

case $count in
  '' | *[!0-9]* | 0)
    echo "runner count must be a positive integer, got '$count'" >&2
    exit 1
    ;;
esac
for kv in "RUNNER_RESERVED_CPUS=$reserved_cpus" \
  "RUNNER_RESERVED_MEMORY_GB=$reserved_mem_gb" \
  "RUNNER_CPU_OVERCOMMIT=$cpu_overcommit" \
  "RUNNER_MIN_MEMORY_GB=$min_mem_gb"; do
  if ! is_number "${kv#*=}"; then
    echo "${kv%%=*} must be a number, got '${kv#*=}'" >&2
    exit 1
  fi
done

if ! resources=$(docker info --format '{{.NCPU}} {{.MemTotal}}' 2>/dev/null); then
  echo "cannot reach the Docker engine: is Docker running?" >&2
  exit 1
fi
read -r ncpu mem_bytes <<EOF
$resources
EOF

# What is left for the runners after the reserve, and each runner's limit.
# Neither limit goes above what is left. CPUs are rounded down to a tenth,
# memory down to a MiB.
limits=$(awk -v ncpu="$ncpu" -v mem="$mem_bytes" -v n="$count" \
  -v rcpu="$reserved_cpus" -v rmem="$reserved_mem_gb" \
  -v over="$cpu_overcommit" -v minmem="$min_mem_gb" 'BEGIN {
    avail_cpus = ncpu - rcpu
    avail_mb = int(mem / 1048576 - rmem * 1024)
    cpus = avail_cpus / n * over
    if (cpus > avail_cpus) cpus = avail_cpus
    mem_mb = int(avail_mb / n)
    if (mem_mb < minmem * 1024) mem_mb = int(minmem * 1024)
    if (mem_mb > avail_mb) mem_mb = avail_mb
    printf "%.1f %d %.1f %d", int(cpus * 10) / 10, mem_mb, avail_cpus, avail_mb
  }')
read -r cpus mem_mb avail_cpus avail_mb <<EOF
$limits
EOF

total_gb=$(awk -v m="$mem_bytes" 'BEGIN { printf "%.1f", m / 1073741824 }')
echo "Docker engine: $ncpu CPUs, $total_gb GB memory"
echo "reserved:      $reserved_cpus CPUs, $reserved_mem_gb GB memory"
echo "runners:       $count"

if awk -v c="$avail_cpus" -v m="$avail_mb" 'BEGIN { exit !(c < 0.5 || m < 1024) }'; then
  echo "that leaves $avail_cpus CPUs and $avail_mb MB for the runners, too little to run jobs:" >&2
  echo "reserve less or give Docker more resources" >&2
  exit 1
fi

if [ -n "$count_arg" ]; then
  env_set RUNNER_COUNT "$count"
fi
env_set RUNNER_CPUS "$cpus"
env_set RUNNER_MEMORY "${mem_mb}m"

echo "per runner:    $cpus CPUs, $mem_mb MB memory (written to $env_file)"
total_mb=$((count * mem_mb))
if [ "$total_mb" -gt "$avail_mb" ]; then
  echo "warning: memory is overcommitted: $count runners x $mem_mb MB = $total_mb MB, but only $avail_mb MB are left for runners." >&2
  echo "         If they all peak at once, the Docker VM runs out of memory and kills processes in any runner." >&2
  echo "         Use fewer runners or give Docker more memory to avoid this." >&2
fi
if [ "$mem_mb" -lt "$(awk -v g="$min_mem_gb" 'BEGIN { print int(g * 1024) }')" ]; then
  echo "warning: Docker has less than $min_mem_gb GB left for runners, so each gets only $mem_mb MB; jobs with a local Supabase stack may be OOM-killed (exit code 137)." >&2
fi
echo "apply with: docker compose up -d"
