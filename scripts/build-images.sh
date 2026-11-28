#!/usr/bin/env bash
#
# Build (and optionally push) the container images that n8n-io/nod needs for its
# self-hosted deployment:
#
#   nod-server     deployment/self-host/Dockerfile
#   nod-browser    Dockerfile.browser
#   nod-workspace  Dockerfile.workspace
#
# The upstream repository is fetched shallowly at one pinned commit, so the same
# inputs always produce the same tag:  <commit date, UTC YYYYMMDD>-<sha first 7>
#
# Usage:
#   ./scripts/build-images.sh --dry-run          # print what would run
#   ./scripts/build-images.sh                    # build into the local store
#   ./scripts/build-images.sh --push             # build and push to GHCR
#
# See --help for every flag. Everything can also be set through the environment.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
DEFAULT_REPO_URL="https://github.com/n8n-io/nod.git"

# "<service name>:<dockerfile path inside the nod checkout>"
IMAGES=(
  "server:deployment/self-host/Dockerfile"
  "browser:Dockerfile.browser"
  "workspace:Dockerfile.workspace"
)

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*" >&2; }
warn() { printf 'warning: %s\n' "$*" >&2; }

usage() {
  cat <<'EOF'
Build the images required by n8n-io/nod's self-hosted deployment.

Options:
  --commit SHA       nod commit to build (default: first SHA in ./nod.commit)
  --tag TAG          image tag (default: <YYYYMMDD>-<sha7>, see --tag-date)
  --tag-date WHEN    "commit" (default) = tag date from the nod commit date (UTC),
                     "build" = date the build runs. "commit" keeps tags stable.
  --registry HOST    registry host (default: ghcr.io, or $NOD_IMAGE_REGISTRY)
  --owner NAME       registry account/org (default: $NOD_IMAGE_OWNER, then the
                     origin remote of this repo, then $GITHUB_REPOSITORY_OWNER)
  --platforms LIST   comma separated, e.g. linux/amd64,linux/arm64
                     (default: linux/amd64). More than one needs --push.
  --repo-url URL     upstream repository (default: $NOD_REPO_URL)
  --refresh VALUE    cache-buster for the apt layers of nod-browser and
                     nod-workspace (default: the tag). Set a new value to rebuild
                     those layers without changing the tag.
  --push             push the images (otherwise they are loaded locally)
  --keep             keep the temporary nod checkout
  --dry-run          resolve commit/tag and print build commands, build nothing
  -h, --help         this text

Environment equivalents: NOD_COMMIT, NOD_TAG, NOD_TAG_DATE, NOD_IMAGE_REGISTRY,
NOD_IMAGE_OWNER, NOD_PLATFORMS, NOD_REPO_URL, NOD_REFRESH, NOD_BUILDER,
GHCR_TOKEN, GHCR_USERNAME.

Pushing to GHCR needs credentials. Either export GHCR_TOKEN (a PAT or the
workflow's GITHUB_TOKEN) and let the script log in, or run
`docker login ghcr.io` yourself first.
EOF
}

commit="${NOD_COMMIT:-}"
tag="${NOD_TAG:-}"
tag_date="${NOD_TAG_DATE:-commit}"
registry="${NOD_IMAGE_REGISTRY:-ghcr.io}"
owner="${NOD_IMAGE_OWNER:-}"
platforms="${NOD_PLATFORMS:-linux/amd64}"
repo_url="${NOD_REPO_URL:-$DEFAULT_REPO_URL}"
builder="${NOD_BUILDER:-nod-images}"
push=0
keep=0
dry_run=0
refresh="${NOD_REFRESH:-${NOD_RUNTIME_REFRESH:-}}"

while (($#)); do
  case "$1" in
    --commit) commit="${2:?--commit needs a value}"; shift 2 ;;
    --tag) tag="${2:?--tag needs a value}"; shift 2 ;;
    --tag-date) tag_date="${2:?--tag-date needs a value}"; shift 2 ;;
    --registry) registry="${2:?--registry needs a value}"; shift 2 ;;
    --owner) owner="${2:?--owner needs a value}"; shift 2 ;;
    --platforms) platforms="${2:?--platforms needs a value}"; shift 2 ;;
    --repo-url) repo_url="${2:?--repo-url needs a value}"; shift 2 ;;
    --refresh) refresh="${2:?--refresh needs a value}"; shift 2 ;;
    --push) push=1; shift ;;
    --keep) keep=1; shift ;;
    --dry-run) dry_run=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done

# --- resolve commit, owner, tag -------------------------------------------------

if [[ -z $commit && -f "$REPO_ROOT/nod.commit" ]]; then
  commit="$(grep -oE '[0-9a-f]{40}' "$REPO_ROOT/nod.commit" | head -n1 || true)"
