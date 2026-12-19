#!/usr/bin/env bash
# next-version.sh — the version of the commit being built.
#
# Usage: next-version.sh <registry> <image> [version-file] [tag-name]
#   registry:     host, optionally with a path prefix
#   image:        registry-relative image, e.g. corewaf/waf-api
#   version-file: path to VERSION file (default: ./VERSION); holds major.minor
#   tag-name:     git tag namespace (default: the image basename)
#
# Only GitHub main gives out NEW plain (official) versions. A default branch
# anywhere that builds an officially tagged commit keeps that same number;
# everything else is labeled:
#   GitHub main                             0.1.29
#   GitHub, any other ref (and a laptop)    0.1.30-dev.g684a1bf
#   customer default branch, official tag   0.1.29
#   customer default branch, own changes    0.1.30-tp.1, -tp.2, ...
#   customer, any other branch              0.1.30-tp.dev.g684a1bf
# A labeled version counts towards the official one after the newest official
# tag in the commit's own history. "Customer" is any CI that is not GitHub; it
# must set COREWAF_VERSION_LABEL (e.g. tp).
#
# Plain and customer numbers: a tag already on the commit is reused, otherwise
# one past the highest number in the registry or the git tags.
#
# Env (optional):
#   COREWAF_VERSION_LABEL   the customer's label; required in CI outside GitHub
#   COREWAF_REGISTRY_USER / COREWAF_REGISTRY_PASSWORD
#                 basic auth for the registry token request (deploy token)
#   CI_REGISTRY_USER / CI_REGISTRY_PASSWORD
#                 used automatically when <registry> is this GitLab's own
#   GITHUB_TOKEN  used automatically when <registry> is ghcr.io
#   SECMAN_HOST   lab fallback realm when the registry advertises none
#                 (default: secman.corewaf.corero.com)
#   CI_COMMIT_SHA / GITHUB_SHA
#                 the commit being built (default: HEAD)
#   CI_REPOSITORY_URL
#                 git remote to read tags from (default: origin)
#
# Output: full version string (e.g. "0.1.42") on stdout; notes on stderr.
# Registry errors other than "image not found" fail loudly when credentials
# are present, so broken auth never silently collapses the counter. Without
# credentials (laptop) an unauthorized registry only drops its vote, as long
# as the git tags are readable.
set -euo pipefail

REGISTRY="${1:?Usage: next-version.sh <registry> <image> [version-file] [tag-name]}"
IMAGE="${2:?Usage: next-version.sh <registry> <image> [version-file] [tag-name]}"
VERSION_FILE="${3:-./VERSION}"
TAG_NAME="${4:-${IMAGE##*/}}"
BASE_VERSION=$(cat "$VERSION_FILE" 2>/dev/null || echo "0.0")

TMP=$(mktemp); ERR=$(mktemp)
trap 'rm -f "$TMP" "$ERR"' EXIT
note() { echo "next-version: $*" >&2; }

# --- who is building ----------------------------------------------------------
LABEL="${COREWAF_VERSION_LABEL:-}"
if [ -n "${GITHUB_ACTIONS:-}" ]; then
  if [ "${GITHUB_REF:-}" = "refs/heads/main" ]; then MODE=official; else MODE=dev; fi
elif [ -n "${GITLAB_CI:-}${CI_SERVER_HOST:-}" ]; then
  [[ "$LABEL" =~ ^[a-z][a-z0-9]*$ && "$LABEL" != dev ]] || {
    echo "FATAL: COREWAF_VERSION_LABEL must be set here (lowercase letters and digits, not 'dev')" >&2; exit 1; }
  if [ -n "${CI_COMMIT_BRANCH:-}" ] && [ "${CI_COMMIT_BRANCH}" = "${CI_DEFAULT_BRANCH:-}" ]; then MODE=customer; else MODE=customer-dev; fi
else
  MODE=dev
fi

COMMIT="${CI_COMMIT_SHA:-${GITHUB_SHA:-$(git rev-parse HEAD 2>/dev/null || true)}}"
TAG_REMOTE="${CI_REPOSITORY_URL:-origin}"

