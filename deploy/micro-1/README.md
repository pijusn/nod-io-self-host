# nod on micro-1

Self-contained stack for the `micro-1` node. It reproduces `nod`'s upstream
`deployment/self-host/compose.yaml` with the images published by this repository, and adds a
NetBird client container as the only way in.

Nothing publishes a port. The NetBird client joins the `server` container's network namespace, so
the mesh interface is created inside that namespace and every HTTP/HTTPS endpoint lives on the
peer's own addresses.

```
                 mesh peer
                     |
              WireGuard (wt0, created in the server netns)
                     |
   +-----------------+-----------------+
   |         nod-server netns          |
   |                                   |
   |  netbird  nod-server  nod-https   |
   |            :4310 <---  :443       |
   +-----------------+-----------------+
                     | internal bridge networks
      postgres  runtime  browser  workspace  workspace-network
```

## Requirements

- Rootful podman with the API socket at `/run/podman/podman.sock` (`virtualisation.podman.enable`
  plus `virtualisation.podman.defaultNetwork.settings.dns_enabled` on NixOS; the `runtime` service
  speaks the Docker-compatible API over that socket).
- `/dev/net/tun` on the node. NetBird needs `NET_ADMIN`, `SYS_ADMIN` and `SYS_RESOURCE`.
- `podman-compose` 1.6.0 or newer.
- Read access to the GHCR packages for the three `nod-*` images.
- A NetBird setup key for the peer you want `micro-1` to become.

## Configure

```sh
cp .env.example .env
```

| Variable | Meaning |
| --- | --- |
| `NOD_IMAGE_TAG` | Image tag produced by the build workflow, `YYYYMMDD-<nod sha7>`. |
| `NOD_APP_VERSION` | Version string the server reports. |
| `NOD_PUBLIC_URL` | Origin users open. Must be `https://` on port 443; see below. |
| `PORT` | Port the server listens on inside the namespace. Default `4310`. |
| `NOD_AUTH_TOKEN` | Signing secret for sessions. |
| `NOD_VAULT_KEY` | Encryption key for stored credentials. Changing it after first boot loses them. |
| `NOD_POSTGRES_PASSWORD` | Password for the bundled Postgres. |
| `NOD_ANALYTICS_ENABLED` | Upstream default is `false`. |
| `NOD_SERVER_MEMORY`, `NOD_BROWSER_MEMORY`, `NOD_WORKSPACE_MEMORY` | Memory ceilings. |
| `NB_SETUP_KEY` | NetBird setup key, single use unless it is marked reusable. |
| `NB_HOSTNAME` | Peer name inside the NetBird network. |
| `NB_MANAGEMENT_URL` | Management server, `https://api.netbird.io:443` for NetBird Cloud. |

Generate the secrets with `openssl rand -hex 32`.

Set `NOD_PUBLIC_URL` to the peer's NetBird DNS name, for example
`https://micro-1.netbird.cloud`, so mesh clients resolve it to the peer address without any local
hosts file. Any other `https` origin works as long as the clients resolve it to the peer.

## Deploy

```sh
podman login ghcr.io -u <github-user>
podman-compose up -d --pull always
```

Startup order is enforced by health checks: Postgres, the browser and the workspace network come up
before `server`, and `nod-https` waits for `server` to answer `/app/healthcheck.mjs`.

## TLS

`nod-https` runs Caddy with `tls internal`, so it signs with a private CA kept in the `https-data`
volume. Export it once and install it on the peers that use the instance:

```sh
podman cp nod-https:/data/caddy/pki/authorities/local/root.crt ./nod-micro-1-root.crt
```

If you would rather not distribute a CA, drop the `https` service, point `NOD_PUBLIC_URL` at
`http://<peer-ip>:4310` and open that address instead. Cookies then travel in clear text inside the
mesh.

## Verify

```sh
podman exec nod-netbird netbird status -d
podman exec nod-server node /app/healthcheck.mjs
curl --cacert nod-micro-1-root.crt https://micro-1.netbird.cloud/
```

From another mesh peer the last command must return the app shell, and `ss -ltnp` on `micro-1`
must show `:443` and `:4310` only on loopback and the mesh interface, never on the LAN address.

## Operate

- Logs: `podman logs -f nod-server`, `podman logs -f nod-netbird`.
- Upgrade: change `NOD_IMAGE_TAG` in `.env`, then `podman-compose up -d`. The tag is pinned to the
  commit that built it, so a rollback is a tag change.
- Data lives in the `server-data`, `postgres-data`, `workspace-data`, `workspace-tools`,
  `browser-data`, `netbird-state`, `https-data` and `https-config` volumes. Back up
  `postgres-data` and `server-data` together.
- `workspace` runs in `workspace-network`'s namespace, which is why the workspace container has no
  networking of its own; keep the pair together.

## Caveats

- NetBird direct connections rely on UDP hole punching through the node's outbound NAT. If a
  network blocks it, the peer falls back to the TURN relay and keeps working.
- `docker-proxy.mjs` is vendored here because the `runtime` service mounts it; it is upstream's
  file, unmodified.
- The stack was validated as a compose document, not executed on a live podman: no container
  runtime was available while writing it. `podman-compose up -d` on `micro-1` is the first real
  run.
