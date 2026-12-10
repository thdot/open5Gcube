#! /bin/bash
# Build, push and pull the o5gc images, clean up Docker; make calls it.
#
# Usage:
#   docker.sh build -m MODULE -p PROJECT [-i IMAGE] [-a ARG=VALUE]...
#             [-t TARGET] [-v VERSION]... [--version-arg ARG] [-h HOST]
#       build modules/MODULE/docker/PROJECT/[IMAGE.]Dockerfile as
#       o5gc/PROJECT[-IMAGE]:VERSION (default: latest), on HOST via ssh;
#       --version-arg passes ARG=VERSION, except for latest; PROJECT and
#       IMAGE may be make targets: docker-build-PROJECT[-IMAGE]
#   docker.sh push IMAGE...
#       push all tags of o5gc/IMAGE to O5GC_REGISTRY
#   docker.sh pull [-h HOST] IMAGE:TAG...
#       pull O5GC_REGISTRY/IMAGE:TAG as o5gc/IMAGE:TAG, on HOST via ssh
#   docker.sh cleanup [HOST]
#   docker.sh builder-cleanup [HOST]
#   docker.sh purge-old-images
#   docker.sh purge-all-images
#
# Environment: O5GC_REGISTRY (none: no registry), DOCKER_BUILD_CACHE (registry
# to update the build cache in), DOCKER_BUILD_NO_CACHE, OCI_IMG_SOURCE

set -euo pipefail