fi
[[ $commit =~ ^[0-9a-f]{40}$ ]] || die "$(
  printf 'no nod commit: pass --commit or put a full 40-char SHA in %s' "$REPO_ROOT/nod.commit"
)"

if [[ -z $owner && -n "${GITHUB_REPOSITORY_OWNER:-}" ]]; then
  owner="$GITHUB_REPOSITORY_OWNER"
fi
if [[ -z $owner ]]; then
  remote_url="$(git -C "$REPO_ROOT" remote get-url origin 2>/dev/null || true)"
  owner="$(printf '%s' "$remote_url" | sed -nE 's#^.*[:/]([^/:]+)/[^/]+$#\1#p' | sed -E 's#\.git$##')"
fi
[[ -n $owner ]] || die "cannot determine registry owner: pass --owner or set NOD_IMAGE_OWNER"
owner="${owner,,}"
registry="${registry,,}"

case "$tag_date" in
  commit | build) ;;
  *) die "--tag-date must be 'commit' or 'build', got '$tag_date'" ;;
esac

if [[ $push -eq 0 && $platforms == *,* ]]; then
  die "--platforms '$platforms' needs --push: a multi-platform build cannot be loaded into the local store"
fi

# --- preflight ------------------------------------------------------------------

command -v git >/dev/null 2>&1 || die "git is required (needed for the shallow checkout)"

if [[ $dry_run -eq 1 ]]; then
  log "dry run: not checking docker, buildx or registry credentials"
else
  command -v docker >/dev/null 2>&1 || die "docker is required (https://docs.docker.com/engine/install/)"
  docker info --format '{{.ServerVersion}}' >/dev/null 2>&1 ||
    die "the docker daemon is not reachable (is Docker running? is DOCKER_HOST set?)"
  docker buildx version >/dev/null 2>&1 || die "docker buildx is required (Docker 23 or newer)"
fi

# --- shallow checkout at the pinned commit --------------------------------------

workdir="$(mktemp -d "${TMPDIR:-/tmp}/nod-images.XXXXXXXX")"
cleanup() {
  if [[ $keep -eq 0 ]]; then
    rm -rf -- "${workdir:?}"
  else
    log "kept checkout: $workdir"
  fi
}
trap - ERR
trap cleanup EXIT
trap 'cleanup; printf "error: command failed (line %s): %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

log "fetching ${repo_url}@${commit:0:7} (depth 1)"
git -C "$workdir" init --quiet
git -C "$workdir" remote add origin "$repo_url"
git -C "$workdir" -c protocol.version=2 fetch --quiet --depth 1 --no-tags origin "$commit" ||
  die "cannot fetch $commit from $repo_url (must be a commit reachable from a branch or tag)"
git -C "$workdir" -c advice.detachedHead=false checkout --quiet --detach FETCH_HEAD

actual="$(git -C "$workdir" rev-parse HEAD)"
[[ $actual == "$commit" ]] || die "checked out $actual instead of $commit"

for spec in "${IMAGES[@]}"; do
  dockerfile="${spec#*:}"
  [[ -f "$workdir/$dockerfile" ]] ||
    die "nod@${commit:0:7} has no $dockerfile - this commit is not buildable as a self-host release"
done

# --- tag ------------------------------------------------------------------------

if [[ $tag_date == build ]]; then
  stamp="$(date -u +%Y%m%d)"
else
  stamp="$(TZ=UTC git -C "$workdir" show -s --format=%cd --date=format-local:%Y%m%d "$commit")"
fi
[[ $stamp =~ ^[0-9]{8}$ ]] || die "cannot determine the commit date of $commit"

if [[ -z $tag ]]; then
  tag="${stamp}-${commit:0:7}"
elif [[ ! $tag =~ ^[0-9]{8}-[0-9a-f]{7}$ ]]; then
  warn "tag '$tag' does not follow YYYYMMDD-<sha7>"
fi

# Cache-buster for the apt layers of nod-browser and nod-workspace. Same commit ->
# same tag, so a deliberate refresh has to be asked for.
refresh="${refresh:-$tag}"

log "nod@${commit:0:7} (${stamp}) -> ${registry}/${owner}/nod-*:${tag} [${platforms}]"

# --- registry -------------------------------------------------------------------

if [[ $push -eq 1 && $dry_run -eq 0 ]]; then
  if [[ -n "${GHCR_TOKEN:-}" ]]; then
    printf '%s' "$GHCR_TOKEN" |
      docker login "$registry" --username "${GHCR_USERNAME:-$owner}" --password-stdin >/dev/null
    log "logged in to $registry as ${GHCR_USERNAME:-$owner}"
  elif ! grep -qs "\"$registry\"" "${DOCKER_CONFIG:-$HOME/.docker}/config.json"; then
    warn "no credentials found for $registry in ${DOCKER_CONFIG:-$HOME/.docker}/config.json"
    warn "log in first: echo \$TOKEN | docker login $registry -u $owner --password-stdin"
  fi
