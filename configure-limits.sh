#!/bin/sh
# Splits the CPUs and memory Docker can use on this machine between the
# runners and writes the per-runner limits to .env (RUNNER_CPUS, RUNNER_MEMORY).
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
# engine (default 1 CPU and 1 GB). Run this again after changing the runner
# count or Docker's resources.
set -eu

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
env_set() {
  tmp=$(mktemp "$env_file.XXXXXX")
  awk -v key="$1" -v value="$2" '
    index($0, key "=") == 1 { if (!done) print key "=" value; done = 1; next }
    { print }
    END { if (!done) print key "=" value }
  ' "$env_file" >"$tmp"
  mv "$tmp" "$env_file"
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

case $count in
  '' | *[!0-9]* | 0)
    echo "runner count must be a positive integer, got '$count'" >&2
    exit 1
    ;;
esac
for v in "$reserved_cpus" "$reserved_mem_gb"; do
  if ! is_number "$v"; then
    echo "RUNNER_RESERVED_CPUS and RUNNER_RESERVED_MEMORY_GB must be numbers, got '$v'" >&2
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

# CPUs are rounded down to a tenth, memory down to a MiB.
limits=$(awk -v ncpu="$ncpu" -v mem="$mem_bytes" -v n="$count" \
  -v rcpu="$reserved_cpus" -v rmem="$reserved_mem_gb" 'BEGIN {
    cpus = int((ncpu - rcpu) / n * 10) / 10
    mem_mb = int((mem / 1048576 - rmem * 1024) / n)
    printf "%.1f %d", cpus, mem_mb
  }')
read -r cpus mem_mb <<EOF
$limits
EOF

total_gb=$(awk -v m="$mem_bytes" 'BEGIN { printf "%.1f", m / 1073741824 }')
echo "Docker engine: $ncpu CPUs, $total_gb GB memory"
echo "reserved:      $reserved_cpus CPUs, $reserved_mem_gb GB memory"
echo "runners:       $count"

if awk -v c="$cpus" -v m="$mem_mb" 'BEGIN { exit !(c < 0.5 || m < 1024) }'; then
  echo "that leaves $cpus CPUs and $mem_mb MB per runner, too little to run jobs:" >&2
  echo "use fewer runners, reserve less, or give Docker more resources" >&2
  exit 1
fi

if [ -n "$count_arg" ]; then
  env_set RUNNER_COUNT "$count"
fi
env_set RUNNER_CPUS "$cpus"
env_set RUNNER_MEMORY "${mem_mb}m"

echo "per runner:    $cpus CPUs, $mem_mb MB memory (written to $env_file)"
if [ "$mem_mb" -lt 3072 ]; then
  echo "warning: a job running a local Supabase stack needs about 3 GB; with less it may be OOM-killed (exit code 137)" >&2
fi
echo "apply with: docker compose up -d"