BASE_DIR=$(realpath "$(dirname "$(realpath "$0")")/..")
OCI_IMG_KEY=org.opencontainers.image
OCI_IMG_SOURCE=${OCI_IMG_SOURCE:-https://github.com/open5Gcube/open5Gcube}
REGISTRY=${O5GC_REGISTRY:-none}

run() { echo "+ $*"; "$@"; }
usage() { sed -n '2,/^$/s/^# \?//p' "$0"; exit 1; }
on_host() { [ "${1:-localhost}" = localhost ] || export DOCKER_HOST=ssh://$1; }
image_version() { docker run --rm --entrypoint cat "$1" /etc/image_version; }
need_registry() {
    [ "${REGISTRY}" != none ] || { echo "O5GC_REGISTRY=none: no registry" >&2;
                                   exit 1; }
}

build() {
    local opts module='' project='' image='' args=() versions=() version_arg=''
    opts=$(getopt -o m:p:i:a:t:v:h: -l module:,project:,image:,arg:,target:   \
        -l version:,version-arg:,host: -- "$@") || usage
    eval set -- "${opts}"
    while [ "$1" != -- ]; do
        case $1 in
        -m|--module) module=$2 ;;
        -p|--project) project=${2#docker-build-} ;;
        -i|--image) image=$2 ;;
        -a|--arg) args+=(--build-arg "$2") ;;
        -t|--target) args+=(--target "$2") ;;
        -v|--version) versions+=("$2") ;;
        --version-arg) version_arg=$2 ;;
        -h|--host) on_host "$2" ;;
        esac
        shift 2
    done
    [ -n "${module}" ] && [ -n "${project}" ] || usage
    image=${image#"docker-build-${project}-"}
    local name=${project//\//-}${image:+-${image}}

    cd "${BASE_DIR}/modules/${module}/docker/${project}"
    local version
    for version in "${versions[@]:-latest}"; do
        build_version "${version}"
    done
    docker image ls --format table "o5gc/${name}"
}

build_version() {  # <version>, with the variables of build
    local tag=o5gc/${name}:$1 version_args=() image_version
    if [ -n "${version_arg}" ] && [ "$1" != latest ]; then
        version_args=(--build-arg "${version_arg}=$1")
    fi
    # build on the cache of the published images; DOCKER_BUILD_CACHE (images
    # workflow) also updates it, as image manifest: the workflow deletes the
    # untagged manifests of an index
    local cache=${DOCKER_BUILD_CACHE:-${REGISTRY}}
    local cache_ref=type=registry,ref=${cache}/${name}:buildcache-$1
    [ "${cache}" = none ] || version_args+=(--cache-from "${cache_ref}")
    [ -z "${DOCKER_BUILD_CACHE:-}" ] || version_args+=(--cache-to
        "${cache_ref},mode=max,image-manifest=true,ignore-error=true")
    [ "${DOCKER_BUILD_NO_CACHE:-0}" != 1 ] || version_args+=(--no-cache)

    # the proxy build args take their value from the environment, if set
    run docker build --tag "${tag}" "${args[@]}" "${version_args[@]}"         \
        --build-arg http_proxy --build-arg https_proxy                        \
        --sbom false --provenance false                                       \
        --label "${OCI_IMG_KEY}.created=$(date --rfc-3339=seconds)"           \
        --label "${OCI_IMG_KEY}.source=${OCI_IMG_SOURCE}"                     \
        --add-host "o5gc-build-cacher:${DOCKER_HOST_BRIDGE}"                  \
        --file "${image:+${image}.}Dockerfile" .
    image_version=$(image_version "${tag}")
    echo "FROM ${tag}" | docker build --quiet --tag "${tag}"                  \
        --sbom false --provenance false                                       \
        --label "${OCI_IMG_KEY}.version=${image_version}" -
    run docker tag "${tag}" "o5gc/${name}:${image_version}"
}

push() {
    local image tag ref try
    need_registry
    for image; do
        for tag in $(docker image ls "o5gc/${image}" --format '{{.Tag}}'      \
                | grep -vx '<none>'); do
            ref=${REGISTRY}/${image}:${tag}
            docker tag "o5gc/${image}:${tag}" "${ref}"
            # retry: ghcr.io sometimes fails with "unknown blob"
            for try in 1 2 3; do
                run docker push --quiet "${ref}" && break
                [ "${try}" != 3 ] || exit 1
                echo "push failed, retrying (${try}/3)"; sleep 10
            done
            docker image rm "${ref}" >/dev/null
        done
    done
}

pull() {
    local opt OPTIND image_tag ref version missing=()
    while getopts h: opt; do
        case ${opt} in
        h) on_host "${OPTARG}" ;;
        *) usage ;;
        esac
    done
    shift $((OPTIND - 1))
    need_registry
    for image_tag; do
        ref=${REGISTRY}/${image_tag}
        if ! { run docker pull "${ref}"                                       \
                && docker tag "${ref}" "o5gc/${image_tag}"                    \
                && docker image rm "${ref}" >/dev/null                        \
                && version=$(image_version "o5gc/${image_tag}")               \
                && docker tag "o5gc/${image_tag}"                             \
                    "o5gc/${image_tag%:*}:${version}"; }; then
            missing+=("${image_tag}")
        fi
    done
    if [ ${#missing[@]} -gt 0 ]; then
        echo "Not in ${REGISTRY}: ${missing[*]}" >&2
        exit 1
    fi
}

# the o5gc bridge network is labeled, so that it survives
cleanup() {  # [host]
    on_host "${1:-}"
    run docker container prune --force
    run docker image prune --force
    run docker volume prune --force
    run docker network prune --force --filter label!=o5gc-bridge
}

# the build cache not used within the last day
builder-cleanup() {  # [host]
    on_host "${1:-}"
    run docker builder prune --force --filter until=24h
}

# images not built, pulled or tagged within the last day; by the local tag time
# (a pulled image has the build time of CI), else by the build time
purge-old-images() {
    local img tagged old_images=() x
    echo "Old images:"
    for img in $(docker images 'o5gc/*' --format '{{.Repository}}:{{.Tag}}'   \
            | grep -v -e build-cacher -e ':<none>$'); do
        tagged=$(docker inspect "${img}"                                      \
            --format '{{.Metadata.LastTagTime.Unix}}') || continue
        if [ "${tagged}" -le 0 ]; then
            tagged=$(docker inspect "${img}" --format                         \
                "{{index .Config.Labels \"${OCI_IMG_KEY}.created\"}}")        \
                || continue
            tagged=$(date +%s -d "${tagged}") || continue
        fi
        if [ "${tagged}" -lt "$(date +%s -d '1 day ago')" ]; then
            echo "${img} tagged $(( ($(date +%s) - tagged) / 86400 )) days ago"
            old_images+=("${img}")
        fi
    done
    [ ${#old_images[@]} -gt 0 ] || return 0
    read -r -p 'Purge? [y/n] ' x
    [ "${x}" = y ] || exit 1
    docker image rm --force "${old_images[@]}"
}

purge-all-images() {
    local x
    read -r -p 'Purge all o5gc images? [y/n] ' x
    [ "${x}" = y ] || exit 1
    docker images 'o5gc/*' -q | sort -u | xargs -r docker image rm --force
}

case "${1:-}" in
build|push|pull|cleanup|builder-cleanup|purge-old-images|purge-all-images)
    "$@" ;;
*) usage ;;
esac
