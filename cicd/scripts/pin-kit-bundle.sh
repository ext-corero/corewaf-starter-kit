#!/usr/bin/env bash
# pin-kit-bundle.sh <bundle-dir> <out-dir> [record-file]
#
# Kit v3's bundle source names its images by tag only
# (${kit_registry}/<name>:<tag>). Each CI face builds its own images, so each
# face pins the digests IT built: this resolves every image to its linux/amd64
# manifest digest (what the kit loads and the gateway relay admits) in this
# face's registry, and writes a copy of the bundle with <name>:<tag>@<digest>.
# It also records the network-loader version the kit runs (KIT_NETWORK_LOADER,
# from v3/compose.yml) and, if asked, drafts this face's ApprovedKitVersion
# spec (images + imageDigests). The record a SITE approves is made from that
# site's registry after publish (the workspace's kit-approved-version.sh).
#
# Face: GitHub Actions -> GHCR (ghcr.io/ext-corero/<github path>); GitLab CI ->
# ${REGISTRY}/<gitlab path>; KIT_FACE=github|gitlab overrides. KIT_GITHUB_BASE
# reads the GitHub face's images from the ECR twin (the same pushes, so the same
# digests) where GHCR's private packages are not readable. Upstream images
# (alloy, valkey) come from their public source on every face.
# Registry auth: whatever skopeo finds (docker login, or SKOPEO_AUTHFILE).
set -euo pipefail

SRC="${1:?usage: pin-kit-bundle.sh <bundle-dir> <out-dir> [record-file]}"
OUT="${2:?usage: pin-kit-bundle.sh <bundle-dir> <out-dir> [record-file]}"
RECORD="${3:-}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MAP="${ROOT}/cicd/kit-images.json"
COMPOSE="${ROOT}/v3/compose.yml"

FACE="${KIT_FACE:-}"
if [ -z "$FACE" ]; then
    if [ -n "${GITLAB_CI:-}" ]; then FACE=gitlab; elif [ -n "${GITHUB_ACTIONS:-}" ]; then FACE=github; fi
fi
case "$FACE" in
    github) BASE="${KIT_GITHUB_BASE:-ghcr.io/ext-corero}" ;;   # or its ECR twin (same builds, same digests)
    gitlab) BASE="${REGISTRY:?set REGISTRY to the registry of this CI face}" ;;
    *) echo "pin-kit-bundle: unknown CI face (set KIT_FACE=github|gitlab)" >&2; exit 1 ;;
esac

# amd64 <ref> — the linux/amd64 manifest digest of <ref> (an index's entry, or
# the manifest itself)
amd64() {
    local raw
    raw="$(skopeo inspect ${SKOPEO_AUTHFILE:+--authfile "$SKOPEO_AUTHFILE"} --raw "docker://$1")" || { echo "pin-kit-bundle: cannot read $1" >&2; return 1; }
    if jq -e '.manifests' >/dev/null 2>&1 <<<"$raw"; then
        jq -r '[.manifests[] | select(.platform.os=="linux" and .platform.architecture=="amd64")][0].digest // empty' <<<"$raw"
    else   # a single manifest: its digest is the sha256 of the exact bytes
        skopeo inspect ${SKOPEO_AUTHFILE:+--authfile "$SKOPEO_AUTHFILE"} --raw "docker://$1" | sha256sum | sed 's/^/sha256:/; s/ .*//'
    fi
}
# source <map entry json> <name> <tag> — where this face reads the image
source_ref() {
    local up gh gl
    up=$(jq -r '.upstream // empty' <<<"$1"); gh=$(jq -r '.github // empty' <<<"$1"); gl=$(jq -r '.gitlab // empty' <<<"$1")
    if [ -n "$up" ]; then echo "$up:$3"
    elif [ "$FACE" = github ]; then echo "$BASE/$gh:$3"
    else echo "$BASE/$gl:$3"; fi
}

rm -rf "$OUT"; mkdir -p "$OUT"; cp -a "$SRC"/. "$OUT"/
SVC="$OUT/service.json"
images='[]'; digests='{}'
for name in $(jq -r '.images | keys[]' "$MAP"); do
    entry=$(jq -c --arg n "$name" '.images[$n]' "$MAP")
    var=$(jq -r '.variable' <<<"$entry"); slot=$(jq -r '.slot' <<<"$entry")
    val=$(jq -r --arg v "$var" '.service.variables[$v] // empty' "$SVC")
    [ -n "$val" ] || { echo "pin-kit-bundle: $var is not in the bundle's variables" >&2; exit 1; }
    ref="${val%%@*}"                                   # drop any digest in the source
    [[ "$ref" == '${kit_registry}/'"$name":* ]] || { echo "pin-kit-bundle: $var must be \${kit_registry}/$name:<tag> (is $val)" >&2; exit 1; }
    tag="${ref##*:}"
    src=$(source_ref "$entry" "$name" "$tag")
    d=$(amd64 "$src"); [[ "$d" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "pin-kit-bundle: no linux/amd64 digest for $src" >&2; exit 1; }
    echo "pin-kit-bundle ($FACE): $var = \${kit_registry}/$name:$tag@$d  <- $src"
    jq --arg v "$var" --arg r "$ref@$d" '.service.variables[$v] = $r' "$SVC" > "$SVC.tmp" && mv "$SVC.tmp" "$SVC"
    images=$(jq -c --arg s "$slot" --arg i "$name" --arg d "$d" '. + [{slot:$s, image:$i, digest:$d}]' <<<"$images")
    digests=$(jq -c --arg s "$slot" --arg d "$d" '.[$s] = $d' <<<"$digests")
done

# the network-loader the kit runs (v3/compose.yml), recorded in the bundle
nl_tag=$(grep -m1 -oE 'waf/network-loader:[0-9][^[:space:]"}]*' "$COMPOSE" | sed 's/.*://')
[ -n "$nl_tag" ] || { echo "pin-kit-bundle: no network-loader version in $COMPOSE" >&2; exit 1; }
jq --arg t "network-loader:$nl_tag" '.service.variables.KIT_NETWORK_LOADER = $t' "$SVC" > "$SVC.tmp" && mv "$SVC.tmp" "$SVC"
echo "pin-kit-bundle ($FACE): KIT_NETWORK_LOADER = network-loader:$nl_tag"

# The draft record travels IN the bundle (kit-record.json): a site's publish
# reads it from the site's own registry, checks every digest there, and adds
# the site's bundle digest — the record that site approves.
nl=$(jq -c '.network_loader' "$MAP")
nld=$(amd64 "$(source_ref "$nl" network-loader "$nl_tag")")
[[ "$nld" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "pin-kit-bundle: no linux/amd64 digest for network-loader:$nl_tag" >&2; exit 1; }
jq -n --arg face "$FACE" --argjson images "$images" --argjson digests "$digests" --arg nls "$(jq -r .slot <<<"$nl")" --arg nld "$nld" --arg nlt "$nl_tag" \
    '{face: $face, network_loader: ("network-loader:" + $nlt), spec: {images: $images, imageDigests: ($digests | .[$nls] = $nld)}}' > "$OUT/kit-record.json"
jq '.service.files += ["kit-record.json"] | .service.files |= unique' "$SVC" > "$SVC.tmp" && mv "$SVC.tmp" "$SVC"
echo "pin-kit-bundle ($FACE): kit-record.json (draft ApprovedKitVersion spec) in the bundle"
if [ -n "$RECORD" ]; then cp "$OUT/kit-record.json" "$RECORD"; echo "pin-kit-bundle ($FACE): draft record -> $RECORD"; fi