fi

if [[ $dry_run -eq 0 ]]; then
  if ! docker buildx inspect "$builder" >/dev/null 2>&1; then
    log "creating buildx builder '$builder'"
    docker buildx create --name "$builder" --driver docker-container >/dev/null
  fi
  docker buildx inspect --bootstrap "$builder" >/dev/null
fi

# --- build ----------------------------------------------------------------------

results=()
for spec in "${IMAGES[@]}"; do
  service="${spec%%:*}"
  dockerfile="${spec#*:}"
  ref="$registry/$owner/nod-$service:$tag"

  args=(
    --builder "$builder"
    --file "$workdir/$dockerfile"
    --platform "$platforms"
    --tag "$ref"
    --label "org.opencontainers.image.title=nod-$service"
    --label "org.opencontainers.image.source=https://github.com/n8n-io/nod"
    --label "org.opencontainers.image.revision=$commit"
    --label "org.opencontainers.image.version=$tag"
    --label "org.opencontainers.image.licenses=Apache-2.0"
  )
  # Also give local builds the name nod's own compose.yaml looks for, so
  # NOD_IMAGE_TAG=$tag works against the stock upstream stack without an overlay.
  if [[ $push -eq 0 ]]; then
    args+=(--tag "nod-$service:$tag")
  fi
  # browser and workspace cache their apt installs; this arg busts that cache.
  if [[ $service == browser || $service == workspace ]]; then
    args+=(--build-arg "NOD_RUNTIME_REFRESH=$refresh")
  fi
  if [[ $push -eq 1 ]]; then
    args+=(--push)
  else
    args+=(--load)
  fi

  if [[ $dry_run -eq 1 ]]; then
    printf 'docker buildx build'
    printf ' \\\n  %q' "${args[@]}"
    printf ' \\\n  %q\n\n' "$workdir"
    results+=("$service	$ref	not built (dry run)")
    continue
  fi

  log "building nod-$service"
  docker buildx build "${args[@]}" "$workdir"

  digest="local (not pushed)"
  if [[ $push -eq 1 ]]; then
    digest="$(docker buildx imagetools inspect "$ref" --raw 2>/dev/null | sha256sum | cut -d' ' -f1 || true)"
    if [[ -n $digest ]]; then
      digest="sha256:$digest"
    else
      digest="unknown (could not read back)"
      warn "could not read back the digest of $ref"
    fi
  fi
  results+=("$service	$ref	$digest")
done

# --- report ---------------------------------------------------------------------

printf '%-14s %-46s %s\n' IMAGE REFERENCE DIGEST
while IFS=$'\t' read -r service ref digest; do
  printf '%-14s %-46s %s\n' "nod-$service" "$ref" "$digest"
done <<<"$(printf '%s\n' "${results[@]}")"

if [[ $dry_run -eq 0 && $push -eq 1 ]]; then
  mkdir -p "$REPO_ROOT/dist"
  {
    printf 'image\treference\tdigest\tcommit\tplatforms\n'
    while IFS=$'\t' read -r svc ref dig; do
      printf '%s\t%s\t%s\t%s\t%s\n' "nod-$svc" "$ref" "$dig" "$commit" "$platforms"
    done <<<"$(printf '%s\n' "${results[@]}" | sort)"
  } >"$REPO_ROOT/dist/images-$tag.txt"
  log "digests written to dist/images-$tag.txt"

  pin_file="$REPO_ROOT/dist/compose-$tag.yaml"
  cat >"$pin_file" <<YAML
# Pull the nod self-host images built from nod@$commit instead of building them.
#
#   cd <nod checkout>/deployment/self-host
#   sh setup.sh                      # once, to create .env and secrets
#   docker compose -f compose.yaml -f $pin_file up -d --wait --no-build
#
# Same shape as deploy/compose.ghcr.yaml, but with the tag and revision baked in.

services:
  server:
    image: $registry/$owner/nod-server:$tag
    pull_policy: always
    environment:
      NOD_APP_VERSION: $commit
  browser:
    image: $registry/$owner/nod-browser:$tag
    pull_policy: always
  workspace:
    image: $registry/$owner/nod-workspace:$tag
    pull_policy: always
  workspace-network:
    image: $registry/$owner/nod-workspace:$tag
    pull_policy: always
YAML
  log "compose pin written to dist/compose-$tag.yaml"
fi

if [[ $dry_run -eq 1 ]]; then
  log "dry run: nothing was built or pushed (tag would be $tag)"
elif [[ $push -eq 1 ]]; then
  log "pushed tag $tag - deploy with the generated dist/compose-$tag.yaml"
else
  log "built tag $tag into the local image store (nothing pushed)"
fi
