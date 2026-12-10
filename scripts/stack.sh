#! /bin/bash
# Run and stop the stacks in modules/*/stacks/; make calls it.
#
# Usage:
#   stack.sh up NAME [PROFILE...]
#   stack.sh down NAME
#   stack.sh list
#
# NAME is a stack, or a stack and one of its profiles: oai-5g-basic-ue. Without
# profiles, up starts the profiles that x-o5gc-profiles in the
# docker-compose.yaml of the stack lists. down stops all services of the stack.

set -euo pipefail

export BASE_DIR=$(realpath "$(dirname "$(realpath "$0")")/..")
ENV_DIR=${ENV_DIR:-${BASE_DIR}/var/etc}
cd "${BASE_DIR}"

usage() { sed -n '2,/^$/s/^# \?//p' "$0"; exit 1; }
# x-o5gc-profiles of a docker-compose.yaml, separated by commas
profiles() { sed -n 's/^x-o5gc-profiles: *\[\(.*\)\]/\1/p' "$1" | tr -d ' '; }

if [ "${1:-}" = list ]; then
    for file in modules/*/stacks/*/docker-compose.yaml; do
        printf '%-32s %s\n' "$(basename "$(dirname "${file}")")"              \
            "$(profiles "${file}" | tr , ' ')"
    done
    exit
fi
[ $# -ge 2 ] || usage

# NAME is STACK or STACK-PROFILE
stack=$2 profile=''
until file=$(compgen -G "modules/*/stacks/${stack}/docker-compose.yaml"); do
    [[ ${stack} == *-* ]] || { echo "Unknown stack: $2" >&2; exit 1; }
    profile=${stack##*-}${profile:+-${profile}}
    stack=${stack%-*}
done
case $1 in
up)
    profiles=$(IFS=,; echo "${*:3}")
    export COMPOSE_PROFILES=${profiles:-${profile:-$(profiles "${file}")}}
    args=(up ${DETACHED:+--detach}) ;;
down)
    [ -z "${profile}" ] || { echo "Not a stack: $2" >&2; exit 1; }
    export COMPOSE_PROFILES='*'
    args=(down) ;;
*)
    usage ;;
esac

module=${file#modules/}
export MODULE=${module%%/*} O5GC_STACK=${stack}
export ENV_FILE=${ENV_DIR}/${MODULE}/${stack}.env
MAKEFLAGS='' make --no-print-directory -s ENV_DIR="${ENV_DIR}" "${ENV_FILE}"
cd "$(dirname "${file}")"
echo "+ COMPOSE_PROFILES=${COMPOSE_PROFILES}"
set -x
docker compose --env-file="${ENV_FILE}" --file docker-compose.yaml            \
    --file "${BASE_DIR}/etc/networks.yaml" "${args[@]}"
