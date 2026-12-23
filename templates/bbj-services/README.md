# BBjServices Coder Workspace Template

A Coder workspace template that provisions a full development environment
(VS Code, JetBrains Gateway, Claude Code) **and** runs BasisHub BBjServices
as a live server on port 8888, exposed via a Coder app.

Forked from `templates/java-fullstack/`. BBjServices is baked into the
workspace image at build time. The user chooses a BBj **version** and **variant**;
the installer jar is downloaded once into a shared host cache and reused. The
license files (`certificate.bls`, `playback.properties`) are operator-supplied
and never committed to git.

---

## Prerequisites

Before pushing this template you need:

1. **A running BLS license server** — a reachable host:port running the
   BASIS License Server (BLS). Note the host:port (e.g. `bls.example.com:27000`).

2. **A certificate file** — `certificate.bls` from BasisHub, associated with
   your BLS license server.

3. **A running Coder server** — from this repo's `compose.yaml`:
   ```
   docker compose up -d
   ```

4. **Outbound HTTPS from the Docker host** to the BBj builds server
   (`bbjserver.basis.cloud`) — the host job reads its builds index and the
   provisioner downloads installer jars from it (signed CloudFront URLs).

No BBj installer jar has to be staged by hand: the template fetches the one a
workspace needs, once.

---

## Setup

### Step 1: Prepare the host folders

Two host folders are bind-mounted into the `coder` service (see `compose.yaml`):

| Host folder (default) | Mount | Contents |
|-----------------------|-------|----------|
| `./bbj-assets` (`BBJ_ASSETS_PATH`) | `/mnt/bbj-assets`, **read-only** | `certificate.bls` and `playback.properties` only |
| `./bbj-cache` (`BBJ_CACHE_PATH`) | `/mnt/bbj-cache`, **read-write** | `versions.json`, cached installer jars, build contexts, pins |

```bash
mkdir -p ./bbj-assets
cp templates/bbj-services/playback.properties  ./bbj-assets/
cp /path/to/certificate.bls                    ./bbj-assets/    # from BasisHub

# The cache is written by the coder container (uid 1000): create it owned by uid 1000.
sudo install -d -o 1000 -g 1000 -m 755 ./bbj-cache
```

On a host with a data volume use `$CODER_DATA_DIR/bbj-assets` and `$CODER_DATA_DIR/bbj-cache`
(for example `/srv/coder/bbj-cache`).

The Dockerfile is **not** staged into the asset folder any more: it travels with the
pushed template, and the provisioner copies it into the per-jar build context.

### Step 2: Set environment variables

Copy `.env.example` to `.env` (gitignored) and fill in the BBjServices section:

```bash
cp .env.example .env
# Edit .env — set real values for:
#   BBJ_LICENSE_SERVER=bls.example.com:27000
# Optional: BBJ_ASSETS_PATH, BBJ_CACHE_PATH (folders outside CODER_DATA_DIR),
#           BBJ_MIN_VERSION=24.00 (oldest version offered in the dropdown)
```

> Never commit real values to `.env.example` or any tracked file.

### Step 3: Install the host jobs

Two cron jobs keep the cache current. Run them as the cache owner (uid 1000, `ubuntu`
on Ubuntu EC2 AMIs) or as root:

```bash
# Builds index -> /mnt/bbj-cache/versions.json, hourly. Downloads no jar.
7 * * * * /opt/coder/scripts/bbj-versions.sh >> /var/log/coder-bbj-versions.log 2>&1
# Auto-purge unused jars, stale build contexts and Docker build cache, daily.
30 3 * * * /opt/coder/scripts/bbj-cache-cleanup.sh >> /var/log/coder-bbj-cache-cleanup.log 2>&1
```

Run `./scripts/bbj-versions.sh` once by hand before the first push so `versions.json` exists.
Exit codes: `bbj-versions.sh` 0 ok / 1 config / 2 scrape failure (previous file kept);
`bbj-cache-cleanup.sh` 0 ok / 1 config / 2 no `versions.json` (no jar evicted).

### Step 4: Restart the Coder server

The `compose.yaml` bind-mounts the asset folder read-only and the cache folder read-write.
Recreate the service to pick up the mounts and variables:

```bash
docker compose up -d coder
```

### Step 5: Push the template

```bash
./scripts/push-templates.sh
```

