#!/usr/bin/env bash
# tests/fresh-cluster/pull-image.sh IMAGE - docker pull with retries. The runner's address is shared, and a registry can limit it
# for hours ("Data limit exceeded" from Amazon's public registry, run 52057224900), so more tries alone do not help. After
# PULL_TRIES tries (default 3, waiting 15s, then 30s) an official Docker image (<registry>/docker/library/NAME:TAG) is pulled from
# Docker Hub, where that copy comes from, and tagged with the name the render uses. An image the registry says does not exist
# fails at once and never falls back: a wrong reference must fail this test.
set -uo pipefail
image="${1:?usage: pull-image.sh IMAGE}"
tries="${PULL_TRIES:-3}"; first_wait="${PULL_WAIT:-15}"

pull() { # pull IMAGE: 0 pulled, 1 gave up, 2 the registry has no such image; the last message is in $out
  local i wait="${first_wait}"
  for ((i = 1; i <= tries; i++)); do
    out="$(docker pull "$1" 2>&1)" && { echo "  pulled $1 (try ${i})"; return 0; }
    out="$(tail -n 1 <<<"${out}")"
    echo "  try ${i} of ${tries} for $1: ${out}" >&2
    if grep -Eiq 'manifest unknown|not found|repository does not exist|invalid reference format' <<<"${out}"; then return 2; fi
    [ "${i}" -eq "${tries}" ] || { sleep "${wait}"; wait=$((wait * 2)); }
  done
  return 1
}

pull "${image}"; rc=$?
[ "${rc}" -ne 0 ] || exit 0
case "${rc} ${image}" in
  "1 "*/docker/library/*@*) ;;   # a digest cannot be tagged
  "1 "*/docker/library/*)
    hub="docker.io/library/${image#*/docker/library/}"
    if pull "${hub}" && docker tag "${hub}" "${image}"; then
      echo "::warning::${image} came from ${hub}: its own registry refused the runner"
      exit 0
    fi ;;
esac
echo "::error::cannot pull ${image}: ${out}"
exit 1
