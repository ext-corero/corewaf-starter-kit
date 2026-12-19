#!/usr/bin/env bash
# tag-build.sh — reserve the version of an image build as a git tag, the
# same way on every CI face.
#
# Usage: tag-build.sh <tag-name> <version>
#   tag-name: canonical image basename, e.g. waf-api, network-loader
#             (the same name next-version.sh was given, or derived)
#   version:  full version string from next-version.sh, e.g. 0.1.42
#
# Tag: <tag-name>/<version>, lightweight, at the commit being built. One
# namespace per image, so multi-image repos never collide. Lightweight so
# `git ls-remote` returns the commit SHA directly (annotated tags would
# return the tag object, breaking the checks below).
#
# Run it BEFORE pushing the image: the tag is the reservation. Then a lost
# race between two CI faces fails here, before any image exists:
#   - the tag exists at this commit            → no-op, exit 0
#   - the tag exists at another commit         → FATAL, never moved
#   - another <tag-name>/<major.minor>.N already points at this commit
#     (the other face reserved a different N)  → FATAL: sync the tags
#     (workspace cicd/scripts/sync-tags.sh) and re-run; next-version.sh
#     then reuses that N
#
# Where the tag goes (exactly one applies):
#   GitLab CI:      https://oauth2:${CI_PUSH_TOKEN}@${CI_SERVER_HOST}/${CI_PROJECT_PATH}.git
#   GitHub Actions: the repo over https with GITHUB_TOKEN when set (the job
#                   needs permissions: contents: write), else origin
#   elsewhere:      $COREWAF_TAG_REMOTE if set, otherwise refuse
# Commit: CI_COMMIT_SHA, else GITHUB_SHA, else HEAD.
set -euo pipefail

NAME="${1:?Usage: tag-build.sh <tag-name> <version>}"
VERSION="${2:?Usage: tag-build.sh <tag-name> <version>}"
TAG="${NAME}/${VERSION}"

# Only GitHub main gives out new plain (official) versions; elsewhere the tag
# must already be on this commit (checked below). Versions that follow from the
# commit alone (-dev.g<sha>) need no reservation.
if [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  if [ -z "${GITHUB_ACTIONS:-}" ] || [ "${GITHUB_REF:-}" != "refs/heads/main" ]; then
    MUST_EXIST=1
  fi
elif [[ "$VERSION" =~ dev\.g[0-9a-f]+$ ]]; then
  echo "${VERSION}: no tag needed"; exit 0
elif [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[a-z][a-z0-9]*\.[1-9][0-9]*$ ]]; then
  echo "FATAL: ${VERSION} is not a version this build may publish" >&2; exit 1
fi
BASE="${VERSION%.*}"

if [ -n "${CI_SERVER_HOST:-}" ] && [ -n "${CI_PROJECT_PATH:-}" ]; then
  : "${CI_PUSH_TOKEN:?CI_PUSH_TOKEN not set — cannot push git tag}"
  REMOTE="https://oauth2:${CI_PUSH_TOKEN}@${CI_SERVER_HOST}/${CI_PROJECT_PATH}.git"
  WHERE="${CI_SERVER_HOST}/${CI_PROJECT_PATH}"
elif [ -n "${GITHUB_ACTIONS:-}" ]; then
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    REMOTE="https://x-access-token:${GITHUB_TOKEN}@${GITHUB_SERVER_URL#https://}/${GITHUB_REPOSITORY}.git"
  else
    REMOTE="origin"   # the checkout's persisted credentials
  fi
  WHERE="github (${GITHUB_REPOSITORY:-origin})"
elif [ -n "${COREWAF_TAG_REMOTE:-}" ]; then
  REMOTE="$COREWAF_TAG_REMOTE"
  WHERE="$REMOTE"
else
  echo "FATAL: not in GitLab CI or GitHub Actions and COREWAF_TAG_REMOTE unset — refusing to tag" >&2
  exit 1
fi
SHA="${CI_COMMIT_SHA:-${GITHUB_SHA:-$(git rev-parse HEAD)}}"

# One ls-remote for the whole <name>/<major.minor>.* namespace.
LISTING=$(git ls-remote --tags "$REMOTE" "refs/tags/${NAME}/${BASE}.*" | grep -vE '\^\{\}$' || true)

EXISTING=$(printf '%s\n' "$LISTING" | awk -v t="refs/tags/${TAG}" '$2==t {print $1}' | head -1)
if [ -n "$EXISTING" ]; then
  if [ "$EXISTING" = "$SHA" ]; then
    echo "Tag ${TAG} already exists at ${SHA} — nothing to do"
    exit 0
  fi
  echo "FATAL: tag ${TAG} already exists at ${EXISTING}, refusing to overwrite (current SHA: ${SHA})" >&2
  exit 1
fi

if [ -n "${MUST_EXIST:-}" ]; then
  echo "FATAL: ${VERSION} is an official version and this commit does not have its tag; only GitHub main gives out new ones" >&2; exit 1
fi

SIBLING=$(printf '%s\n' "$LISTING" | awk -v s="$SHA" '$1==s {print $2}' | sed 's#^refs/tags/##' | head -1)
if [ -n "$SIBLING" ]; then
  echo "FATAL: commit ${SHA} is already versioned as ${SIBLING}; refusing to add ${TAG}." >&2
  echo "       Another CI face built it first. Sync the tags (sync-tags.sh) and re-run; next-version.sh will reuse ${SIBLING##*/}." >&2
  exit 1
fi

git tag "${TAG}" "${SHA}"
# The tag is a ledger entry, not a build request: on GitLab the push carries
# ci.skip so the server does not start a second pipeline on the tag ref (it
# would rebuild the same commit without pushing). GitHub never runs workflows
# for pushes made with the job's own GITHUB_TOKEN, so nothing is needed there.
PUSH_OPTS=()
[ -z "${CI_SERVER_HOST:-}" ] || PUSH_OPTS=(-o ci.skip)
git push ${PUSH_OPTS[@]+"${PUSH_OPTS[@]}"} "${REMOTE}" "refs/tags/${TAG}"
echo "Tagged ${TAG} → ${SHA} on ${WHERE}"
