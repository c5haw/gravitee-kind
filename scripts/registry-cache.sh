#!/usr/bin/env bash
# Pull-through registry caches for the kind nodes, so a recreated cluster
# pulls its ~4 GB of images from local disk instead of the internet -- and
# never hits Docker Hub's anonymous pull limit.
#
#   scripts/registry-cache.sh up <node>...   start the caches, point nodes at them
#   scripts/registry-cache.sh status         what each cache holds
#   scripts/registry-cache.sh clean          remove the caches and their data
#
# One registry:2 container per upstream, each in proxy mode, on the `kind`
# Docker network, with its data in a named volume. They outlive the cluster:
# `make down` leaves them, so the next `make up` is warm.
#
# containerd falls back to the upstream itself when a cache does not answer,
# so a stopped cache slows a pull down; it never breaks one.
set -euo pipefail

IMAGE="registry:2.8.3"
PREFIX="gravitee-kind-cache"
NETWORK="kind"

# <registry as images name it> <upstream URL the cache pulls from>
CACHES=(
  "docker.io https://registry-1.docker.io"
  "quay.io https://quay.io"
  "registry.k8s.io https://registry.k8s.io"
  "registry.istio.io https://registry.istio.io"
  "ghcr.io https://ghcr.io"
)

name() { echo "$PREFIX-${1//./-}"; }

start_caches() {
  local entry reg url n
  docker network inspect "$NETWORK" >/dev/null 2>&1 \
    || docker network create "$NETWORK" >/dev/null
  for entry in "${CACHES[@]}"; do
    read -r reg url <<<"$entry"
    n="$(name "$reg")"
    if [ -z "$(docker ps -aq --filter "name=^${n}$")" ]; then
      docker run -d --name "$n" --restart unless-stopped --network "$NETWORK" \
        -e REGISTRY_PROXY_REMOTEURL="$url" \
        -v "$n:/var/lib/registry" "$IMAGE" >/dev/null
      echo "  started  $n -> $url"
    elif [ -z "$(docker ps -q --filter "name=^${n}$")" ]; then
      docker start "$n" >/dev/null
      echo "  resumed  $n"
    fi
  done
}

# containerd reads /etc/containerd/certs.d/<registry>/hosts.toml on every
# pull (config_path is switched on in kind/cluster.yaml); no restart needed.
point_node() {
  local node="$1" entry reg url
  for entry in "${CACHES[@]}"; do
    read -r reg url <<<"$entry"
    docker exec -i "$node" sh -c "mkdir -p /etc/containerd/certs.d/$reg && cat > /etc/containerd/certs.d/$reg/hosts.toml" <<EOF
server = "$url"

[host."http://$(name "$reg"):5000"]
  capabilities = ["pull", "resolve"]
EOF
  done
}

status() {
  local entry reg url n state repos
  for entry in "${CACHES[@]}"; do
    read -r reg url <<<"$entry"
    n="$(name "$reg")"
    state="$(docker inspect -f '{{.State.Status}}' "$n" 2>/dev/null || echo absent)"
    repos="-"
    if [ "$state" = running ]; then
      repos="$(docker exec "$n" sh -c 'ls /var/lib/registry/docker/registry/v2/repositories 2>/dev/null | wc -l' | tr -d ' ') repos"
      repos="$repos, $(docker exec "$n" du -sh /var/lib/registry 2>/dev/null | cut -f1)"
    fi
    printf '  %-20s %-8s %s\n' "$reg" "$state" "$repos"
  done
}

clean() {
  local entry reg url n
  for entry in "${CACHES[@]}"; do
    read -r reg url <<<"$entry"
    n="$(name "$reg")"
    docker rm -f "$n" >/dev/null 2>&1 && echo "  removed  $n" || true
    docker volume rm "$n" >/dev/null 2>&1 || true
  done
}

case "${1:-}" in
  up)
    shift
    start_caches
    for node in "$@"; do point_node "$node"; done
    ;;
  status) status ;;
  clean) clean ;;
  *) echo "usage: $0 up <node>... | status | clean" >&2; exit 1 ;;
esac