The script refreshes `versions.json`, snapshots it into `templates/bbj-services/bbj-versions.json`
(feeds the version dropdown, see below), and passes `bbj_license_server` and `bbj_min_version`
to the push. The image is built on first use of a workspace, not at push time.

### Step 6: Create a workspace

In the Coder dashboard, create a new workspace from the `bbj-services` template.
Choose a **BBj version** (for example `26.03 (stable)`), a **BBj variant** and an
**Adoptium JDK** (21 LTS or 25 LTS). The first start downloads the installer
(1.3-1.7 GB) into the cache and builds the image; later starts reuse both.

Once the workspace starts, the agent `startup_script` launches BBjServices in
the background. After a brief startup delay, reach the HTTP interface on 8888
through the **Coder app** — the **BBjServices** button in the dashboard. The app
tunnels through the Coder agent (no host port), so it is **per-workspace and never
conflicts**, no matter how many BBj workspaces run on the same Docker host. This
is the recommended route; see FLAG-01 for its two modes.

A direct host-port publish (`http://localhost:<port>`) is available but **off by
default** — see FLAG-01.

---

## BBj versions and variants

**Version (`bbj_version`, mutable).** The dropdown lists every cloud version from the BBj builds
index, newest first, labelled by version (`26.10 (release candidate)`, `26.03 (stable)`, `26.02`, ...),
followed by `Nightly trunk build (000)` (the obfuscated trunk build). The release candidate is the
highest version, the stable release the second highest; both are computed from the list, so the labels
move when a new version is branched. The template variable `bbj_min_version` (default `24.00`, pushed from
`BBJ_MIN_VERSION`) hides older versions. The default is the stable version.

**Variant (`bbj_variant`, mutable).** `BBj` (BBj only), `BBjBaristaDemos` (BBj + Barista + Demos, the
default) or `BBjBaristaAddonDemos` (BBj + Barista + Add-ons + Demos).

Both parameters are mutable: change them in the workspace settings and the new choice takes effect on
the **next start**.

**The jar is the newest build of that version.** A version that is still moving (the release candidate,
the nightly build) gets new builds over time. On every start the template looks up the newest build of
the chosen version and variant:

- Already in the cache (`/mnt/bbj-cache/jars/`): used right away. No download, no network access,
  and the image is **not** rebuilt, because the resolved jar name did not change.
- Not in the cache: downloaded **once** (a lock makes concurrent starts share one download; the file is
  verified by size and moved into place atomically), then the image is rebuilt, because the resolved jar
  name is the rebuild trigger.
- A finished version (for example the stable release) never changes: always a cache hit, no rebuild.
- A second workspace on the same version finds the jar in the cache.

**A stop never rebuilds.** After each successful build the template records the jar of that image in
`/mnt/bbj-cache/pins/<workspace-id>`. Stop and delete builds reuse that pin, so a new nightly build does
not trigger a download during an autostop.

**Per-jar build context.** The image is built from
`/mnt/bbj-cache/ctx/<jar-stem>-<dockerfile-sha12>/`, a directory with exactly four files:
`Dockerfile` (from the pushed template), `playback.properties` and `certificate.bls` (from
`/mnt/bbj-assets`) and the installer jar (a hard link to the cached copy, so no extra disk space). The
whole asset folder is no longer sent to Docker.

**Dropdown snapshot versus live resolution (trade-off).** The Create Workspace form is rendered by
Coder's dynamic-parameters preview engine, which evaluates the template against the **pushed template
files only**; it cannot read `/mnt/bbj-cache`. So the list of versions in the dropdown is a snapshot taken
by `scripts/push-templates.sh` (`bbj-versions.json`). The jar resolution at build time reads the **live**
`/mnt/bbj-cache/versions.json` instead. Consequences:

- New builds of an existing version are picked up live, with no push. On a **start**, the template
  first refreshes `versions.json` when it is older than 5 minutes (`bbj-index-refresh.sh`, a plan-time
  `data "external"` that runs the push-staged copy of `scripts/bbj-versions.sh`), so a build published
  minutes ago is used without waiting for the hourly cron. The builds server takes about 20 s to render
  the index, so such a start takes about 20 s longer (capped at 45 s). The refresh is best effort: on a
  timeout or error the start uses the existing file. Concurrent starts share one refresh. The fetch log
  line shows the outcome: `BBJ_FETCH ... index=fresh|refreshed|refreshed-by-other|timeout|failed index_age=<s>`.
- A newly branched version (a new release candidate) appears in the dropdown, and the `release candidate` /
  `stable` labels move, only after the next `./scripts/push-templates.sh` run.
