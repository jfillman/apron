#!/usr/bin/env bash
# tests/fresh-cluster/sample.sh - the fresh-cluster test's resource sampler (I-8). run.sh starts it in the background; every
# INTERVAL seconds it appends one line to FILE: the runner's memory and load, and each kind node container's memory and CPU
# from docker (not kubectl: the API server is what goes away when a node is starved, and kind has no metrics-server).
#   sample.sh FILE [INTERVAL]          sample until killed
#   sample.sh --summary FILE           print the peaks (the workflow's diagnostics step calls this)
# Columns (tab separated): epoch, runner MemAvailable MiB, runner load1, then per kind container name=memMiB/cpu%.
set -uo pipefail
if [ "${1:-}" = "--summary" ]; then
  [ -s "${2:-}" ] || { echo "no resource samples"; exit 0; }
  awk -F'\t' '
    { n++; if (n == 1 || $2 + 0 < min + 0) min = $2; if ($3 + 0 > maxl + 0) maxl = $3
      for (i = 4; i <= NF; i++) { split($i, a, "="); split(a[2], b, "/"); mem = b[1] + 0; cpu = b[2] + 0
        if (mem > pm[a[1]]) pm[a[1]] = mem; if (cpu > pc[a[1]]) pc[a[1]] = cpu } }
    END { printf "samples: %d\n", n
          printf "runner: lowest MemAvailable %d MiB, highest 1-minute load %.1f\n", min, maxl
          for (k in pm) printf "node container %s: peak memory %d MiB, peak CPU %d%% of one core\n", k, pm[k], pc[k] }' "$2"
  exit 0
fi
FILE="${1:?sample.sh FILE [INTERVAL]}"
INTERVAL="${2:-20}"
while :; do
  avail="$(awk '/^MemAvailable:/ {printf "%d", $2 / 1024}' /proc/meminfo 2>/dev/null || echo 0)"
  load="$(cut -d' ' -f1 /proc/loadavg 2>/dev/null || echo 0)"
  nodes="$(timeout 20 docker stats --no-stream --format '{{.Name}}={{.MemUsage}}/{{.CPUPerc}}' 2>/dev/null \
    | awk -F'[=/ ]+' '{ m = $2; u = m; sub(/[A-Za-z]+/, "", m); if (u ~ /GiB/) m = m * 1024; else if (u ~ /KiB/) m = m / 1024
        c = $NF; sub(/%/, "", c); printf "\t%s=%d/%s", $1, m, c }')"
  printf '%s\t%s\t%s%s\n' "$(date +%s)" "${avail}" "${load}" "${nodes}" >>"${FILE}"
  sleep "${INTERVAL}"
done
