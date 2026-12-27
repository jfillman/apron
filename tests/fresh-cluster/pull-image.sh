#!/usr/bin/env bash
# tests/fresh-cluster/pull-image.sh IMAGE - docker pull with retries: a registry that limits or drops the runner's calls gets
# PULL_TRIES tries (default 6), waiting 15s, 30s, 60s, 120s, 120s between them. An image the registry says does not exist fails at once.
set -uo pipefail
image="${1:?usage: pull-image.sh IMAGE}"
tries="${PULL_TRIES:-6}"; wait="${PULL_WAIT:-15}"
for ((i = 1; ; i++)); do
  out="$(docker pull "${image}" 2>&1)" && { echo "  pulled ${image} (try ${i})"; exit 0; }
  echo "  try ${i} of ${tries} for ${image}: $(tail -n 1 <<<"${out}")" >&2
  if grep -Eiq 'manifest unknown|not found|repository does not exist|invalid reference format' <<<"${out}"; then break; fi
  [ "${i}" -lt "${tries}" ] || break
  sleep "${wait}"; wait=$((wait * 2)); [ "${wait}" -le 120 ] || wait=120
done
echo "::error::cannot pull ${image}: $(tail -n 1 <<<"${out}")"
exit 1