# The number the next official build will get, seen from this commit's history.
NEXT=""; AT_OFFICIAL=""
if [ "$MODE" != official ]; then
  if [ "$(git rev-parse --is-shallow-repository)" = true ]; then
    git fetch -q --unshallow "$TAG_REMOTE" >&2 || { echo "FATAL: cannot read the full history" >&2; exit 1; }
  fi
  git fetch -q "$TAG_REMOTE" "+refs/tags/${TAG_NAME}/*:refs/tags/${TAG_NAME}/*" >&2 || { echo "FATAL: cannot read the version tags" >&2; exit 1; }
  plain() { sed "s#^${TAG_NAME}/##" | { grep -E "^${BASE_VERSION//./\\.}\.[0-9]+$" || true; } | sed 's/.*\.//' | sort -n | tail -1; }
  AT_OFFICIAL=$(git tag --points-at "$COMMIT" --list "${TAG_NAME}/*" | plain)
  HIGHEST=$(git tag --merged "$COMMIT" --list "${TAG_NAME}/*" | plain)
  if [ -n "$HIGHEST" ]; then NEXT="${BASE_VERSION}.$((HIGHEST + 1))"; else NEXT="${BASE_VERSION}.0"; fi
fi
case "$MODE" in
  dev)          echo "${NEXT}-dev.g${COMMIT:0:7}"; exit 0 ;;
  customer-dev) echo "${NEXT}-${LABEL}.dev.g${COMMIT:0:7}"; exit 0 ;;
  customer)     if [ -n "$AT_OFFICIAL" ]; then echo "${BASE_VERSION}.${AT_OFFICIAL}"; exit 0; fi
                BASE_VERSION="${NEXT}-${LABEL}" ;;   # numbered below: <next>-<label>.N
esac

# --- registry: highest <major.minor>.N in the tag list ------------------------
# <registry> may carry a path prefix (registry.gitlab.com/group/project):
# the host answers /v2/, the prefix is part of the repository name.
REG_HOST="${REGISTRY%%/*}"
REG_PREFIX="${REGISTRY#"$REG_HOST"}"; REG_PREFIX="${REG_PREFIX#/}"
REPO="${REG_PREFIX:+${REG_PREFIX}/}${IMAGE}"

# Credentials for the token request: explicit CoreWAF registry credentials
# first; the job token only when the registry is this GitLab's own; GitHub's
# token for GHCR; anonymous otherwise (the lab's secman realm is IP-gated).
AUTH=()
if [ -n "${COREWAF_REGISTRY_USER:-}" ]; then
  AUTH=(-u "${COREWAF_REGISTRY_USER}:${COREWAF_REGISTRY_PASSWORD:-}")
elif [ -n "${CI_REGISTRY:-}" ] && [ "$REG_HOST" = "$CI_REGISTRY" ]; then
  AUTH=(-u "${CI_REGISTRY_USER}:${CI_REGISTRY_PASSWORD}")
elif [ -n "${GITHUB_TOKEN:-}" ] && [ "$REG_HOST" = "ghcr.io" ]; then
  AUTH=(-u "x:${GITHUB_TOKEN}")
fi

# Standard OCI token challenge: GET /v2/ answers 401 with
# WWW-Authenticate: Bearer realm="...",service="...". A registry that
# advertises no realm is the lab registry fronted by secman.
CHALLENGE=$(curl -sk -o /dev/null -D - "https://${REG_HOST}/v2/" | tr -d '\r')
CODE=$(printf '%s\n' "$CHALLENGE" | awk 'NR==1{print $2}')
REALM=$(printf '%s\n' "$CHALLENGE" | sed -n 's/^[Ww][Ww][Ww]-[Aa]uthenticate:.*realm="\([^"]*\)".*/\1/p' | head -1)
SERVICE=$(printf '%s\n' "$CHALLENGE" | sed -n 's/^[Ww][Ww][Ww]-[Aa]uthenticate:.*service="\([^"]*\)".*/\1/p' | head -1)

