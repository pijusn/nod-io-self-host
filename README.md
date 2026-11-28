# nod-io-self-host

Container images for running [n8n-io/nod](https://github.com/n8n-io/nod)'s
[self-hosted deployment](https://nod.n8n.io/docs/deploy/self-host/) without
building it on the target machine.

Upstream `deployment/self-host/compose.yaml` builds **three** images locally:
`nod-server` (app + API), `nod-browser` (the sandboxed Chromium), and
`nod-workspace` (the tools/desktop sandbox). `workspace-network` is a sidecar of
the workspace container, so it reuses the `nod-workspace` image rather than
building a fourth one.

This repository pins the upstream commit, builds those three images, and pushes
them to GHCR:

```
ghcr.io/<owner>/nod-server:YYYYMMDD-<nod_sha7>
ghcr.io/<owner>/nod-browser:YYYYMMDD-<nod_sha7>
ghcr.io/<owner>/nod-workspace:YYYYMMDD-<nod_sha7>
```

`YYYYMMDD` is the UTC commit date of the pinned nod commit (not the build date,
so rebuilding a commit does not invent a new tag) and `<nod_sha7>` is the first
seven characters of that commit. Example: `20261128-4178ac0`. If you would rather
stamp the build date, pass an explicit tag:
`--tag "$(date -u +%Y%m%d)-$(cut -c1-7 nod.commit)"`.

## Files

| Path | Purpose |
| --- | --- |
| `nod.commit` | the pinned upstream commit: one 40-character SHA, plus bump notes |
| `scripts/build-images.sh` | shallow checkout, build, optional push, digest report |
| `.github/workflows/build-images.yml` | manual GitHub Actions run that does the same on a runner |
| `deploy/compose.ghcr.yaml` | compose override that swaps upstream builds for the GHCR images |

## Build and push locally

Requires `git`, Docker 23+ (with buildx) and ~20 GB free disk space for the
workspace image.

```sh
# see what would happen, no Docker needed
./scripts/build-images.sh --dry-run --push

# build into the local image store (also tagged nod-<service>:<tag>, which is
# the name upstream compose.yaml resolves through NOD_IMAGE_TAG)
./scripts/build-images.sh

# build and push to GHCR
export GHCR_TOKEN=<pat with write:packages>   # or docker login ghcr.io first
./scripts/build-images.sh --push
```

On a successful push the script writes `dist/images-<tag>.txt` (image,
reference, digest, commit, platforms) and `dist/compose-<tag>.yaml`, a ready-made
override with the tag and revision already filled in. Both files are gitignored.

Useful flags: `--commit <sha>`, `--tag <tag>`, `--owner <org>`, `--registry`,
`--platforms linux/amd64,linux/arm64` (needs `--push`), `--refresh <value>`
(rebuilds the apt layers of `nod-browser`/`nod-workspace`), `--keep` (keeps the
checkout), `--help`.

## Build in GitHub Actions

Run **Build self-host images** from the Actions tab. It reads the commit from
`nod.commit` unless you pass one, and pushes with the workflow's `GITHUB_TOKEN`
(`packages: write`). Artifacts: the digest manifest and the ready-to-use compose
override.

There is intentionally no schedule: the tag comes from the commit, so a cron
rebuild would silently overwrite an existing tag. To refresh base images or apt
packages for an unchanged commit, dispatch with a new `refresh` value.

For multi-arch images set `platforms` to `linux/amd64,linux/arm64`; QEMU is set
up automatically when the value contains `arm`.

## Deploy

On the host that will run nod:

```sh
git clone --depth 1 https://github.com/n8n-io/nod
cd nod/deployment/self-host
sh setup.sh          # creates .env, generates the secrets

# easiest: use the file the build produced
docker compose -f compose.yaml \
  -f /path/to/compose-<tag>.yaml up -d --wait --no-build

# or use the tracked override plus two variables in .env
echo "NOD_IMAGE_TAG=20261128-4178ac0" >> .env
echo "NOD_APP_VERSION=4178ac0f7e712dd3c1e392e0161aec81af8beb64" >> .env
docker compose -f compose.yaml \
  -f /path/to/nod-io-self-host/deploy/compose.ghcr.yaml up -d --wait --no-build
```

`NOD_APP_VERSION` carries the upstream source revision (upstream's own bundle
sets it and `check.mjs` verifies it). Postgres and the `runtime` (node) sidecar
keep the pinned upstream images — they are not built here.

Images are pushed as private GHCR packages by default. Either make the three
packages public or run `docker login ghcr.io` on the deployment host.

## Bumping to a new nod commit

```sh
new=<full 40-char sha from n8n-io/nod>
git -C /path/to/nod rev-parse "$new"          # confirm the SHA exists
printf '%s\n' "$new" > nod.commit             # keep the comments, edit the SHA
./scripts/build-images.sh --dry-run --push    # confirm the tag and the files exist
./scripts/build-images.sh --push
git commit -am "nod: bump to ${new:0:7}" && git push
```

A commit must be reachable from a branch or tag for the shallow fetch to work.
