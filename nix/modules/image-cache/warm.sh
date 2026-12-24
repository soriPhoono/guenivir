#!/usr/bin/env bash
# Fills an image cache ahead of time, so nodes don't wait for the internet.
#
#   image-cache-warm <cache address> [image...]
#
# Without images, it takes everything the current cluster runs or could run,
# from kubectl's and talosctl's current contexts. A download that crawls is
# dropped and started again on a new connection. Images already in the cache
# are read back from it, so running it again checks them.
if [[ $# -lt 1 ]]; then
  echo "usage: image-cache-warm <cache address> [image...]" >&2
  exit 2
fi
export CACHE=$1
shift

images() {
  if [[ $# -gt 0 ]]; then
    printf '%s\n' "$@"
    return
  fi
  kubectl get pods,cronjobs,daemonsets,deployments,statefulsets -A -o json |
    # A pod's status can name an image by its bare ID, which no registry
    # knows. Its spec has the real name.
    jq -r '.. | objects | select(has("image")) | .image | strings | select(startswith("sha256:") | not)'
  # What the nodes run outside Kubernetes, and install from.
  talosctl get machineconfig -o json |
    jq -r 'select(.metadata.id == "v1alpha1") | .spec' |
    grep -oE 'image: *[^ ]+' | awk '{print $2}'
  talosctl image list --namespace system | awk 'NR > 1 && $2 !~ /^sha256:/ {print $2}'
}

manifest() { # base URL, tag or digest
  curl -fsSL --connect-timeout 10 --max-time 30 --retry 8 --retry-all-errors \
    -H "Accept: application/vnd.oci.image.index.v1+json" \
    -H "Accept: application/vnd.docker.distribution.manifest.list.v2+json" \
    -H "Accept: application/vnd.oci.image.manifest.v1+json" \
    -H "Accept: application/vnd.docker.distribution.manifest.v2+json" \
    "$1/manifests/$2"
}

# Prints the URL of every blob the image needs on linux/amd64.
blobs() { # image
  local image=$1 registry path ref port base m digest
  # Docker Hub's short names: "python:3" is docker.io/library/python:3.
  registry=${image%%/*}
  if [[ $image != */* || ($registry != *.* && $registry != *:* && $registry != localhost) ]]; then
    registry=docker.io
    path=$image
    [[ $image == */* ]] || path=library/$image
  else
    path=${image#*/}
    # docker.io/traefik is short for docker.io/library/traefik.
    [[ $registry != docker.io || $path == */* ]] || path=library/$path
  fi
  port=$(jq -r --arg r "$registry" '.[$r].port // empty' "$REGISTRIES")
  if [[ -z $port ]]; then
    echo "skipped, no cache for $registry: $image" >&2
    return 0
  fi
  if [[ $path == *@* ]]; then
    ref=${path#*@}
    path=${path%@*}
    [[ ${path##*/} != *:* ]] || path=${path%:*}
  elif [[ ${path##*/} == *:* ]]; then
    ref=${path##*:}
    path=${path%:*}
  else
    ref=latest
  fi
  base=http://$CACHE:$port/v2/$path
  m=$(manifest "$base" "$ref") || return 1
  if jq -e 'has("manifests")' <<<"$m" >/dev/null; then
    digest=$(jq -r 'first(.manifests[] | select(.platform.os == "linux" and .platform.architecture == "amd64")) | .digest' <<<"$m")
    m=$(manifest "$base" "$digest") || return 1
  fi
  jq -r --arg b "$base" '(.config, .layers[]) | "\($b)/blobs/\(.digest)"' <<<"$m"
}

blob() { # URL
  local try
  for try in {1..25}; do
    # Under 300 KB/s for 5 seconds counts as crawling.
    if curl -fsSL -o /dev/null --connect-timeout 10 --speed-limit 300000 --speed-time 5 "$1" 2>/dev/null; then
      [[ $try -eq 1 ]] || echo "needed $try tries: ${1##*/v2/}"
      return 0
    fi
    sleep 1
  done
  echo "FAILED: $1" >&2
  return 1
}
export -f blob blobs manifest

list=$(images "$@" | sort -u)
echo "$(wc -l <<<"$list") images"
failed=0
# shellcheck disable=SC2016 # expanded by the inner shell
urls=$(xargs -P 4 -I{} bash -c 'blobs "$1" || { echo "FAILED: $1" >&2; exit 1; }' _ {} <<<"$list" | sort -u) || failed=1
echo "$(wc -l <<<"$urls") layers and configs"
# shellcheck disable=SC2016 # expanded by the inner shell
xargs -P 4 -I{} bash -c 'blob "$1"' _ {} <<<"$urls" || failed=1
if [[ $failed -ne 0 ]]; then
  echo "some images aren't in the cache" >&2
  exit 1
fi
echo "every image is in the cache"