- Resolution order on a start: the live `versions.json`; then the workspace's pin when it belongs to the
  same version and variant; then the push-time snapshot. If none yields a jar, the fetch step fails loudly
  at apply time with a message naming the version and variant and what to do (run `bbj-versions.sh`, check
  that the version offers that variant, re-push the template). A template push itself never fails because
  the cache is empty.

**Where to see the build.** The workspace page lists the resolved BBj version, variant, build (jar name),
build date and where the jar was resolved from (live, pin or snapshot) as resource metadata.

### Troubleshooting

- **"no BBj jar resolved for version ..."** — `versions.json` is missing or does not list that version and
  variant. Run `./scripts/bbj-versions.sh` on the host, check that the version offers the variant, and
  re-push the template.
- **"is not writable by uid 1000" / "cannot create the cache directories"** — the cache folder must be
  owned by uid 1000: `sudo install -d -o 1000 -g 1000 -m 755 /srv/coder/bbj-cache` (or `chown -R 1000:1000`),
  and `docker compose up -d coder` must have recreated the container with the `/mnt/bbj-cache` mount.
- **A stop fails after the cache was wiped** — the stop build had a missing pin and the version moved, so
  its build context was gone. Start the workspace again; the start re-resolves and downloads.
- **The old image stays after the first rebuild following a template update** — the image resource now sets
  `keep_locally = false`, but the first replacement is planned from the previous state, which still keeps
  the old image once. Remove it with `docker image rm` if you need the space; later replacements clean up
  by themselves.
- **Disk usage** — each cached jar is 1.3-1.7 GB, and every image build copies it into a Docker layer. The
  daily `scripts/bbj-cache-cleanup.sh` deletes jars not used for 10 days (each start touches its jar; jars of
  running workspaces are always kept) and prunes Docker build cache unused for 10 days plus dangling images.
  Preview with `./scripts/bbj-cache-cleanup.sh --dry-run`.

---

## Flags (known limitations and configuration requirements)

### FLAG-01: How to reach port 8888 (app routing + optional host port)

BBjServices is reachable three ways. Pick based on whether you have a wildcard URL.

**1. Path-based Coder app — default, zero config.**
`var.bbj_app_subdomain = false` (the default) serves the app under a path
(`…/@<user>/<workspace>/apps/bbjservices/`). Needs **no** `CODER_WILDCARD_ACCESS_URL`,
works per-workspace, no host ports, no conflicts. This is why it's the default —
it avoids the *"subdomain applications are not configured"* warning entirely.
Caveat: apps that emit absolute URLs can render oddly under a path prefix. Try it
first; if the BBjServices UI misbehaves, use mode 2.

**2. Wildcard subdomain Coder app — best for the BBjServices web UI.**
Set `var.bbj_app_subdomain = true`. Requires `CODER_WILDCARD_ACCESS_URL` on the
server. Still per-workspace and conflict-free (no host port).
- Real server: set `CODER_WILDCARD_ACCESS_URL=*.coder.example.com` and route
  `*.<apps-domain>` to the Coder server via your proxy.