REGISTRY_OK=1
TOKEN=""
if [ "$CODE" != "200" ]; then
  if [ -z "$REALM" ]; then
    REALM="https://${SECMAN_HOST:-secman.corewaf.corero.com}/token/cicd/registry/token"
    SERVICE="$REG_HOST"
  fi
  TOKEN=$(
    curl -sfk ${AUTH[@]+"${AUTH[@]}"} "${REALM}?service=${SERVICE}&scope=repository:${REPO}:pull" \
      | jq -r '.token // .access_token // empty'
  ) || TOKEN=""
  if [ -z "$TOKEN" ]; then
    if [ ${#AUTH[@]} -gt 0 ]; then
      echo "FATAL: cannot obtain registry token from ${REALM}" >&2
      exit 1
    fi
    note "WARNING: no registry credentials and ${REALM} refused an anonymous token; ignoring the registry"
    REGISTRY_OK=0
  fi
fi

LAST_BUILD=""
if [ "$REGISTRY_OK" = 1 ]; then
  HTTP=$(curl -sk -o "$TMP" -w "%{http_code}" \
    ${TOKEN:+-H "Authorization: Bearer $TOKEN"} \
    "https://${REG_HOST}/v2/${REPO}/tags/list?n=1000")
  case "$HTTP" in
    200) TAGS=$(jq -r '.tags[]? // empty' "$TMP") ;;
    404) TAGS="" ;;
    401|403)
      if [ ${#AUTH[@]} -gt 0 ]; then
        echo "FATAL: registry returned HTTP ${HTTP} for tag list of ${IMAGE}" >&2; cat "$TMP" >&2; exit 1
      fi
      note "WARNING: registry returned HTTP ${HTTP} for ${IMAGE} without credentials; ignoring the registry"
      TAGS=""; REGISTRY_OK=0 ;;
    *)
      echo "FATAL: registry returned HTTP ${HTTP} for tag list of ${IMAGE}" >&2
      cat "$TMP" >&2
      exit 1
      ;;
  esac
  LAST_BUILD=$(
    printf '%s\n' "$TAGS" \
      | grep -E "^${BASE_VERSION//./\\.}\.[0-9]+$" \
      | sort -t. -k3 -n \
      | tail -1 \
      | awk -F. '{print $NF}' \
    || true
  )
fi

# --- git tags: the ledger shared by every CI face -----------------------------
# tag-build.sh writes <tag-name>/<version> at the built commit. Reading them
# here makes the number independent of which registry this face pushes to.
TAG_PREFIX="${TAG_NAME}/${BASE_VERSION}."
GIT_OK=0; GIT_TAGS=""
if command -v git >/dev/null 2>&1; then
  if GIT_TAGS=$(git ls-remote --tags "$TAG_REMOTE" "refs/tags/${TAG_PREFIX}*" 2>"$ERR"); then
    GIT_OK=1
  else
    note "WARNING: cannot list git tags ${TAG_PREFIX}* from ${TAG_REMOTE}: $(tr '\n' ' ' <"$ERR")"
  fi
fi
if [ "$REGISTRY_OK" = 0 ] && [ "$GIT_OK" = 0 ]; then
  echo "FATAL: neither the registry nor the git tags are readable; cannot pick a version" >&2
  exit 1
fi
# Drop peeled entries (annotated tags list twice, as <tag> and <tag>^{}).
GIT_TAGS=$(printf '%s\n' "$GIT_TAGS" | grep -vE '\^\{\}$' || true)

# 1. The commit is already versioned: reuse it (another face built it first).
if [ -n "$COMMIT" ] && [ -n "$GIT_TAGS" ]; then
  BOUND=$(
    printf '%s\n' "$GIT_TAGS" \
      | awk -v c="$COMMIT" -v p="refs/tags/${TAG_PREFIX}" '$1==c && index($2,p)==1 {print substr($2,length(p)+1)}' \
      | grep -E '^[0-9]+$' | sort -n | tail -1 || true
  )
  if [ -n "$BOUND" ]; then
    note "commit ${COMMIT:0:7} is already tagged ${TAG_PREFIX}${BOUND}; reusing it"
    echo "${BASE_VERSION}.${BOUND}"
    exit 0
  fi
fi

# 2. Otherwise one past the highest number seen anywhere.
GIT_LAST_BUILD=$(
  printf '%s\n' "$GIT_TAGS" \
    | awk '{print $2}' \
    | sed "s#refs/tags/${TAG_PREFIX}##" \
    | grep -E '^[0-9]+$' \
    | sort -n \
    | tail -1 \
  || true
)
if [ -n "$GIT_LAST_BUILD" ] && { [ -z "$LAST_BUILD" ] || [ "$GIT_LAST_BUILD" -gt "$LAST_BUILD" ]; }; then
  note "git tag ${TAG_PREFIX}${GIT_LAST_BUILD} is ahead of registry build ${LAST_BUILD:-none}; using it"
  LAST_BUILD="$GIT_LAST_BUILD"
fi

if [ -z "$LAST_BUILD" ]; then
  NEXT_BUILD=0; [ "$MODE" = official ] || NEXT_BUILD=1
else
  NEXT_BUILD=$(( LAST_BUILD + 1 ))
fi

echo "${BASE_VERSION}.${NEXT_BUILD}"
