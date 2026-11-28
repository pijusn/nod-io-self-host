# nod on micro-1

Self-contained stack for the `micro-1` node. It reproduces `nod`'s upstream
`deployment/self-host/compose.yaml` with the images published by this repository.

One port is published, on loopback only: `127.0.0.1:${PORT}` to the `server` container. No TLS
terminator, no mesh client, no host ports. Anything that reaches the app does so through the host's
loopback, so exposing it further is a host-level decision (a reverse proxy, a mesh forwarder, an SSH
tunnel) and stays outside this file.

```
   host loopback 127.0.0.1:4310
              |
   +----------+------------------------------+
   |          nod-server :4310               |
   +----------+------------------------------+
              | internal bridge networks
   postgres  runtime  browser  workspace  workspace-network
```

## Requirements

- Rootful podman with the API socket at `/run/podman/podman.sock` (`virtualisation.podman.enable`
  plus `virtualisation.podman.defaultNetwork.settings.dns_enabled` on NixOS; the `runtime` service
  speaks the Docker-compatible API over that socket).
- `podman-compose` 1.6.0 or newer.
- Read access to the GHCR packages for the three `nod-*` images.

## Configure

```sh
cp .env.example .env
```

| Variable | Meaning |
| --- | --- |
| `NOD_IMAGE_TAG` | Image tag produced by the build workflow, `YYYYMMDD-<nod sha7>`. |
| `NOD_APP_VERSION` | Version string the server reports. |
| `NOD_PUBLIC_URL` | Origin users open. Defaults to `http://127.0.0.1:4310`. |
| `PORT` | Port the server listens on, inside the container and on host loopback. Default `4310`. |
| `NOD_AUTH_TOKEN` | Signing secret for sessions. |
| `NOD_VAULT_KEY` | Encryption key for stored credentials. Changing it after first boot loses them. |
| `NOD_POSTGRES_PASSWORD` | Password for the bundled Postgres. |
| `NOD_ANALYTICS_ENABLED` | Upstream default is `false`. |
| `NOD_SERVER_MEMORY`, `NOD_BROWSER_MEMORY`, `NOD_WORKSPACE_MEMORY` | Memory ceilings. |

Generate the secrets with `openssl rand -hex 32`.

`NOD_PUBLIC_URL` is the origin the app advertises and checks. Keep it in step with whatever address
you actually open: `http://127.0.0.1:4310` for a tunnel or loopback-only use, or the public
`http(s)://` URL if a host-level proxy sits in front.

## Deploy

```sh
podman login ghcr.io -u <github-user>
podman-compose up -d --pull always
```

Startup order is enforced by health checks: Postgres, the browser and the workspace network come up
before `server`.

## Verify

```sh
podman exec nod-server node /app/healthcheck.mjs
curl -fsS http://127.0.0.1:4310/ >/dev/null && echo up
ss -ltnp | grep -F ':4310'
```

The `ss` line must show `127.0.0.1:4310` and nothing on `0.0.0.0` or a LAN address.

## Operate

- Logs: `podman logs -f nod-server`.
- Upgrade: change `NOD_IMAGE_TAG` in `.env`, then `podman-compose up -d`. The tag is pinned to the
  commit that built it, so a rollback is a tag change.
- Data lives in the `server-data`, `postgres-data`, `workspace-data`, `workspace-tools` and
  `browser-data` volumes. Back up `postgres-data` and `server-data` together.
- `workspace` runs in `workspace-network`'s namespace, which is why the workspace container has no
  networking of its own; keep the pair together.

## Caveats

- `docker-proxy.mjs` is vendored here because the `runtime` service mounts it; it is upstream's
  file, unmodified.
- Cookies and sessions cross the network in clear text. Loopback-only is what keeps that acceptable,
  so do not publish the port on a routable address without putting TLS in front of it.
- The stack was validated as a compose document, not executed on a live podman: no container
  runtime was available while writing it. `podman-compose up -d` on `micro-1` is the first real
  run.