- **Local Mac / no DNS:** use [nip.io](https://nip.io) — set
  `CODER_WILDCARD_ACCESS_URL=*.127.0.0.1.nip.io` in `.env` (with
  `CODER_ACCESS_URL=http://127.0.0.1:7080`). `*.127.0.0.1.nip.io` resolves to
  `127.0.0.1` with zero DNS setup, so subdomain apps work locally. Restart the
  Coder stack after changing `.env`.

**3. Direct host port — optional escape hatch, OFF by default.**
`var.bbj_host_port` (default `0` = disabled) publishes container 8888 to a host
port for direct `http://localhost:<port>` access; `var.bbj_host_port_bind`
(default `127.0.0.1`) sets the bind address. **A host port can be bound by only
one container**, so a fixed value collides across concurrent workspaces — that is
why it defaults off. If you enable it and run several BBj workspaces, give each a
distinct port (`coder templates push --variable bbj_host_port=8890`) or just use
the per-workspace Coder app (mode 1 or 2) instead.

### FLAG-02: JDK compatibility is the operator's responsibility

The JDK is now a direct two-option picker (Adoptium 21 or 25). There is no
automatic guard against choosing a JDK version that a given BBj release does not
support — the BBj Dockerfiles hard-fail the image build if the installer rejects
the JDK, surfacing an error during workspace creation.

**Operator responsibility:** Older BBj versions may not support both Adoptium 21 and 25. Use
`bbj_min_version` (`BBJ_MIN_VERSION` in `.env`) to hide versions you have not verified, and tell users
which JDK a given version needs. A mismatch causes the image build to fail during workspace creation
or start.

### FLAG-03: /opt/bbx is baked into the image, not persisted

The BBj installation lives at `/opt/bbx` inside the workspace image. This
directory is **baked at image build time** and is **not persisted** across
image rebuilds. If you change `BBJ_LICENSE_SERVER`, or a new build of the chosen version
appears, or you select a different version, variant or JDK, Terraform rebuilds the image and the BBj
install runs again.

Configuration changes made inside `/opt/bbx` at runtime (e.g. via the
Enterprise Manager) will be **lost on the next image rebuild**.

`/home/coder` **is** persistent (Docker volume) and survives image rebuilds
and workspace stop/start cycles.

If you need `/opt/bbx` to persist configuration across rebuilds, a Docker
volume for `/opt/bbx` can be added to the `docker_container` resource in
`main.tf` (operator's choice — not included by default to keep the template simple).

### FLAG-04: Optional case-insensitive project filesystem

#### Parameters

| Parameter | Type | Default | Mutable | Description |
|-----------|------|---------|---------|-------------|
| `case_insensitive_project` | bool | `false` | no | Enable the ext4 casefold loop-mount. Create-time only — a different setting requires a new workspace. |
| `case_insensitive_size_gb` | number | `20` | no | Size ceiling of the sparse loopback image in GB. Only used when the bool is `true`. |

Both parameters are **mutable = false** (create-time only). They appear in the
workspace creation dialog and cannot be changed on a running or stopped workspace.

#### Rationale

The CarIT codebase (and similar Windows-origin projects) assumes **case-insensitive
path resolution**: `Foo.bbj` and `foo.bbj` are treated as the same file. On a normal
Linux ext4 mount these are two distinct inodes, which causes subtle breakage — wrong
source files compiled, duplicate symbols, test failures. The standard workaround
(FUSE `ciopfs`, host bind-mount from a case-insensitive macOS HFS+ volume) requires
host setup outside the workspace; the kernel-native ext4 casefold approach baked into
this template requires no host changes beyond SYS_ADMIN capability.

#### Mechanism

When `case_insensitive_project=true`, the agent `startup_script` performs the
following **before** the `git clone` step (so the clone lands inside the mount):

1. Creates `$HOME/.casefold/project.img` on the **persistent home volume** — a
   sparse file of the configured size (`truncate -s`; no upfront disk allocation).
2. Formats it with `mkfs.ext4 -O casefold -E encoding=utf8` — requires
   `e2fsprogs >= 1.43` (baked into the image via the Dockerfile apt block).
3. Loop-mounts it at the project folder with `sudo mount -o loop`.
4. Removes the `lost+found` entry left by `mkfs` (so the mount root is empty),
   then sets the `+F` casefold flag on the now-empty root with `chattr +F` (also
   from `e2fsprogs`). The flag is stored in the on-disk inode and **persists**, so
   restarts skip re-flagging. This enables case-insensitive filename lookups for
   all files created inside the mount.

The mount/flag steps run **only inside the successful-mount branch** — if the loop
mount fails, the ownership/flag operations are skipped so they never mutate the
underlying home-volume directory.

> **Guard — no git_repo:** the casefold image is mounted at the *project folder*,
> which is a repo subdirectory (e.g. `/home/coder/CarIT`) only when a `git_repo`
> is supplied. If `case_insensitive_project=true` is set **without** a `git_repo`,
> the project folder is the home root (`/home/coder`); mounting there would shadow
> the entire home volume (`~/.claude-shared`, GSD, dotfiles), so the startup_script
> **refuses and skips** casefold setup with a warning. Always pair this feature
> with a `git_repo`.

Every step is **WR-03 non-fatal** (`|| echo "WARN: ...; continuing" >&2`) — a
mount failure logs a warning and lets the workspace continue starting (without
case-insensitivity, but without a hard crash).

#### SYS_ADMIN capability

Enabling `case_insensitive_project=true` adds `SYS_ADMIN` to the workspace
container's Linux capabilities (via the `dynamic "capabilities"` block in
`main.tf`). This is required for `sudo mount -o loop` to attach a loopback
device. It is present **only when the parameter is true** — workspaces that
do not opt in receive no additional capabilities.

**This is not a new privilege escalation** for this deployment: the host
`/var/run/docker.sock` is already mounted inside the workspace container
(see `main.tf`), which gives the `coder` user effective host-root access on a
single-operator setup. SYS_ADMIN is a narrower grant than the socket implies.

**Fallback — `case_insensitive_privileged`:** `SYS_ADMIN` grants the `mount`
syscall but **not** the `/dev/loop*` device nodes that `mount -o loop` needs to
attach a loopback device. On most Docker hosts those nodes are not exposed to a
non-privileged container, so the loop mount fails **even with SYS_ADMIN** (the
startup log shows `loop mount of casefold image failed`). The supported remedy is
the `case_insensitive_privileged` **template variable**: set it to `true` (e.g.
`--variable case_insensitive_privileged=true` at `coder templates push`, or in a
`.tfvars`) and the workspace container runs `privileged = true` — exposing the host
`/dev` including loop devices — **only** when `case_insensitive_project` is also
enabled. No hand-editing of `main.tf` required. It defaults to `false` so SYS_ADMIN
(the narrower grant) is tried first; flip it if the loop mount fails.

#### Persistence and restart behavior

- The `.img` file lives at `$HOME/.casefold/project.img` on the **persistent
  home volume** — it survives workspace stop/start and image rebuilds.
- On every workspace start, the startup_script checks `mountpoint -q <project_folder>`.
  If the folder is not yet a mountpoint (e.g. fresh container after a stop/start),
  it re-attaches the loop mount idempotently. **No data is lost across stop/start.**
- If the image does not exist yet (first start), it is created and formatted before
  mounting. Subsequent starts skip the create/format step.

#### LIVE-DEPLOY CAVEAT — mandatory operator verification

> **Static analysis in this repository CANNOT prove this feature works.**
>
> Terraform `validate` and `fmt -check` confirm syntax only. Whether a loop mount
> actually succeeds inside a container with `SYS_ADMIN` depends on the host kernel's
> loop device support, the Docker version, and the provider configuration — none of
> which are present or verifiable in this repo.
>
> Per project memory (infra-needs-live-deploy-gate): **the operator MUST verify
> this feature at runtime** before declaring it production-ready. Steps:
>
> 1. Build the image and create a workspace with `case_insensitive_project=true`.
> 2. Confirm the mount exists: `mountpoint -q <project_folder>` (exits 0) and
>    `lsattr -d <project_folder>` shows the `F` (casefold) attribute.
> 3. Confirm case-insensitivity: inside the project folder, run
>    `touch MYFILE.TXT && cat myfile.txt` — both should resolve to the same file.
> 4. Confirm stop/start persistence: stop the workspace, start it again, verify
>    files created before the stop are still present and the mount is re-established.
> 5. Confirm a workspace WITHOUT the parameter has **no** `SYS_ADMIN` capability
>    and no casefold block output in its startup log.

---

## Ad-hoc image builds

Images are built **on demand** the first time a workspace starts with a given resolved jar and JDK.
The first user of an un-cached jar waits for the download (1.3-1.7 GB, once) and for the full image
build (dominated by the BBj silent install, which can take several minutes); later starts with the same
resolved jar do neither. The image name carries the jar and JDK, and the Terraform triggers rebuild it
when the jar, the Dockerfile, the JDK, Maven, the license server or the platform change.

There is no pre-warm script. To warm the cache before users create workspaces, start a workspace on
the version and variant you expect to be popular.

---

## Verifying the deployment

### Static validation (runs in this repo, no BBj assets required)

```bash
cd templates/bbj-services
terraform init -backend=false
terraform validate
terraform fmt -check
sh -n bbj-fetch.sh
```

This validates the Terraform syntax and provider schema and the fetch script's syntax. It does **not**
require a populated cache, the real BBj jars, the certificate, or a reachable BLS server — every file read
in `main.tf` is wrapped in `try()`.

### Live verification (operator step — requires real assets)

Static validation is NOT sufficient to declare this template working. The following steps need the
real license files, the cache folder, internet access to the BBj builds server and a reachable BLS
server. **Full end-to-end verification CANNOT be done in this repo** and is the operator's responsibility:

1. **Cache and jobs** — create the cache folder owned by uid 1000, install both cron lines, run
   `./scripts/bbj-versions.sh` once, recreate the `coder` container (`docker compose up -d coder`) and run
   `./scripts/push-templates.sh`.

2. **First start downloads once** — create a workspace on `26.03 (stable)` + `BBj + Barista + Demos`. The
   build log shows `BBJ_FETCH ... cache=downloaded` and the BBj silent install
   (`java -jar BBj.jar -p playback.properties`) must complete without error. A failure here means a
   wrong certificate or an unreachable BLS server. The workspace page shows the BBj build metadata.

3. **Restart reuses** — restart the workspace: the log shows `cache=hit` and the image is not rebuilt.

4. **Switching version** — change the version to `Nightly trunk build (000)` and restart: one download,
   then a rebuild. A second workspace on the same version shows `cache=hit`.

5. **Stop** — stopping a workspace does not rebuild the image.

6. **BBjServices starts** — inspect the workspace's startup log and confirm BBjServices launched:
   ```bash
   cat /tmp/bbjservices-launch.log
   ```

7. **Port 8888 is reachable** — in the Coder dashboard, click the **BBjServices** app button and confirm
   the BBjServices HTTP interface loads. If it does not, check the healthcheck status in the dashboard.

8. **BLS server connectivity** — if BBjServices starts but rejects connections with a license error,
   confirm the BLS server is reachable from inside the workspace container:
   ```bash
   nc -zv <BBJ_LICENSE_SERVER_HOST> <BBJ_LICENSE_SERVER_PORT>
   ```

---

## Architecture

```
compose.yaml
  coder service
    /mnt/bbj-assets (read-only bind mount of BBJ_ASSETS_PATH)
      certificate.bls       ← operator-supplied
      playback.properties   ← operator-supplied (copy from templates/bbj-services/)
    /mnt/bbj-cache (read-write bind mount of BBJ_CACHE_PATH, owned by uid 1000)
      versions.json         ← written hourly by scripts/bbj-versions.sh (builds index scrape), and at a
                              workspace start when older than 5 minutes (bbj-index-refresh.sh)
      jars/<jar>, <jar>.ok  ← cached installers (downloaded once); .ok = verified size, mtime = last use
      jars/<jar>.lock/      ← download lock (mkdir lock)
      tmp/                  ← partial downloads, atomic-write staging
      ctx/<stem>-<sha12>/   ← per-jar build context: Dockerfile, playback.properties, certificate.bls, jar
      pins/<workspace-id>   ← jar of the image last built for that workspace (stop reuses it)

templates/bbj-services/
  Dockerfile                ← version-controlled; copied into each per-jar build context
  main.tf                   ← Coder template: bbj_version/bbj_variant parameters, start/stop jar resolution
  bbj-fetch.sh              ← provisioner-side probe/fetch/pin (POSIX sh)
  bbj-index-refresh.sh      ← plan-time versions.json refresh on start (POSIX sh, always exits 0)
  bbj-versions.sh           ← push-time copy of scripts/bbj-versions.sh (gitignored)
  bbj-versions.json         ← push-time snapshot of versions.json (gitignored; written by push-templates.sh)
  playback.properties       ← BBj silent-install answer file; version-controlled
  README.md                 ← this file

scripts/
  bbj-versions.sh           ← host cron: builds index -> versions.json
  bbj-cache-cleanup.sh      ← host cron: daily cache + Docker build cache purge

Workspace container
  /opt/java/default   ← Adoptium JDK (baked at build, not persisted)
  /opt/bbx/           ← BBjServices install (baked at build, not persisted)
  /home/coder         ← persistent Docker volume (survives rebuilds)
  port 8888           ← BBjServices HTTP (started by agent startup_script)
```

## Security notes

- `certificate.bls` and the BBj installer jars are license-gated assets. They live only in the
  gitignored host folders and the workspace image — never in git.
- `BBJ_LICENSE_SERVER` is set in the gitignored `.env` file. Only the
  placeholder appears in `.env.example`.
- The `coder_app "bbjservices"` uses `share = "owner"` — access to port 8888
  is restricted to the workspace owner only.
- The asset folder is mounted `:ro` — the coder provisioner cannot write back into it. The cache folder is
  the only read-write mount; the `coder` container already holds the host Docker socket, so this adds no
  privilege.
- Jar names reach file paths and the download request only after validation (letters, digits, dot,
  underscore, dash, `.jar` suffix), and only through environment variables. The signed download URL is
  never printed; there is no vendor checksum, so integrity is TLS plus a byte-count check against the
  server's content-length.
