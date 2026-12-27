# Coder Production Scaffold

A Docker Compose–based, production-ready scaffold for self-hosting [Coder](https://coder.com)
(the self-hosted cloud development environment platform). It refines the upstream Docker install
into a deployable environment with durable Postgres persistence, environment-driven configuration,
and clear operator documentation.

Coder runs on HTTP at `:7080`. TLS termination is the responsibility of your external reverse
proxy — see [Reverse-proxy contract](#reverse-proxy-contract) below.

---

## Prerequisites

- **Docker Engine** with Compose v2 (`docker compose`, not `docker-compose`)
- **For production:** a public domain and a reverse proxy that terminates TLS and supports
  WebSocket connections. The repo ships an opt-in Caddy override with a Let's Encrypt wildcard
  certificate (see [Production: Caddy reverse proxy](#production-caddy-reverse-proxy-lets-encrypt-wildcard))

---

## Quick start

```bash
# 1. Clone and enter the repo
git clone <repo-url> && cd <repo-name>

# 2. Copy the example env file and edit it with your real values
cp .env.example .env
#    Set CODER_ACCESS_URL to your public URL (e.g. https://coder.example.com)
#    Set POSTGRES_PASSWORD to a strong password
#    Set CODER_WILDCARD_ACCESS_URL for workspace app routing (e.g. *.coder.example.com)

# 3. Start the stack
docker compose up -d

# 4. Wait for both services to become healthy
docker compose ps
#    Look for: coder (healthy) and database (healthy)

# 5. Open CODER_ACCESS_URL in your browser and complete the first-run admin setup
```

No `chown` or `mkdir` is required for the default configuration — Postgres data is stored in the
cross-platform named volume `coder_pgdata`. See
[Postgres storage](#postgres-storage-named-volume-vs-host-bind-mount) for details and for the
optional host bind mount path (Linux). Planning a new machine with a separate data volume? See
[Partitioning a new host](#partitioning-a-new-host-separate-data-volume).

---

## Partitioning a new host (separate data volume)

When you plan a new machine, keep the operating system on `/` and put all Coder data on one dedicated
filesystem mounted at `/srv/coder`. The OS can then be reinstalled or resized without touching the data, the
data volume can be snapshotted or grown on its own, and a full data disk cannot fill `/`. This section
covers both halves of the job: Docker's own storage (where the named volumes, images and container layers
live) and the `CODER_DATA_DIR` variable (the host folders this scaffold bind-mounts or writes).

### What lives where

| Data | Stored in | Lands on the data volume via |
|------|-----------|------------------------------|
| Postgres database | named volume `coder_coder_pgdata` | Docker `data-root` (or `CODER_PG_DATA_DIR` for a fresh-install bind mount) |
| Workspace homes | named volumes `coder-<workspace-id>-home` | Docker `data-root` |
| Per-owner shared Claude/Codex config | named volumes `coder-<owner-uuid>-claude` | Docker `data-root` |
| Dev-tunnel state | named volume `coder_coder_home` | Docker `data-root` |
| Images, build cache, container layers | Docker storage | `data-root` with the classic `overlay2` driver; containerd's `root` with the containerd image store |
| Database dumps | `$CODER_DATA_DIR/backups/` | `CODER_DATA_DIR` |
| S3 staging and lock | `$CODER_DATA_DIR/backups/s3-staging/` | `CODER_DATA_DIR` (`BACKUP_STAGING_DIR` wins for the staging dir) |
| BBj assets | `$CODER_DATA_DIR/bbj-assets/` | `CODER_DATA_DIR` (`BBJ_ASSETS_PATH` wins) |
| BBj download cache (`versions.json`, installer jars) | `$CODER_DATA_DIR/bbj-cache/` | `CODER_DATA_DIR` (`BBJ_CACHE_PATH` wins) |
| This repo and `.env` | wherever you cloned it | small; may stay on `/` |

No template change is needed, because every workspace volume is a Docker named volume: pointing Docker's
storage at the data volume moves all of them at once.

### Recommended layout

```text
/srv/coder/                  # one dedicated filesystem (the data volume)
├── docker/                  # Docker data-root: named volumes, and images with the classic driver
├── containerd/              # containerd root: images and layers with the containerd image store
├── backups/                 # CODER_DATA_DIR/backups: pg_dump files, s3-staging/, the lock
├── bbj-assets/              # CODER_DATA_DIR/bbj-assets: certificate.bls, playback.properties
├── bbj-cache/               # CODER_DATA_DIR/bbj-cache: versions.json, cached BBj installer jars (uid 1000)
└── postgres/                # optional: CODER_PG_DATA_DIR bind mount, fresh installs only
```

Sizing hints: `/` needs roughly 30-50 GB for the OS, the repo and logs. Size the data volume for the
workspace images plus every workspace home, and leave headroom. Put the data volume on LVM so it can grow
later (`lvextend -r -L +50G vg0/coder`, which also grows the filesystem).

### Why not `/usr`

`/usr` is, per the Filesystem Hierarchy Standard, read-only, distro-managed, shareable program data.
Package managers and OS upgrades own it, image-based and immutable distributions mount or replace it
read-only, and backup and reinstall tooling treats it as replaceable. Mutable service data such as a database
and workspace homes belongs in `/srv` (the FHS location for data served by this system) or `/var/lib`.
`scripts/check-host.sh` warns when Coder data sits under `/usr`.

### 1. Mount the data volume

```bash
# Optional LVM sketch (skip if you attach a plain disk): VG and LV names are examples
sudo pvcreate /dev/sdb
sudo vgcreate vg0 /dev/sdb
sudo lvcreate -n coder -l 100%FREE vg0

# Filesystem: ext4 (or: sudo mkfs.xfs /dev/vg0/coder)
sudo mkfs.ext4 -L coder-data /dev/vg0/coder
sudo mkdir -p /srv/coder

# Find the UUID and add the fstab line
sudo blkid /dev/vg0/coder
echo 'UUID=<uuid-from-blkid> /srv/coder ext4 defaults 0 2' | sudo tee -a /etc/fstab   # xfs: use pass 0

sudo mount -a
findmnt /srv/coder        # must show the new device, not the root device
```

Mount by UUID because device names such as `/dev/sdb` or `nvme1n1` can change between boots.
**Do not add `nofail`.** With `nofail`, a disk that fails to mount lets the boot continue, Docker then writes
into the empty `/srv/coder` directory on `/`, silently fills `/`, and hides the real data once the disk
returns. Without `nofail`, a missing data disk stops the boot at a visible emergency prompt instead.

### 2. Put Docker's storage on the data volume

Set Docker's `data-root` in `/etc/docker/daemon.json` (merge with any existing keys):

```json
{
  "data-root": "/srv/coder/docker"
}
```

**Containerd image store.** On fresh Docker Engine 29+ installs the containerd image store is the default
(`docker info -f '{{.Driver}}'` prints `overlayfs`, or `docker info -f '{{json .DriverStatus}}'` shows
`io.containerd.snapshotter.v1`). In that mode image contents and container snapshots live in containerd's
root (`/var/lib/containerd`), and `data-root` does **not** move them; only volumes and configs stay under
`data-root` (see [docs.docker.com/engine/daemon](https://docs.docker.com/engine/daemon/)). So also set the
top-level `root` in `/etc/containerd/config.toml`, keeping the file's existing `version` line:

```toml
version = 2
root = "/srv/coder/containerd"
```

Then restart and verify. This is best done before the first `docker compose up`:

```bash
sudo mkdir -p /srv/coder/docker /srv/coder/containerd
sudo systemctl restart containerd docker
docker info -f '{{.DockerRootDir}}'      # /srv/coder/docker
```

### 3. Make Docker wait for the mount

A systemd drop-in makes Docker refuse to start when the data volume is not mounted, so the failure is a
visible outage instead of data silently written to `/`:

```bash
sudo mkdir -p /etc/systemd/system/docker.service.d
printf '[Unit]\nRequiresMountsFor=/srv/coder\n' | sudo tee /etc/systemd/system/docker.service.d/10-coder-data.conf
# Same for containerd.service when you moved its root:
sudo mkdir -p /etc/systemd/system/containerd.service.d
printf '[Unit]\nRequiresMountsFor=/srv/coder\n' | sudo tee /etc/systemd/system/containerd.service.d/10-coder-data.conf
sudo systemctl daemon-reload
```

### 4. Point the scaffold at it

Set the host data location in `.env`:

```bash
CODER_DATA_DIR=/srv/coder
```

Create the folders owned by the operator user who runs the scripts and cron jobs. Keep `backups/` at mode
700 (dumps hold every secret; `backup.sh` already writes them with mode 600), and keep `bbj-assets/`
readable by the `coder` container. The BBj download cache is the one folder the `coder` container
**writes** to, so it must be owned by uid 1000 (the `coder` user in the container):

```bash
sudo install -d -o "$USER" -g "$USER" -m 700 /srv/coder/backups
sudo install -d -o "$USER" -g "$USER" -m 755 /srv/coder/bbj-assets
sudo install -d -o 1000 -g 1000 -m 755 /srv/coder/bbj-cache
```

Run the two BBj cron jobs (see [BBj / BBjServices template](#bbj--bbjservices-template)) as that user
(`ubuntu` is uid 1000 on Ubuntu EC2 AMIs) or as root, so they can write `versions.json` and delete
cached jars.

Precedence, from most to least specific:

- **BBj assets:** `BBJ_ASSETS_PATH`, then `$CODER_DATA_DIR/bbj-assets`, then `./bbj-assets`.
- **BBj download cache:** `BBJ_CACHE_PATH`, then `$CODER_DATA_DIR/bbj-cache`, then `./bbj-cache`.
- **Backups** (DB dumps, S3 lock): `$CODER_DATA_DIR/backups`, default `./backups`. There is no separate override.
- **S3 staging:** `BACKUP_STAGING_DIR`, then `$CODER_DATA_DIR/backups/s3-staging`.
- **Postgres:** `CODER_PG_DATA_DIR`, then the `coder_pgdata` named volume. `CODER_DATA_DIR` deliberately does
  not apply here.

Relative `CODER_DATA_DIR` values resolve against the repo root, matching how Compose resolves bind sources.

**`.env` files copied from the old example contain an active `BBJ_ASSETS_PATH=./bbj-assets` line. It wins over
`CODER_DATA_DIR`, so delete or comment it out** (and move the folder's contents to `$CODER_DATA_DIR/bbj-assets`).

Postgres: leave it on the named volume, which already sits on the data volume through `data-root`.
`CODER_PG_DATA_DIR=/srv/coder/postgres` (with `chown 999:999`) is for **fresh installs only**. An existing
database moves only by backup and restore, never by flipping the variable; see
[Postgres storage](#postgres-storage-named-volume-vs-host-bind-mount) and
[Backup & restore](#backup--restore).

### 5. Verify

```bash
./scripts/check-host.sh
```

It is read-only and prints one finding per line, then a verdict. Sample on a correctly partitioned host:

```text
OK: CODER_DATA_DIR /srv/coder is on its own filesystem (mount point /srv/coder, not /)
OK: Docker data-root /srv/coder/docker is on its own filesystem (mount point /srv/coder, not /)
OK: containerd root /srv/coder/containerd is on its own filesystem (mount point /srv/coder, not /)
CHECK_HOST_STATUS=ok
```

and on a host where Docker still lives on `/`:

```text
WARN: Docker data-root /var/lib/docker is on the same filesystem as / (mount point /); put it on a dedicated data volume, see README "Partitioning a new host".
CHECK_HOST_STATUS=warn
```

| Exit code | Meaning |
|-----------|---------|
| `0` | All checks OK (INFO lines allowed) |
| `1` | At least one WARN: something shares a filesystem with `/`, sits under `/usr`, or could not be checked |
| `2` | ERROR: usage error, or `CODER_DATA_DIR` does not exist (is the volume mounted?) |

`scripts/update-coder.sh` runs this check before every upgrade, warn-only: it never blocks the upgrade. On
macOS with Docker Desktop, Docker's storage is inside its VM, so the Docker paths are reported as INFO.

### Migrating an existing host

Do this on a non-critical host first. Everything is reversible until step 9.

1. Take a fresh dump and copy it off the host: `./scripts/backup.sh`.
2. Stop workspaces, then `docker compose down`.
3. Stop the daemon completely. Include the socket, or any `docker` CLI call restarts the daemon in the middle
   of the copy: `sudo systemctl stop docker.socket docker.service containerd.service`.
4. Mount the data volume (step 1 above).
5. Copy the Docker storage (trailing slashes matter). With the containerd image store, copy containerd too:

   ```bash
   sudo rsync -aHAX --numeric-ids /var/lib/docker/ /srv/coder/docker/
   sudo rsync -aHAX --numeric-ids /var/lib/containerd/ /srv/coder/containerd/   # containerd image store only
   ```

6. Copy the host folders, set `CODER_DATA_DIR=/srv/coder` in `.env` and drop the old `BBJ_ASSETS_PATH` line:

   ```bash
   rsync -a ./backups/ /srv/coder/backups/
   rsync -a ./bbj-assets/ /srv/coder/bbj-assets/
   ```

7. Write `daemon.json`, the containerd `root` and the systemd drop-ins (steps 2 and 3), then
   `sudo systemctl daemon-reload && sudo systemctl start containerd docker`.
8. Verify before deleting anything:
   - `docker info -f '{{.DockerRootDir}}'` prints `/srv/coder/docker`.
   - `docker volume ls` lists `coder_coder_pgdata` and the `coder-...-home` volumes, and `docker image ls`
     lists the workspace images.
   - `docker compose up -d` brings both services healthy; sign in, start a workspace and check its files.
   - `./scripts/check-host.sh` exits 0.
9. Only then rename the old directories (`sudo mv /var/lib/docker /var/lib/docker.pre-migration`, likewise
   containerd), keep them for a few days, then delete them.

**Rollback:** stop Docker (`docker.socket`, `docker.service`, `containerd.service`), remove the `data-root`
and containerd `root` settings, move the old directories back to their original names, and start Docker again.

---

## Postgres storage: named volume vs host bind mount

### Default: named volume `coder_pgdata` (recommended)

By default, Postgres data lives in the Docker named volume `coder_pgdata`. This:

- Works on macOS, Windows, and Linux Docker Desktop with no extra setup
- Survives `docker compose down && docker compose up -d` (data is not lost on container recreation)
- Is the correct storage backend for the `pg_dump`-based backup strategy in Phase 2 —
  `pg_dump` is transparent to the storage backend

No `mkdir` or `chown` is needed. The named volume is created automatically on `docker compose up`.

### Optional: host bind mount for Postgres data (Linux)

> **Linux only.** Docker Desktop on macOS and Windows uses VirtioFS for bind mounts, which
> denies the `chown` Postgres requires during initialization. Setting `CODER_PG_DATA_DIR` on
> macOS/Windows will crash-loop the `database` service.

To store Postgres data on the host filesystem (e.g., for direct file-level inspection):

1. Uncomment and set `CODER_PG_DATA_DIR` in your `.env`:

   ```bash
   CODER_PG_DATA_DIR=./data/postgres
   ```

2. Pre-create the directory and set ownership **before** the first `docker compose up`:

   ```bash
   mkdir -p ./data/postgres
   sudo chown -R 999:999 ./data/postgres
   ```

3. Then bring up the stack:

   ```bash
   docker compose up -d
   ```

**Failure symptom if you skip the `chown` step:** The `database` service exits immediately. Run
`docker compose logs database` and you will see:

```
chown: changing ownership of '/var/lib/postgresql/data': Permission denied
```

The database never becomes healthy, so the `coder` service — which waits for
`condition: service_healthy` on `database` — never starts.

---

## First-admin bootstrap

Once both services show `(healthy)` in `docker compose ps`:

1. Open `CODER_ACCESS_URL` in your browser.
2. Complete the built-in first-run screen to create the initial admin account.

No environment variable is needed for the admin account — `CODER_FIRST_USER_*` vars are
intentionally absent from `.env.example`. The admin password lives only in your browser session.

**Start ordering is automatic.** The `depends_on: condition: service_healthy` directive in
`compose.yaml` ensures Coder only starts after Postgres passes its `pg_isready` healthcheck. No
manual DB-first start dance is required on `docker compose up`.

> **On host reboot:** Docker Engine restarts all services with `restart: unless-stopped`
> independently. Coder retries its database connection until Postgres is ready, so the stack
> self-heals after a reboot even if Postgres and Coder start simultaneously.

### Google-only sign-in (disable password login)

To make Google (OIDC) the only way in, do it in this order:

1. Create the first admin on the setup screen (a password account).
2. Set the `CODER_OIDC_*` values in `.env`. `CODER_OIDC_EMAIL_DOMAIN=basis.cloud` restricts sign-in
   to that email domain, enforced by Coder itself. Apply with `docker compose up -d coder`.
3. Sign in with a Google account, then promote that user to **Owner** (Users, as the bootstrap
   admin).
4. Set `CODER_DISABLE_PASSWORD_AUTH=true` in `.env` and run `docker compose up -d coder`.
5. Also set `CODER_OAUTH2_GITHUB_DEFAULT_PROVIDER_ENABLE=false`: otherwise Coder's built-in default
   GitHub login stays on the login page next to Google. Optionally label the button with
   `CODER_OIDC_SIGN_IN_TEXT=Google` and `CODER_OIDC_ICON_URL=/icon/google.svg`. Check with
   `curl https://<host>/api/v2/users/authmethods`: only `oidc` should be enabled.

In Coder v2.39.7 this setting applies to **all users, including owners** (the `--disable-password-auth`
help text says to ensure an owner can sign in through your identity provider before enabling it).
That is why step 3 comes first: once it is on, the bootstrap password account can no longer sign in
either.

**Break-glass (lock-out recovery), over SSH:**

```bash
# 1. Allow passwords again: set CODER_DISABLE_PASSWORD_AUTH=false in .env, then
docker compose up -d coder

# 2. If no usable owner remains, create one (prompts for username, email and password;
#    uses the container's CODER_PG_CONNECTION_URL)
docker compose exec coder coder server create-admin-user
```

Sign in with that account, fix the identity-provider problem, and set the option back to `true`.

---

## Reverse-proxy contract

Coder speaks plain HTTP on `:7080`. Your reverse proxy must satisfy all of the following
requirements for Coder to function correctly. This list is proxy-agnostic — configure any
proxy (nginx, Caddy, Traefik, HAProxy, etc.) to meet these requirements.

| Requirement | Detail |
|-------------|--------|
| **Upstream** | If the proxy is a **Compose service on the same Docker network**: use `http://coder:7080` (the service name). If the proxy runs **directly on the host** (process, not container): use `http://127.0.0.1:7080`. If the proxy runs **off-host** on a different machine: use the host IP (e.g. `http://192.168.1.10:7080`). `127.0.0.1` inside a proxy container refers to that container itself, not Coder. |
| **TLS termination** | The proxy handles HTTPS; Coder only listens on HTTP |
| **Wildcard TLS certificate** | Must cover `*.<apps-domain>` matching `CODER_WILDCARD_ACCESS_URL` (e.g. `*.coder.example.com`) |
| **`Host` header** | Forward the original `Host` header verbatim — do not replace it with the proxy hostname |
| **WebSocket `Upgrade`/`Connection`** | Forward `Upgrade: websocket` and `Connection: upgrade` headers (required for terminal I/O and workspace agent streams) |
| **DERP `Upgrade` passthrough** | Do not strip unrecognized `Upgrade` values — Coder uses `Upgrade: derp` for its relay protocol |
| **Response buffering** | Disable response buffering (nginx: `proxy_buffering off`) — required for terminal and log streaming |
| **`X-Forwarded-For`** | Set to `$remote_addr` / `$proxy_add_x_forwarded_for` |
| **`X-Forwarded-Proto`** | Set to `https` so Coder knows the external scheme |

> **Hard requirement:** Any proxy in front of Coder **must** support WebSocket connections.
> Standard HTTP-only proxies (without WebSocket passthrough) will break workspace terminal
> access and the DERP relay. Signs of a misconfigured proxy: terminals open and immediately
> close; log streaming shows no output.

The repo ships an opt-in **Caddy** override (`compose.caddy.yaml` + `proxy/caddy/`) that satisfies every
row of the table above; see
[Production: Caddy reverse proxy](#production-caddy-reverse-proxy-lets-encrypt-wildcard). The
**Apache** vhost under [Subdomain apps](#subdomain-apps-shareable-links) remains as a template for
hosts that already run Apache. For nginx/Traefik, satisfy the requirements above.

---

## Subdomain apps (shareable links)

By default Coder serves workspace apps under a **path prefix**
(`…/apps/<app>/proxy/<port>/`). Apps that emit **absolute** URLs — most Spring Boot / webforJ
servers and many SPA dev servers — break under a path prefix, because the prefix is missing from
those `/assets/app.js`-style references. **Subdomain apps** fix this by serving each app at the
**root** of its own hostname, so absolute URLs resolve correctly and links are shareable.

Enable it by setting both variables in `.env`, then `docker compose up -d`:

```bash
CODER_ACCESS_URL=https://coder.example.com
CODER_WILDCARD_ACCESS_URL=*.coder.example.com   # dedicated subdomain — NOT a top-level domain
```

`compose.yaml` already forwards both variables to the server, so no Compose edit is needed. Coder
then generates app URLs like
`https://8080--main--my-workspace--stephanwald.coder.example.com/`.

> Use a **dedicated** wildcard (`*.coder.example.com`), never `*.example.com`: browsers reject
> cookies scoped to a parent domain that hosts other apps.

### Local testing on macOS (no real domain)

Subdomain apps need a wildcard hostname that resolves for **both** your Mac browser **and** the
workspace container. `127.0.0.1` won't work — inside the container it is the container's own
loopback. Use your Mac's **LAN IP** via the free wildcard-DNS service `nip.io` (any
`*.<ip>.nip.io` resolves to `<ip>`):

```bash
# Find your LAN IP (e.g. 192.168.1.50)
ipconfig getifaddr en0

# In .env — substitute your dashed LAN IP; keep :7080 on both
CODER_ACCESS_URL=http://192-168-1-50.nip.io:7080
CODER_WILDCARD_ACCESS_URL=*.192-168-1-50.nip.io:7080

docker compose up -d
```

The LAN IP is reachable from both the browser and the workspace container, and it sidesteps the
template's `127.0.0.1 → host.docker.internal` rewrite (which only triggers on a literal loopback
access URL). Plain HTTP is fine for local testing. Swap in your real domain when you move behind
the proxy — the mechanism is identical.

> If your LAN IP changes (DHCP), update both values and re-run `docker compose up -d`.

### Production: Caddy reverse proxy (Let's Encrypt wildcard)

The recommended production path. An opt-in Compose override adds a Caddy service that terminates
TLS with a Let's Encrypt certificate covering the apex host **and** `*.` apps domain (obtained via
Route 53 DNS-01), and proxies to `coder:7080` with response buffering off and WebSocket/DERP
upgrades intact. Satisfies the [reverse-proxy contract](#reverse-proxy-contract).

**What ships**

| File | Purpose |
|------|---------|
| `compose.caddy.yaml` | Compose merge file: the `caddy` service, plus Coder published on `127.0.0.1:7080` only (the base `7080:7080` list is replaced with `!override`) |
| `proxy/caddy/Dockerfile` | Pinned xcaddy build: Caddy 2.11.9 + `caddy-dns/route53` v1.6.3, built locally as `coder-caddy:2.11.9-route53` |
| `proxy/caddy/Caddyfile` | Apex + wildcard site, DNS-01 via Route 53, `reverse_proxy coder:7080` with `flush_interval -1` |

Needs Docker Compose v2.24.4 or newer (for the `!override` tag).

Building the Caddy image (`pull_policy: build`) also needs **buildx 0.17 or newer**; otherwise
Compose fails with `compose build requires buildx 0.17.0 or later`. Amazon Linux 2023's `docker`
package ships buildx 0.12, so install a current release from
[docker/buildx](https://github.com/docker/buildx/releases) (verify its checksum) as
`/usr/local/lib/docker/cli-plugins/docker-buildx` (mode 0755), then check `docker buildx version`.

**Prerequisites**

- **DNS:** A/AAAA records for the apex host (e.g. `coder.example.com`) and the wildcard
  (`*.coder.example.com`) pointing at the host. Use an Elastic IP so the address survives
  stop/start.
- **Security group:** inbound 80/tcp and 443/tcp, plus 443/udp optionally for HTTP/3. Workspaces
  reach `CODER_ACCESS_URL` through the host's public address, so if 443 is restricted by source,
  the host's own public IP must be allowed too.
- **IAM user for Route 53:** a dedicated IAM user with the minimal policy from `.env.example`
  (TXT records named `_acme-challenge.*` in one hosted zone only). Extract the policy JSON, fill in
  the hosted zone ID, attach it to the user and create an access key (manual console steps):

  ```bash
  sed -n '/^# BEGIN caddy-route53-iam-policy$/,/^# END caddy-route53-iam-policy$/p' .env.example \
    | sed '1d;$d' | sed 's/^# \{0,1\}//' > route53-policy.json
  # edit route53-policy.json: replace REPLACE_WITH_HOSTED_ZONE_ID (twice), then delete the file
  # after creating the IAM policy
  ```

**`.env` settings**

```bash
COMPOSE_FILE=compose.yaml:compose.caddy.yaml
CODER_ACCESS_URL=https://coder.example.com
CODER_WILDCARD_ACCESS_URL=*.coder.example.com
CODER_DOMAIN=coder.example.com
CADDY_ACME_EMAIL=ops@example.com
CADDY_ROUTE53_ACCESS_KEY_ID=AKIA...
CADDY_ROUTE53_SECRET_ACCESS_KEY=...
# Google OAuth client redirect URI (Google Cloud Console):
#   https://coder.example.com/api/v2/users/oidc/callback
```

`COMPOSE_FILE` in `.env` makes every `docker compose` call in the repo, the scripts in `scripts/`
included, use the override.

**Start**

```bash
docker compose up -d --build
```

**Verify**

```bash
docker compose ps                       # caddy up, coder healthy
docker compose logs caddy               # certificates obtained for both names
curl -I https://coder.example.com
openssl s_client -connect coder.example.com:443 -servername test.coder.example.com </dev/null 2>/dev/null \
  | openssl x509 -noout -ext subjectAltName    # lists DNS:*.coder.example.com
docker compose port coder 7080          # prints 127.0.0.1:7080
```

**Operations notes**

- Caddyfile edits apply on `docker compose up -d`: the caddy service has `pull_policy: build`, so
  it is rebuilt from cache. `docker compose pull` skips the caddy image (it is local-only).
- Never delete the `caddy_data` volume: it holds the certificates and the ACME account, and Let's
  Encrypt rate limits apply to re-issuance.
- The Route 53 credentials reach the caddy container as environment variables only and never
  enter Caddy's saved config.
- To upgrade Caddy, bump both tags in `proxy/caddy/Dockerfile` and the image tag in
  `compose.caddy.yaml`; keep the route53 module at v1.6 or newer for Caddy 2.10+.

### Production: Apache reverse proxy

Apache must terminate a **wildcard** TLS certificate and forward the original `Host` header so
Coder can route app subdomains. This vhost satisfies the
[reverse-proxy contract](#reverse-proxy-contract):

```apache
# Enable modules: a2enmod proxy proxy_http ssl headers
# Requires Apache >= 2.4.47 for `upgrade=any` (forwards WebSocket *and* DERP in one directive).

<VirtualHost *:443>
    ServerName  coder.example.com
    ServerAlias *.coder.example.com          # wildcard — workspace app subdomains

    SSLEngine on
    # Certificate MUST cover *.coder.example.com (Let's Encrypt wildcard via DNS-01)
    SSLCertificateFile    /etc/letsencrypt/live/coder.example.com/fullchain.pem
    SSLCertificateKeyFile /etc/letsencrypt/live/coder.example.com/privkey.pem

    ProxyPreserveHost On                      # forward Host verbatim (app subdomain routing)
    RequestHeader set X-Forwarded-Proto "https"

    ProxyRequests Off
    # upgrade=any forwards WebSocket *and* Coder's `Upgrade: derp` relay protocol.
    ProxyPass        / http://127.0.0.1:7080/ upgrade=any
    ProxyPassReverse / http://127.0.0.1:7080/
</VirtualHost>

# Redirect HTTP → HTTPS, preserving the (possibly wildcard) host
<VirtualHost *:80>
    ServerName  coder.example.com
    ServerAlias *.coder.example.com
    RewriteEngine On
    RewriteRule ^ https://%{HTTP_HOST}%{REQUEST_URI} [L,R=301]
</VirtualHost>
```

Also required in production:

- **DNS:** an `A`/`AAAA` record for `coder.example.com` **and** a wildcard `*.coder.example.com`,
  both pointing at the proxy host.
- **Upstream address:** `http://127.0.0.1:7080` assumes Apache runs on the **same host** as the
  stack (Compose publishes `7080` on the host). If Apache runs in a container on the Compose
  network instead, use `http://coder:7080`.
- On Apache **< 2.4.47**, replace `upgrade=any` with `mod_proxy_wstunnel` rewrite rules
  (`a2enmod proxy_wstunnel rewrite`) that `[P]`-proxy `Upgrade: websocket` requests to
  `ws://127.0.0.1:7080/` — but the DERP relay needs the newer `upgrade=any`, so prefer upgrading
  Apache.

> **First-class app links:** once the wildcard is set, the existing app buttons (VS Code, etc.)
> automatically switch to subdomain URLs. To give your **own** server (e.g. a webforJ app on
> `8080`) its own subdomain button, add a `coder_app` with `subdomain = true` to the template
> rather than tunneling through code-server's `/proxy/<port>/`.

---

## Upgrading from the quickstart

The upstream Docker quickstart uses the named volume `coder_coder_data`. This scaffold uses
`coder_pgdata` (and optionally a host bind mount via `CODER_PG_DATA_DIR`).

**Fresh install:** No migration needed — bring up the stack and complete first-run.

**Existing quickstart data migration (named volume → named volume):**

Use a logical dump/restore — this is safe across **any** Postgres major version (including when
the old quickstart ran Postgres 16 and this scaffold uses postgres:17). Raw PGDATA file copies
only work when both source and destination run the **same Postgres major version**, and postgres:17
will refuse to start on data from an older cluster.

**Safe path (works across Postgres majors):**

```bash
# 1. While the OLD quickstart stack is still running, dump logically:
docker compose exec -T database \
  pg_dump -U "${POSTGRES_USER:-coder}" -Fc "${POSTGRES_DB:-coder}" > coder-migrate.dump

# 2. Bring up the NEW scaffold stack (fresh postgres:17 — data is empty):
docker compose up -d

# 3. Wait for the database service to become healthy, then restore:
docker compose exec -T database \
  pg_restore -U "${POSTGRES_USER:-coder}" -d "${POSTGRES_DB:-coder}" \
  --clean --if-exists < coder-migrate.dump
```

No admin account re-creation is needed — the dump includes all users, templates, and workspace
metadata. Adjust `-U` and `-d` flags to match your old `POSTGRES_USER` / `POSTGRES_DB` values.

**Same-major shortcut (Postgres 17 → 17 only):**

If you can verify the old quickstart also ran postgres:17 (check with
`docker run --rm -v coder_coder_data:/d alpine cat /d/PG_VERSION`), you may use the faster raw
file copy instead:

```bash
# Only valid when source PGDATA was written by the SAME Postgres major (17).
# postgres:17 will refuse to start on data from Postgres 16 or earlier.
# Compose prefixes the top-level volume key coder_pgdata with the project name
# (coder), so the real Docker volume name is coder_coder_pgdata (double coder_).
docker run --rm \
  -v coder_coder_data:/from \
  -v coder_coder_pgdata:/to \
  alpine sh -c 'cp -a /from/. /to/'

docker compose up -d
```

---

## Common operations

```bash
# Tail Coder server logs
docker compose logs -f coder

# Tail Postgres logs
docker compose logs -f database

# Check service health
docker compose ps

# Pull a newer image and restart
docker compose pull
docker compose up -d

# Stop the stack (data volumes are preserved)
docker compose down

# Reset the Postgres database (destructive — wipes all workspaces, users, templates)
docker compose down
docker volume rm coder_coder_pgdata

# Reset the dev tunnel URL (safe — Coder recreates it on restart)
docker volume rm coder_coder_home
```

### `coder_home` volume

The `coder_home` named volume stores the dev tunnel URL (`*.try.coder.app`). It is a quickstart
convenience — Coder recreates everything it needs on restart. You may safely remove it in
production (`docker volume rm coder_coder_home`). Setting a real `CODER_ACCESS_URL` disables
the dev tunnel entirely, making this volume unnecessary.

---

## Backup & restore

`scripts/backup.sh` and `scripts/restore.sh` provide non-interactive database backup and restore.
Both scripts read connection credentials from `.env` (`POSTGRES_USER`, `POSTGRES_PASSWORD`,
`POSTGRES_DB`) and fall back to the compose.yaml defaults if `.env` is absent.

### Taking a backup

```bash
./scripts/backup.sh
```

- Reads credentials from `.env`; no password prompt.
- Writes a timestamped dump to `./backups/coder-YYYYMMDD-HHMMSS.dump` (or
  `$CODER_DATA_DIR/backups/` when `CODER_DATA_DIR` is set; directory is created automatically; the
  default `./backups/` is already gitignored).
- Applies `chmod 600` to the dump immediately — the file contains all user data, workspace
  metadata, and tokens.
- Performs a two-step integrity check: non-zero size guard + `pg_restore --list` structural
  verification. Exits non-zero if either check fails (cron-safe).
- Prints a parseable `BACKUP_FILE=<path>` line on success for use in calling scripts.

### Restoring a backup

> **DESTRUCTIVE.** `restore.sh` runs `pg_restore --clean`, which drops all existing objects in
> the target database before recreating them from the dump. Double-check you are pointing at the
> intended stack and database before running — data not in the dump will be permanently lost.

```bash
./scripts/restore.sh ./backups/coder-YYYYMMDD-HHMMSS.dump   # or $CODER_DATA_DIR/backups/coder-...dump
```

- Validates the dump-file argument before doing anything (regular file, non-zero size).
- Stops the `coder` service before restoring, to release its database connection pool
  (avoids `pg_restore --clean` deadlocking on active connections).
- Runs `pg_restore --clean --if-exists --no-owner --no-acl` — handles both fresh-instance
  restores (no existing objects to drop) and overwrites of an existing database.
- Restarts `coder` automatically via an EXIT trap — even if the restore command fails.
  After a failed restore, inspect logs with `docker compose logs -f coder`.

### Cron and automation

Both scripts are non-interactive and return meaningful exit codes, so they are safe to wrap
in cron jobs or monitoring scripts. When calling from cron, use absolute paths:

```bash
# Example crontab entry — daily backup at 02:00 UTC
0 2 * * * /opt/coder/scripts/backup.sh >> /var/log/coder-backup.log 2>&1
```

The BBj jobs follow the same pattern (details under
[BBj / BBjServices template](#bbj--bbjservices-template)):

```bash
# BBj builds index -> versions.json, hourly (downloads no jar)
7 * * * * /opt/coder/scripts/bbj-versions.sh >> /var/log/coder-bbj-versions.log 2>&1
# BBj download cache + Docker build cache auto-purge, daily at 03:30
30 3 * * * /opt/coder/scripts/bbj-cache-cleanup.sh >> /var/log/coder-bbj-cache-cleanup.log 2>&1
```

**Backup retention/pruning** of the local `./backups/` directory (or `$CODER_DATA_DIR/backups/` when set) is out of scope — operators
prune it manually or via a separate cleanup job (deferred to QOL-02 in v2). Off-site copies in S3
expire through the bucket lifecycle rule described under
[Off-site backups to S3](#off-site-backups-to-s3-opt-in-workspaces).

### Off-site backups to S3 (opt-in workspaces)

`scripts/backup-to-s3.sh` copies the Coder database and the home volumes of workspaces that
**opted in** to an S3 bucket, encrypted on the host with [age](https://age-encryption.org) so that
neither the host nor S3 can read them. The upload credential can only **put** objects: it can never
list, download or delete them, and S3 Object Lock keeps every object for 7 days. A compromised
Coder host therefore cannot read or destroy the off-site backups.

#### Backup policy

- **Workspaces are disposable.** The default is to rebuild a workspace from its template plus
  Git. Push your work; do not rely on a workspace home as the system of record.
- **The Coder database is always included** (`BACKUP_INCLUDE_DB`, default `true`). It cannot be
  rebuilt from a template.
- **A workspace home is included only when its owner opts in**, using the "Include this
  workspace's home in backups" parameter (`backup_home`, default off). It writes the marker file
  `~/.coder-backup` at every workspace start (and removes it when the parameter is off). The
  script backs up only home volumes that hold the marker. See
  [Workspace backups and WIP auto-save](#workspace-backups-and-wip-auto-save).
- **Always skipped inside an opted-in home:** `node_modules`, `.npm`, `.m2/repository`,
  `.gradle/caches`, `target`, `build`, `dist`, `.venv`, `__pycache__`, `.pub-cache`, `.dart_tool`,
  `.cache`, and local database data directories (`pgdata`, `.pgdata`, `postgres-data`,
  `mysql-data`). Users can add GNU tar exclude patterns, one per line, to `~/.backupignore`.
- **Never backed up:** un-opted workspaces, the shared per-owner `-claude` volume, Docker images,
  and the Git repositories themselves (they live on their remotes). Unpushed Git work is covered
  by the WIP auto-save, not by this script.

#### S3 layout and manifest-last

Every run creates one folder, `s3://BUCKET/HOST_ID/RUN_ID/` (`RUN_ID` is the UTC time,
`2026-12-20T030000Z`):

| Object | Content |
|--------|---------|
| `db.dump.age` | the `scripts/backup.sh` dump (pg_dump `-Fc`), age-encrypted |
| `ws-OWNER-WORKSPACE.tar.gz.age` | one per opted-in home volume (numeric uid/gid kept), age-encrypted |
| `manifest.json` | items with bytes and sha256, `skipped_unmarked` count, failures, script version |

`manifest.json` is uploaded **last**. A folder without a manifest is an incomplete run (the host
died, or the manifest upload failed); a folder with a manifest is complete, and the manifest lists
every item that failed. Verify downloaded files against the sha256 values in the manifest.

#### AWS setup (one time, as an AWS administrator)

Set the variables once; every command below uses them. The JSON blocks contain the placeholders
`BUCKET_NAME`, `HOST_ID` and `ACCOUNT_ID`; substitute them, for example with
`sed "s/BUCKET_NAME/$BUCKET/g; s/HOST_ID/$HOST_ID/g; s/ACCOUNT_ID/$ACCOUNT_ID/g" in.json > out.json`.

```bash
export AWS_REGION=eu-central-1
export BUCKET=my-coder-backups          # globally unique bucket name
export HOST_ID=coder-prod-1             # one id per Coder host; becomes the S3 prefix
export ACCOUNT_ID=123456789012
```

**1. Create the bucket with Object Lock** (this also enables versioning). In `us-east-1` omit
`--create-bucket-configuration`.

```bash
aws s3api create-bucket --bucket "$BUCKET" --region "$AWS_REGION" \
  --create-bucket-configuration LocationConstraint="$AWS_REGION" \
  --object-lock-enabled-for-bucket
```

**2. Default retention: COMPLIANCE, 7 days.**

> **Warning: COMPLIANCE mode cannot be undone.** Nobody, not even the AWS account root user, can
> delete a locked object version or shorten its retention until the 7 days are over. If you are
> experimenting, try `"Mode":"GOVERNANCE"` first and switch to COMPLIANCE once everything works.

```bash
aws s3api put-object-lock-configuration --bucket "$BUCKET" --object-lock-configuration \
  '{"ObjectLockEnabled":"Enabled","Rule":{"DefaultRetention":{"Mode":"COMPLIANCE","Days":7}}}'
```

Default bucket retention applies to every new object version, so the writer does not need
`s3:PutObjectRetention`. The script's uploads carry a SHA256 checksum, which Object Lock requires.

**3. Block all public access.**

```bash
aws s3api put-public-access-block --bucket "$BUCKET" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
```

**4. Default encryption (SSE-S3).** This is a second layer under the client-side age encryption.

```bash
aws s3api put-bucket-encryption --bucket "$BUCKET" --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
```

**5. Lifecycle: expire old backups.** Object Lock blocks deletes for 7 days; after that, the rule
expires current objects at 30 days, removes the noncurrent versions a day later, and aborts
incomplete multipart uploads. The retention (7) must stay shorter than the expiration (30). A
rule with `Expiration.Days` also removes the expired-object delete markers automatically, so one
rule is enough. Adjust `Days` to your retention need; this replaces any cleanup script.

<!-- a1u:lifecycle -->
```json
{
  "Rules": [
    {
      "ID": "coder-backups-retention",
      "Status": "Enabled",
      "Filter": { "Prefix": "" },
      "Expiration": { "Days": 30 },
      "NoncurrentVersionExpiration": { "NoncurrentDays": 1 },
      "AbortIncompleteMultipartUpload": { "DaysAfterInitiation": 1 }
    }
  ]
}
```

```bash
aws s3api put-bucket-lifecycle-configuration --bucket "$BUCKET" --lifecycle-configuration file://lifecycle.json
```

**6. Create the per-host write-only IAM user.** One user per Coder host, named
`coder-backup-HOST_ID`. It may only create objects below its own `HOST_ID/` prefix. There is no
`s3:ListBucket`, `s3:GetObject` or `s3:DeleteObject`, which is what makes the credential useless to
an attacker who steals it from the host.

<!-- a1u:policy:backup-writer -->
```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "CoderBackupWriteOnly",
      "Effect": "Allow",
      "Action": [
        "s3:PutObject",
        "s3:AbortMultipartUpload"
      ],
      "Resource": "arn:aws:s3:::BUCKET_NAME/HOST_ID/*"
    }
  ]
}
```

```bash
aws iam create-user --user-name "coder-backup-$HOST_ID"
aws iam put-user-policy --user-name "coder-backup-$HOST_ID" \
  --policy-name coder-backup-writer --policy-document file://writer-policy.json
aws iam create-access-key --user-name "coder-backup-$HOST_ID"   # shown once
```

Put the access key into the host's `.env` (see the next steps) and run `chmod 600 .env`.

**7. (Optional, recommended) Bucket policy.** Denies any non-TLS request, and denies everything
except `PutObject` / `AbortMultipartUpload` to the `coder-backup-*` users even if someone later
attaches a broader policy to them.

<!-- a1u:policy:bucket -->
```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "DenyInsecureTransport",
      "Effect": "Deny",
      "Principal": "*",
      "Action": "s3:*",
      "Resource": [
        "arn:aws:s3:::BUCKET_NAME",
        "arn:aws:s3:::BUCKET_NAME/*"
      ],
      "Condition": { "Bool": { "aws:SecureTransport": "false" } }
    },
    {
      "Sid": "BackupWritersMayOnlyUpload",
      "Effect": "Deny",
      "Principal": "*",
      "NotAction": [
        "s3:PutObject",
        "s3:AbortMultipartUpload"
      ],
      "Resource": [
        "arn:aws:s3:::BUCKET_NAME",
        "arn:aws:s3:::BUCKET_NAME/*"
      ],
      "Condition": {
        "ArnLike": { "aws:PrincipalArn": "arn:aws:iam::ACCOUNT_ID:user/coder-backup-*" }
      }
    }
  ]
}
```

```bash
aws s3api put-bucket-policy --bucket "$BUCKET" --policy file://bucket-policy.json
```

**8. (Optional) Forbid overwriting.** The versioned, Object-Locked bucket already keeps every
earlier version, so an overwrite is not destructive. If you also want overwrites rejected,
add this statement to the bucket policy's `Statement` array. It denies a creation request that
does not carry `If-None-Match`:

<!-- a1u:policy:no-overwrite -->
```json
{
  "Sid": "DenyOverwriteByBackupWriters",
  "Effect": "Deny",
  "Principal": "*",
  "Action": "s3:PutObject",
  "Resource": "arn:aws:s3:::BUCKET_NAME/*",
  "Condition": {
    "ArnLike": { "aws:PrincipalArn": "arn:aws:iam::ACCOUNT_ID:user/coder-backup-*" },
    "Null": { "s3:if-none-match": "true" },
    "Bool": { "s3:ObjectCreationOperation": "true" }
  }
}
```

Caveat: the script sends `If-None-Match: *` on every single `put-object` (all objects up to
5 GiB). Larger files use multipart `aws s3 cp --no-overwrite`: the CLI's `CreateMultipartUpload`
and `UploadPart` calls cannot carry the header (that is why the condition is combined with
`s3:ObjectCreationOperation`), but `--no-overwrite` makes it send the header on the final
`CompleteMultipartUpload`, without any list, head or get call (verified with a server-side trace
against MinIO and `amazon/aws-cli:2.44.5`; not verified against real AWS). If the statement
rejects your multipart uploads, remove it; the Object Lock and versioning protection stays.

**9. The restore-admin identity.** Restores need list and read access that the writer must never
have. Create a separate identity, for example the user `coder-restore-admin`, and keep it **off the
Coder host** (use SSO or MFA, a laptop profile, or a break-glass role). Never name it
`coder-backup-*`: the optional bucket policy denies that pattern everything but upload.

<!-- a1u:policy:restore-admin -->
```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ListBackups",
      "Effect": "Allow",
      "Action": [
        "s3:ListBucket",
        "s3:ListBucketVersions"
      ],
      "Resource": "arn:aws:s3:::BUCKET_NAME"
    },
    {
      "Sid": "ReadBackups",
      "Effect": "Allow",
      "Action": [
        "s3:GetObject",
        "s3:GetObjectVersion"
      ],
      "Resource": "arn:aws:s3:::BUCKET_NAME/*"
    }
  ]
}
```

**Alternative on EC2: an instance role instead of an access key.** Attach the writer policy to the
instance's IAM role and set `BACKUP_AWS_USE_INSTANCE_ROLE=true` (no key in `.env`). The aws-cli
container reaches the instance metadata service through Docker's bridge network, so set the
instance's IMDSv2 `HttpPutResponseHopLimit` to at least 2
(`aws ec2 modify-instance-metadata-options --instance-id i-... --http-put-response-hop-limit 2 --http-tokens required`).
The caveat: any process on the host can then use the role, not only this script. The access-key
variant has the same exposure to anyone who can read `.env`.

#### age key handling

Generate the key pair **off the Coder host** (your laptop):

```bash
age-keygen -o coder-backup.agekey      # prints the public key "age1..."
```

- Put only the **public** key (`age1...`) into `BACKUP_AGE_RECIPIENT` in the host's `.env`. The
  script refuses a value that contains `AGE-SECRET-KEY`.
- Keep the **private** key file in **two separate safe places**, for example a password manager and
  an offline copy (encrypted USB stick, printed in a safe). **If the private key is lost, the
  backups are unrecoverable.** The host cannot decrypt anything.
- Several recipients are supported: separate the `age1...` keys with spaces, so more than one
  administrator (or a recovery key) can decrypt.

#### Configure and run

In the host's `.env` (placeholders are in `.env.example`; keep the file `chmod 600`):

```bash
BACKUP_S3_BUCKET=my-coder-backups
BACKUP_S3_REGION=eu-central-1
BACKUP_HOST_ID=coder-prod-1
BACKUP_AWS_ACCESS_KEY_ID=AKIA...
BACKUP_AWS_SECRET_ACCESS_KEY=...
BACKUP_AGE_RECIPIENT=age1...
```

```bash
./scripts/backup-to-s3.sh --dry-run   # encrypts into backups/s3-staging/RUN_ID (under $CODER_DATA_DIR when set), uploads nothing
./scripts/backup-to-s3.sh             # the real run
```

The script needs only `docker` on the host. On first use it builds a small local tools image
(`coder-backup-tools:a1u-alpine3.25.1`: Alpine with `age` and GNU `tar`) and pulls
`amazon/aws-cli:2.44.5`. Cron line (absolute paths, as for `backup.sh`):

```bash
0 3 * * * /opt/coder/scripts/backup-to-s3.sh >> /var/log/coder-backup-s3.log 2>&1
```

| Exit | Meaning |
|------|---------|
| 0 | everything uploaded |
| 1 | at least one item failed; the others and the manifest were uploaded and the manifest lists the failures |
| 2 | configuration or usage error, nothing attempted |
| 3 | run-level failure: Docker or tools unavailable, another run holds the lock, or the manifest upload failed |

The last stdout lines are `BACKUP_S3_RUN=s3://BUCKET/HOST_ID/RUN_ID/` and
`BACKUP_S3_STATUS=ok|partial|failed|dry-run`. Alert on exit codes other than 0.

#### Restore

Use the restore-admin identity on any machine that has the age private key and Docker.

**Database.** Download the run folder, verify it, decrypt, restore:

```bash
aws s3 cp --recursive "s3://$BUCKET/$HOST_ID/2026-12-20T030000Z/" ./run/
cd run && sha256sum db.dump.age && grep -A8 '"db.dump.age"' manifest.json   # compare the sha256
age -d -i ~/coder-backup.agekey -o db.dump db.dump.age
cd .. && ./scripts/restore.sh ./run/db.dump       # DESTRUCTIVE, see "Restoring a backup"
```

**A workspace home.** Create (or stop) the target workspace so its volume exists, then find the
volume by its workspace id and unpack into it:

```bash
docker volume ls --filter label=coder.workspace_id=WORKSPACE_ID     # -> coder-WORKSPACE_ID-home
age -d -i ~/coder-backup.agekey ws-alice-myws.tar.gz.age \
  | docker run --rm -i -v coder-WORKSPACE_ID-home:/dst alpine:3.25.1 \
      tar -xzpf - --numeric-owner -C /dst
```

Then start the workspace. (`--numeric-owner` keeps the original uid/gid.)

**WIP refs** are not in S3; see [Workspace backups and WIP auto-save](#workspace-backups-and-wip-auto-save).

#### Caveats

- Backups of running workspaces are **crash-consistent**, not application-consistent. A tar run
  that sees files change while reading is recorded as `ok_with_warnings` in the manifest.
- A workspace's `.casefold/project.img` (case-insensitive project filesystem image) is included as
  a sparse file; stop the workspace first if you need a consistent copy of it.
- The writer key can still upload junk below its own `HOST_ID/` prefix. This is bounded by the
  prefix and the lifecycle rule, and it cannot read or remove anything.
- The restore-admin user must not be named `coder-backup-*` (see step 9).

---

## Updating Coder

The Coder server is a **pinned, prebuilt image** (`CODER_VERSION` in `.env`, default in
`compose.yaml`). Updating is a version-pin bump followed by a pull + recreate. Your Postgres data
lives in the persistent `coder_pgdata` volume and is **not** touched — the new server runs its
database migrations automatically on first start. Only the control plane restarts briefly; running
workspaces are separate containers and keep running.

> **Stable vs mainline:** Coder ships a *stable* track (e.g. `v2.39.x`) and a *mainline* track
> (e.g. `v2.40.x`). Prefer stable in production. Never use `:latest` — it can't be rolled back.

### With the script (recommended)

`scripts/update-coder.sh` backs up the database first (aborting if the backup fails), pins the new
version in `.env`, pulls, recreates, waits for the healthcheck, then aligns the host `coder` CLI
with the new server version.

```bash
# See what you're on and what's available
./scripts/update-coder.sh --check

# Update to a specific version (backs up the DB first)
./scripts/update-coder.sh v2.39.8

# Optionally re-push templates afterwards, or preview without changing anything
./scripts/update-coder.sh v2.39.8 --push-templates
./scripts/update-coder.sh v2.39.8 --dry-run

# Skip the host CLI alignment (it's warn-only and may need sudo); useful for
# unattended runs without passwordless sudo
./scripts/update-coder.sh v2.39.8 --no-cli-update
```

Like the other scripts it is non-interactive and returns meaningful exit codes (`0` success, `1`
on bad usage / failed backup / failed pull / unhealthy server), so it is safe to wrap in
automation.

### Manually

```bash
# 1. Back up first
./scripts/backup.sh

# 2. Pin the new version in .env
#    CODER_VERSION=v2.39.8

# 3. Pull and recreate (database is unchanged)
docker compose pull coder
docker compose up -d

# 4. Confirm health and version
docker compose ps                      # coder should be (healthy)
docker compose exec coder coder version
```

### Updating the committed default

`.env` (gitignored) drives your running instance. To update the value the repo ships, also bump the
`CODER_VERSION` default in `compose.yaml` and the example in `.env.example`, then commit.

### Upgrading from v2.33 to v2.39

- **Back up first.** `update-coder.sh` does this automatically; on the manual path, run
  `./scripts/backup.sh` before pulling.
- **Expect a short outage on the first start.** The first v2.39 start runs every migration since
  v2.33, including a `connection_logs` rewrite that locks that table (about 50 seconds per 10 million
  rows). Running workspaces keep running. The migrations are forward-only, so a rollback needs the
  pre-upgrade dump (see [Rollback](#rollback)).
- **AI Gateway is off here.** Since v2.34 the AI Gateway is on by default upstream. `compose.yaml`
  pins `CODER_AI_GATEWAY_ENABLED` to `false` so nothing changes; set it to `true` in `.env` to opt in.
- **Coder Tasks were removed in v2.38.** These templates never used `coder_ai_task`, so nothing needs
  migrating.
- **Confirmation prompts.** `coder update` and `coder users edit-roles --roles` now ask for
  confirmation, so automation must pass `-y`. The repo scripts do not call them.
- **Re-push the templates.** Once the server is healthy on v2.39.7, run `./scripts/push-templates.sh`.
  The templates now need `coder/coder ~> 2.20`, `kreuzwerker/docker ~> 4.7` and `claude-code` 5.5.3,
  and the committed lockfiles match. Image changes (Codex, hc, Python 3.14 default) rebuild on each
  workspace's next start.
- **Postgres stays on `postgres:17`.** This bump does not change the database major; moving to 18
  needs a backup, an empty data directory, then a restore.

### Rollback

If the new version misbehaves, set `CODER_VERSION` back to the previous value and
`docker compose up -d`. If the upgrade already ran a forward-only DB migration, a clean downgrade
also requires restoring the pre-update dump:

```bash
./scripts/restore.sh ./backups/coder-<timestamp>.dump   # or $CODER_DATA_DIR/backups/coder-<timestamp>.dump
```

(The update script prints the backup path and a `PREVIOUS=` value to make this straightforward.)

---

## Workspace Template

The `templates/docker/` directory contains a Terraform template that provisions Coder workspaces
as Docker containers on the host machine, with browser VS Code (via code-server), JetBrains
Gateway (IntelliJ IDEA), and a persistent home directory.

### Push the template

Run the following from the repo root (requires the `coder` CLI logged in to your Coder server):

```bash
# Push the template — -y suppresses interactive prompts (safe for CI)
coder templates push docker --directory templates/docker/ -y
```

Then set the display name, description, and icon. These are server-side settings — they are
not Terraform-managed fields and must be set via `coder templates edit` (or the dashboard) after
the initial push:

```bash
coder templates edit docker \
  --display-name "Docker Workspace" \
  --description "Docker container workspace with VS Code (browser) and JetBrains Gateway (IntelliJ IDEA). Home directory persists across stop/start." \
  --icon "/icon/docker.png"
```

> **Note:** If you push a template update later, re-run `coder templates edit` to keep the
> display name, description, and icon — they are not preserved automatically on re-push.

### Create a workspace

In the Coder dashboard, click **Templates → Docker Workspace → Create Workspace**, then click
**Create**. No parameters to fill.

Once the workspace agent connects (status shows **Connected**), two app buttons appear:

- **VS Code** — opens a browser-based VS Code session (code-server) at `/home/coder`
- **IntelliJ IDEA** — opens a JetBrains Gateway URL that connects your local Gateway client to
  an IntelliJ IDEA server running inside the workspace container

### Java full-stack template

The `templates/java-fullstack/` directory contains a universal workspace template for a stack of
**Java/Spring Boot backends** and **JavaScript/TypeScript UIs** (e.g. [webforJ](https://webforj.com)).
On top of everything the `docker` template provides (persistent home, VS Code, IntelliJ IDEA,
Claude Code with the webforJ MCP server preconfigured, GSD), it adds:

- **A selectable JDK** (build-time) — prompted at workspace creation:
  - Adoptium (Temurin) **21** or **25** — LTS
  - Oracle JDK **21** or **25** — LTS (downloaded under Oracle's No-Fee Terms; no login)
- **Apache Maven** — pinned `3.9.16` (overridable via the `maven_version` variable)
- **Node.js LTS** — `node` + `npm`/`npx` for JS/TS development
- **An optional Git repository** — prompted at creation; when set, it is cloned into the workspace
  on first start and both editors open that checkout (otherwise they open `/home/coder`)

The JDK is installed system-wide (`/opt/java/default`, registered via `update-alternatives`);
`JAVA_HOME`/`MAVEN_HOME` are exported for both login and agent shells. Because the JDK choice is
build-time, each selection produces its own cached image and changing it rebuilds the workspace.

```bash
# Push it (or use ./scripts/push-templates.sh to push every template under templates/)
coder templates push java-fullstack --directory templates/java-fullstack/ -y

# Server-side display metadata (not Terraform-managed — set after the first push)
coder templates edit java-fullstack \
  --display-name "Java Full-Stack" \
  --description "Java/Spring + JS/TS workspace: selectable JDK (Adoptium/Oracle 21/25), Maven, Node, VS Code, IntelliJ IDEA, optional git clone." \
  --icon "/icon/java.svg"
```

At **Create Workspace** you are prompted for the **Git repository** (optional) and the **JDK**.

#### Cloning a private repository (SSH)

For an SSH URL (`git@github.com:owner/repo.git`), Coder authenticates with a **per-user SSH key it
manages for you** — you do **not** add your own key to the workspace. Two things make a private
clone work:

1. **Host key verification** — handled by the image: the common forges (GitHub, GitLab, Bitbucket,
   Azure DevOps) are pre-seeded into the system `known_hosts`, and any other host is trusted on
   first use (`StrictHostKeyChecking=accept-new`). This is what fixes the
   `Host key verification failed` error on a fresh workspace.
2. **Authorize Coder's key with your Git host** — copy the public key Coder prints (or run
   `coder publickey`) and add it once at <https://github.com/settings/ssh/new> (or your host's
   equivalent). Because the key is stored centrally by Coder, this covers all your workspaces.

The first-start clone runs **before** you've had a chance to register the key, so for a private repo
the clone may fail the first time (the startup step is non-fatal and idempotent). After adding the
key, either **restart the workspace** (the clone retries because the directory doesn't exist yet) or
just run the `git clone` manually once.

### Python AI template

The `templates/python-ai/` directory is a workspace template for **Python-first development**
with first-class AI tooling. It mirrors the structure and proven idioms of the Java full-stack
template (same Claude Code / MCP / GSD plumbing, same owner-shared volume pattern)
with the Java/Maven toolchain replaced by:

- **uv-managed CPython** — selectable at workspace creation (3.14, 3.13, 3.12, or 3.11); build-time
  selection produces a separate cached image per version. Other versions available at runtime
  via `uv python install`.
- **Pre-baked dev tools** — `ruff`, `mypy`, `pytest`, `ipython` (system-wide shims in
  `/usr/local/bin`), plus `anthropic` + `claude-agent-sdk` importable from the default `python`
  with no venv activation.
- **JupyterLab** — available as an app button and via `jupyter lab` on PATH.
- **VS Code** (browser + Desktop) + **PyCharm Professional** (JetBrains Gateway).

```bash
# Push it (or use ./scripts/push-templates.sh to push every template under templates/)
coder templates push python-ai --directory templates/python-ai/ -y

# Server-side display metadata (not Terraform-managed — set after the first push)
coder templates edit python-ai \
  --display-name "Python AI" \
  --description "Python workspace: selectable CPython (3.14/3.13/3.12/3.11), ruff/mypy/pytest/ipython, anthropic + claude-agent-sdk, JupyterLab, VS Code, PyCharm, Claude Code + MCP + GSD." \
  --icon "/icon/python.svg"
```

See `templates/python-ai/README.md` for the full feature list, push instructions, SSH clone
notes, and the **DEFERRED LIVE-VERIFICATION CHECKLIST** that must be run on a real Coder host.

### BBj / BBjServices template

The `templates/bbj-services/` template builds a BBjServices workspace image. The user picks a BBj
**version** (the nightly build or any cloud version, with the release candidate and the stable release
marked) and a **variant** (BBj only, BBj + Barista + Demos, or BBj + Barista + Add-ons + Demos). Each
workspace start resolves the newest build of that version, downloads the installer once into a shared
host cache when it is not there yet, and rebuilds the image only when the resolved build changed.

#### Where the files go

Two host folders are bind-mounted into the `coder` service:

| Folder | Mount in the `coder` service | Contents |
|--------|------------------------------|----------|
| `bbj-assets/` (`BBJ_ASSETS_PATH`, else `$CODER_DATA_DIR/bbj-assets`) | `/mnt/bbj-assets`, read-only | operator-supplied license files (below) |
| `bbj-cache/` (`BBJ_CACHE_PATH`, else `$CODER_DATA_DIR/bbj-cache`) | `/mnt/bbj-cache`, read-write | `versions.json`, cached installer jars (about 1.3-1.7 GB each), build contexts, per-workspace pins |

Required contents of `bbj-assets/` (no jars, no Dockerfile):

| File | Description |
|------|-------------|
| `certificate.bls` | BBj license certificate. |
| `playback.properties` | BBj playback properties file (copy `templates/bbj-services/playback.properties` and adapt it). |

The `bbj-cache/` folder must be owned by uid 1000, the `coder` user inside the container (see
[Point the scaffold at it](#4-point-the-scaffold-at-it)):

```bash
sudo install -d -o 1000 -g 1000 -m 755 /srv/coder/bbj-cache
```

Both folders are resolved like in `compose.yaml` (`BBJ_*_PATH`, then `CODER_DATA_DIR`, then the repo
root). See [Partitioning a new host](#partitioning-a-new-host-separate-data-volume).

#### Host jobs (cron)

Two scripts keep the cache current. Run them as the cache owner (uid 1000, `ubuntu` on Ubuntu EC2 AMIs)
or as root:

```bash
# Builds index -> versions.json, hourly. Downloads no jar.
7 * * * * /opt/coder/scripts/bbj-versions.sh >> /var/log/coder-bbj-versions.log 2>&1
# Auto-purge unused jars, stale build contexts and Docker build cache, daily (03:30).
30 3 * * * /opt/coder/scripts/bbj-cache-cleanup.sh >> /var/log/coder-bbj-cache-cleanup.log 2>&1
```

`scripts/bbj-versions.sh [--cache-dir DIR] [--url URL]` reads the BBj builds index page and writes
`<cache>/versions.json` atomically: every `cloudBBj<NNNN>` version plus the nightly `000`, each with the
newest jar per variant and its build timestamp, and `rc` (the highest version) and `stable` (the second
highest). The previous file is never overwritten with a bad result.

| Exit code | Meaning |
|-----------|---------|
| 0 | `versions.json` written |
| 1 | usage or config error (bad option, cache dir missing or not writable, `curl`/`awk` missing) |
| 2 | scrape failure (download failed or truncated, unexpected page); the previous file is untouched |

`scripts/bbj-cache-cleanup.sh [--cache-dir DIR] [--dry-run] [--no-docker] [--keep-days N] [--keep-current-days N]`
is the daily auto-purge. Every workspace start touches the jar it uses; a jar pinned by a workspace whose
container is running is always kept (and touched). Any other jar not used in the last 10 days
(`--keep-days`) is deleted; `--keep-current-days` (default: same as `--keep-days`) can give the newest build
of each listed version a longer grace. It also deletes stale build contexts, abandoned temp files and locks,
the pins of deleted workspaces, and, unless `--no-docker`, Docker build cache unused for `--keep-days` days
plus dangling images (each image build copies the 1.4 GB jar into a layer, so this is most of the space).
Tagged images of stopped workspaces are kept. `--dry-run` deletes nothing and prints what it would remove.
The last output line is
`BBJ_CACHE_CLEANUP removed_jars=... freed_bytes=... kept_running=... docker_build_cache=... docker_dangling_images=... eviction_skipped=... dry_run=...`.

| Exit code | Meaning |
|-----------|---------|
| 0 | cleanup done |
| 1 | config error (cache dir missing, not writable, or unsafe such as an empty path or `/`) |
| 2 | `versions.json` missing or unreadable: no jar was evicted, everything else was still cleaned |

#### Publishing the template

Run the following from the repo root with the `coder` CLI logged in:

```bash
./scripts/push-templates.sh
```

For `bbj-services` the script first refreshes `versions.json` (it runs `scripts/bbj-versions.sh`; a
failure only warns) and then copies it into the template directory as `bbj-versions.json`. That
**push-time snapshot** feeds the version dropdown: Coder evaluates the Create Workspace form against the
pushed template files only and cannot read the `/mnt/bbj-cache` mount. The script no longer stages the
Dockerfile into `bbj-assets/`; the Dockerfile travels with the pushed template. `BBJ_MIN_VERSION` (`NN.NN`,
default `24.00`) is passed as the template variable `bbj_min_version` and limits the oldest version in the
dropdown. Every BBj step warns and continues, so a missing cache never blocks the push of other templates;
without a snapshot the version field degrades to free text.

#### Adding a new BBj version

A new build of an existing version (a new nightly, a new release-candidate build) needs no push: the
next workspace start reads the live `versions.json`, and first refreshes it from the builds index when it
is older than 1 minute (adds about 20 s to that start; best effort, capped at 45 s). A **newly branched version** (for example when the
next release candidate appears) shows up in the dropdown, with its `release candidate` / `stable` label,
after the next `./scripts/push-templates.sh` run.

See `templates/bbj-services/README.md` for the version semantics, the cache layout and troubleshooting, and
`templates/bbj-services/main.tf` for the full parameter set (`git_repo`, `bbj_version`, `bbj_variant`,
`jdk`, and advanced BBjServices options).

### Docker Socket Permissions

If workspace provisioning fails with a permission error on `/var/run/docker.sock`, the `coder`
user inside the server container can't access the mounted Docker socket. The required `group_add`
GID depends on where Docker runs.

The reliable way to find the value — on every platform — is to read the socket's group GID **as
seen inside the running `coder` container** (this is the number `group_add` must match):

```bash
docker compose exec coder stat -c '%g' /var/run/docker.sock
```

Then set `DOCKER_GROUP_GID` to that number in your (gitignored) `.env` and recreate the
container — the setting lives in `.env` so a `git pull` never reverts it:

```bash
echo 'DOCKER_GROUP_GID=999' >> .env   # the GID printed by the command above
docker compose up -d --force-recreate coder
```

(A plain `docker compose restart` is **not** enough — `group_add` only applies when the
container is recreated. Verify with `docker compose exec coder id`, which should list the GID.)

**Docker Desktop (macOS / Windows):** The socket is proxied through the Docker Desktop VM and
appears **root-owned (GID `0`) inside the container**, regardless of what the macOS/Windows host
reports — so the default (`DOCKER_GROUP_GID` unset → GID `0`) is correct and nothing needs to be
set. Note: the macOS host `stat` command is `stat -f '%g'` (BSD), not `stat -c '%g'`
(GNU) — but the host value does not apply here; use the in-container command above.

**Linux:** The socket is owned by the host's `docker` group. Use that GID (commonly `999`, or
`998` on Ubuntu, `101` on Alpine). Discover it on the host with `stat -c '%g' /var/run/docker.sock`,
or use the in-container command above — both report the same number on Linux.

**Failure symptom:** Provisioning fails immediately (the agent/app resources may create, but the
first `docker_*` resource errors) with `permission denied while trying to connect to the Docker
daemon socket at unix:///var/run/docker.sock`. Run `docker compose logs coder` and look for
`permission denied` on Docker socket operations.

### Workspace Agent Connectivity

**Local deployment (`CODER_ACCESS_URL=http://127.0.0.1:7080`):** The template adds
`host.docker.internal` via an `extra_hosts` / `host-gateway` entry so the workspace agent
can reach the Coder server from inside the container. No additional configuration required —
the `host.docker.internal` replacement is baked into the container entrypoint automatically.

**Production deployment (real `CODER_ACCESS_URL`):** With a real `CODER_ACCESS_URL` (an IP or
domain reachable from workspace containers), `host.docker.internal` is not used. Set
`CODER_ACCESS_URL` to a URL that workspace containers on the host network can reach — `127.0.0.1`
will not work for non-Docker templates because it refers to the container's own loopback
interface, not the host.

**Failure symptom:** The workspace agent shows "Connecting" indefinitely and never transitions
to "Connected". Check:

- For local deployments: confirm `CODER_ACCESS_URL` is `http://127.0.0.1:7080` (the default).
  The template automatically rewrites `127.0.0.1` → `host.docker.internal` in the agent
  init script, and adds the `host-gateway` host entry so the workspace container can resolve it.
- For production deployments: verify `CODER_ACCESS_URL` is reachable from a container running
  on the Docker host network. `127.0.0.1` will not work — use a real IP or domain.

### Durable interactive sessions (tmux + SSH keepalives)

Interactive workspace sessions can **die** (the shell process exits when the client disconnects)
or **hang** (the TCP connection is half-open after a laptop sleeps and never resets). Two
complementary mechanisms fix these:

**Server-side persistence — tmux auto-attach (baked into workspace images)**

Every workspace image installs `tmux` and drops `/etc/profile.d/10-tmux-autoattach.sh`.
Opening the Coder **browser web terminal** automatically attaches to (or creates) a persistent
tmux session named `main`. When you disconnect or your laptop hibernates, the tmux session keeps
running in the container. Reopening the browser terminal re-attaches the same session -- your
running processes, shell history, and working directory are exactly where you left them.

> **Note:** This behaviour takes effect only in workspaces built from a **rebuilt** image.
> Existing running workspaces do not pick it up until the image is rebuilt and the workspace
> is restarted.

**Web terminal only.** Every other interactive shell gets a bare shell: `coder ssh`, plain
`ssh coder.<workspace>` after `coder config-ssh`, herdr terminals, and JetBrains Gateway and
VS Code (Remote-SSH / code-server) terminals. Those tools manage their own panes, sessions and
reconnects, and funnelling them all into one `main` session made every new terminal land in the
same tmux session. The snippet also stays inert for non-interactive shells, one-shot
`coder ssh -- <cmd>` invocations, and scp/rsync.

Detection: the web terminal's shell is started directly by the Coder agent and has no `SSH_TTY`;
SSH PTY sessions carry `SSH_TTY`, and herdr/IDE shells have a different parent process. To
diagnose a shell, run `echo "$SSH_TTY"; cat /proc/$PPID/comm` -- in the web terminal this prints
an empty line and `coder`.

**Opting in or out.** `CODER_TMUX_AUTOATTACH=1` forces the attach (it still never fires inside
VS Code or an existing tmux), and `CODER_TMUX_AUTOATTACH=0` disables it for any shell that
receives the variable. For a one-off tmux session over SSH:

```bash
ssh -o SetEnv=CODER_TMUX_AUTOATTACH=1 coder.<workspace>
```

To make that persistent, add a `SetEnv CODER_TMUX_AUTOATTACH=1` line under `Host coder.*` in
`~/.ssh/config`. Caveat: that line applies to EVERY SSH connection to those hosts, including
herdr's and IDE connections, whose shells would then attach too -- prefer the per-invocation
form if you use herdr. From any bare shell, `tmux new -A -s main` joins the same session the
web terminal uses. For SSH sessions, combine the opt-in with the keepalives below.

**herdr.** [herdr](https://herdr.dev) works against a workspace after `coder config-ssh`;
register it with `hc machine add coder.<workspace> --name <workspace>`. herdr terminals are
bare shells, so herdr's own session logic owns persistence. Leave `CODER_TMUX_AUTOATTACH`
unset for herdr connections.

Every template image ships herdr-core's `hc` CLI preinstalled at `/usr/local/bin/hc` (a
symlink to `/usr/local/bin/herdr-core`). It sits outside the volume-backed home directory, so
it survives workspace restarts and the workspace side needs no install step. The version is
pinned by `ARG HC_VERSION` (currently `0.1.23`) in each `templates/*/Dockerfile`. To upgrade,
bump `HC_VERSION` in all seven Dockerfiles and run `./scripts/push-templates.sh`; the
Dockerfile change triggers an image rebuild on the next workspace build. Do not run
`hc update` inside a workspace -- the binary is root-owned in the image, and the next
workspace start resets the container to the image anyway.

**Client-side liveness — SSH keepalives**

Keepalives make the SSH client detect a half-open TCP link (dropped Wi-Fi, laptop sleep) within
~90 seconds and reset the connection instead of hanging indefinitely. Add them to the SSH config
that `coder config-ssh` writes:

```bash
coder config-ssh \
  --ssh-option "ServerAliveInterval=30" \
  --ssh-option "ServerAliveCountMax=3" \
  --ssh-option "TCPKeepAlive=yes"
```

This writes to `~/.ssh/config` under the `Host coder.*` block. If you prefer to edit it
manually, add the same three options to that block directly.

**VS Code `remote.SSH`:** VS Code honors `ServerAliveInterval` from the SSH config that
`coder config-ssh` writes, so no extra VS Code setting is needed for keepalives. For slow
reconnects, increasing `remote.SSH.connectTimeout` (default 15 s) in VS Code settings can
help.

Together, tmux (server-side persistence) and keepalives (client-side liveness) solve both
failure modes: tmux keeps your session alive through the disconnect; keepalives ensure the
client detects and resets a stale link so you can reconnect rather than wait for a TCP timeout.

#### Copy to your local clipboard: `clipfromstr`

Every workspace image defines `clipfromstr` in `/etc/bash.bashrc`. It copies text to the clipboard
of the terminal you are sitting at, using the OSC 52 escape sequence:

```bash
clipfromstr "some text"
git log -1 --format=%H | clipfromstr
clipfromstr < notes.txt
```

It works over `coder ssh` and inside the auto-attached tmux (the images set `set-clipboard on` in
`/etc/tmux.conf`). Your local terminal must allow OSC 52 clipboard writes (iTerm2: Settings → General
→ Selection → "Applications in terminal may access clipboard"; most other modern terminals allow it
by default). Whether the Coder web terminal and IDE terminals honour it depends on those terminals.

### Home directory persistence

Workspace home directories (`/home/coder`) are stored in per-workspace Docker volumes and
survive workspace stop/start cycles. Deleting a workspace deletes its home volume — all files
under `/home/coder` are permanently removed when the workspace is deleted. Optional off-site
backup of a home and the automatic WIP safety net for unpushed Git work are described in
[Workspace backups and WIP auto-save](#workspace-backups-and-wip-auto-save).

### Workspace backups and WIP auto-save

Workspaces are disposable: the default is to rebuild from the template plus Git. Every template
therefore offers two toggles on the workspace create/update form (both are mutable, so you can
change them later; they take effect at the next workspace start):

| Parameter | Default | What it does |
|-----------|---------|--------------|
| **Include this workspace's home in backups** (`backup_home`) | off | Opt in to the host's nightly encrypted off-site backup of `/home/coder` |
| **Auto-save unpushed Git work** (`wip_autosave`) | on | Pushes snapshots of uncommitted or unpushed work to `refs/wip/...` every 8 hours and when the workspace stops |

**Backup opt-in.** The startup script writes the marker file `~/.coder-backup` when
`backup_home` is on and removes it when it is off, at every start. The parameter is the source of
truth; do not create or delete the file by hand. The host script `scripts/backup-to-s3.sh` backs
up only home volumes that hold the marker (a Docker volume label is not used, because labels
cannot be updated in place). Caches and build output are always skipped; add your own GNU tar
exclude patterns, one per line, to `~/.backupignore`. Host setup, AWS/IAM, encryption and
restore: [Off-site backups to S3](#off-site-backups-to-s3-opt-in-workspaces).

**WIP auto-save.** A `coder_script` ("WIP auto-save") runs `wip-autosave.sh` every 8 hours
(`0 0 */8 * * *`, UTC) and when the agent shuts down. For each Git repository under your home
(depth up to 4) with uncommitted changes or unpushed commits it builds a snapshot commit in a
temporary index on top of `HEAD` and force-pushes it to

```text
refs/wip/OWNER/WORKSPACE/BRANCH        # detached HEAD: .../detached-SHORTSHA
```

on the repo's remote (the branch's upstream remote, else `origin`). Your branch, index, working
tree and stash are never touched, and `.gitignore` is respected. **Never included:** `.env*`,
`*.pem`, `*.key`, `id_*`, `*credentials*`, `*secret*` and files over 10 MB (each exclusion is
logged as `EXCLUDED`). Repos without a remote or without push access are skipped with a log line.
The script always exits 0, so it can never fail a start, stop or cron run. Its log is in the
workspace's "WIP auto-save" script output in the Coder UI.

- **Visibility:** WIP refs are readable by everyone who can read the repository. If a repo holds
  sensitive uncommitted work, switch `wip_autosave` off for that workspace. Secrets in file names
  outside the patterns above are not detected.
- **Stops can take longer:** every workspace container now has `destroy_grace_seconds = 120`, so
  the agent has up to two minutes to run its stop scripts (including the WIP push) before the
  container is killed. Without it the docker provider would stop the container immediately.
- **Git host support:** GitHub and GitLab must accept pushes to custom refs under `refs/wip/`.
  This is an operator-checked item: verify it once with a test repo after pushing the templates
  (`git ls-remote origin 'refs/wip/*'` after a workspace stop).

**Recover WIP work**, from any clone of the repository:

```bash
git fetch origin 'refs/wip/*:refs/wip/*'
git log refs/wip/OWNER/WORKSPACE/BRANCH                 # the snapshot is a child of the branch HEAD
git branch recovered refs/wip/OWNER/WORKSPACE/BRANCH    # or: git diff / git cherry-pick ...
```

**Cleanup.** Each run deletes the wip refs its own workspace created once they are reachable from
a remote branch (the work was pushed), or older than 30 days. Only that workspace's refs
(`refs/wip/OWNER/WORKSPACE/*`) are touched. To remove refs in bulk by hand:

```bash
git ls-remote origin 'refs/wip/*'
git push origin --delete refs/wip/OWNER/WORKSPACE/BRANCH
```

`scripts/wip-autosave.sh` is the canonical copy; the identical `templates/*/wip-autosave.sh`
copies are refreshed with `cp` (a byte-for-byte check keeps them in sync).

### Claude Code

Each Coder owner (developer) gets a dedicated per-owner Docker volume that carries their Claude
Code credentials, settings, personal skills, and user-scoped MCP servers across every workspace
they create — including new ones — with no manual copy step.

**First-run login:** Open any workspace, open a terminal, and run `claude`. The CLI will prompt
for an interactive OAuth/subscription login the first time. Complete that login once — no API key
is required by default (the `anthropic_api_key` template variable defaults to empty so OAuth is
the standard path). An operator who prefers API-key auth can set that variable at template push
time, but it is optional.

**What carries across workspaces:** After the first login, the following are stored on the
per-owner volume and available in every subsequent workspace for that owner:

- Auth credentials and session tokens
- Global Claude settings (`.claude/settings.json`, etc.)
- Personal skills (`.claude/` skill files)
- User-scoped MCP servers (`.claude/` MCP config)

All of the above live under `~/.claude/` and `~/.claude.json` on the workspace container.
Internally, the startup script mounts the shared volume at the neutral path
`/home/coder/.claude-shared` and symlinks `~/.claude` and `~/.claude.json` into it, so Claude
reads and writes through to the shared volume transparently.

**Empty-volume seeding:** The per-owner volume (`coder-<owner-uuid>-claude`) starts empty on
first use. The workspace startup script initializes the directory structure, then the first
`claude` login authenticates and writes credentials into it. Every subsequent workspace for the
same owner starts already authenticated — no login needed. The volume name is keyed on the
owner's immutable UUID (not the username) so a username rename never orphans it.

> **Note:** Run `claude` in only one active workspace per owner at a time. `~/.claude.json` has
> no file locking — concurrent writes from two simultaneously-running workspaces can corrupt
> session state. Sequential use across workspaces is safe.

**Volume cleanup (orphaned volumes):** The per-owner volume is an *unmanaged* named Docker
volume (not a Terraform resource), so Docker never auto-removes it — it deliberately survives
workspace deletion so an owner's auth/config persists. Over time, deleted owners leave orphaned
`coder-<owner-uuid>-claude` volumes on the Docker host. There is no cleanup script — this is a
deliberate documented manual step. To find and remove orphaned volumes:

```bash
# Discover all Claude config volumes by name (they end in -claude)
docker volume ls --format '{{.Name}}' | grep -- '-claude$'

# Remove a specific orphaned volume. WARNING: permanently deletes auth, settings, skills, and MCP config for that owner.
docker volume rm <volume-name>
```

The repo's own `.devcontainer/devcontainer.json` mounts only `~/.claude` and omits
`~/.claude.json`; this template's symlink approach closes that gap for workspace containers.
