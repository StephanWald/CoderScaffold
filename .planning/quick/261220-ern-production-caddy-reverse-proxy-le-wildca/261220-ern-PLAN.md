---
phase: quick-261220-ern
plan: 01
type: execute
wave: 1
depends_on: []
files_modified:
  - proxy/caddy/Dockerfile
  - proxy/caddy/Caddyfile
  - compose.caddy.yaml
  - compose.yaml
  - .env.example
  - README.md
autonomous: true
requirements:
  - QUICK-ern

estimate:
  tokens: 90000
  raw_tokens: 90000
  tasks: 3
  confidence: low

must_haves:
  truths:
    - "With only compose.yaml (no override), `docker compose --env-file /dev/null config` differs from base commit 28c55de by exactly two added lines, `CODER_DISABLE_PASSWORD_AUTH: \"false\"` and `CODER_TELEMETRY_ENABLE: \"true\"`. The coder image reference is unchanged, and the quickstart still publishes 7080 on all interfaces"
    - "With compose.yaml + compose.caddy.yaml, the merged config publishes coder ONLY on 127.0.0.1:7080 (the `!override` tag replaces the base port list instead of merging into it). The caddy service publishes 80/tcp, 443/tcp and 443/udp, waits for coder to be service_healthy, and builds image coder-caddy:2.11.9-route53 with pull_policy build. A missing CODER_DOMAIN, CADDY_ACME_EMAIL or Route 53 key makes `docker compose config` fail"
    - "The built image runs Caddy v2.11.9 with module dns.providers.route53 at v1.6.3. The baked Caddyfile validates with dummy env and is caddy-fmt clean. It serves CODER_DOMAIN and *.CODER_DOMAIN with DNS-01 via route53 and proxies to coder:7080 with flush_interval -1. The adapted JSON config contains no AWS secret, because the credentials reach the plugin only as AWS_* environment variables"
    - ".env.example sets CODER_OIDC_SCOPES=openid,profile,email,offline_access (the old value overrode the compose default and caused the 1-hour Google logouts), keeps CODER_OIDC_EMAIL_DOMAIN=basis.cloud, and adds CODER_TELEMETRY_ENABLE, CODER_DISABLE_PASSWORD_AUTH (with a break-glass note) and a commented Caddy section: COMPOSE_FILE, CODER_DOMAIN, CADDY_ACME_EMAIL, CADDY_ROUTE53_*, and a valid minimal IAM policy JSON between BEGIN/END markers"
    - "README has a '### Production: Caddy reverse proxy (Let's Encrypt wildcard)' section: prerequisites (DNS apex + wildcard, security group 80/443 incl. the host's own IP, IAM user + policy), .env settings, `docker compose up -d --build`, verification (curl, openssl SAN check, caddy logs, 7080 on loopback). The reverse-proxy contract paragraph mentions the shipped override, and the first-admin section explains CODER_DISABLE_PASSWORD_AUTH with wording that matches the pinned v2.39.7 `--help` text"
    - "The real .env is never read or printed (every `docker compose config` gate uses a dummy --env-file), and nothing is pushed"
  artifacts:
    - path: proxy/caddy/Dockerfile
      provides: "Pinned multi-stage xcaddy build: caddy:2.11.9-builder + caddy-dns/route53@v1.6.3 -> caddy:2.11.9 with the Caddyfile baked in"
      contains: "github.com/caddy-dns/route53@v1.6.3"
    - path: proxy/caddy/Caddyfile
      provides: "Apex + wildcard site, DNS-01 via route53, reverse_proxy coder:7080 with flush_interval -1"
      contains: "reverse_proxy coder:7080"
    - path: compose.caddy.yaml
      provides: "Compose merge file: caddy service + loopback-only coder port via !override"
      contains: "!override"
    - path: compose.yaml
      provides: "CODER_TELEMETRY_ENABLE and CODER_DISABLE_PASSWORD_AUTH env passthrough"
      contains: "CODER_DISABLE_PASSWORD_AUTH"
    - path: .env.example
      provides: "Fixed OIDC scopes, telemetry/password-auth toggles, Caddy section + IAM policy"
      contains: "CODER_OIDC_SCOPES=openid,profile,email,offline_access"
    - path: README.md
      provides: "Caddy production section, updated proxy contract, password-auth break-glass"
      contains: "### Production: Caddy reverse proxy (Let's Encrypt wildcard)"
  key_links:
    - from: compose.caddy.yaml
      to: proxy/caddy/Dockerfile
      via: "caddy service `build: ./proxy/caddy` (context = proxy/caddy, so the Dockerfile COPYs the sibling Caddyfile)"
    - from: proxy/caddy/Caddyfile
      to: compose.yaml
      via: "`reverse_proxy coder:7080` resolves the coder service name on the shared default Compose network; this is why the loopback-only host publish does not break the proxy"
    - from: compose.caddy.yaml
      to: proxy/caddy/Caddyfile
      via: "CODER_DOMAIN and CADDY_ACME_EMAIL substituted at parse time via {$VAR}; CADDY_ROUTE53_* mapped to AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY / AWS_REGION, read by the AWS SDK default credential chain inside libdns/route53"
    - from: .env.example
      to: compose.caddy.yaml
      via: "COMPOSE_FILE=compose.yaml:compose.caddy.yaml activates the override for every `docker compose` call in the repo (scripts included); variable names match the ${VAR:?} references"
---

<objective>
Ship a production reverse proxy for the new host: Caddy terminates TLS with a Let's Encrypt wildcard certificate (apex + `*.` apps domain) obtained via Route 53 DNS-01. It ships as an opt-in Compose merge file, so the quickstart keeps working unchanged. Two config fixes come with it: the OIDC scopes regression in .env.example, and two new server toggles (telemetry, password auth) that the Google-only login setup needs.

Purpose: The user is standing up `coder.basis-europe.eu` on EC2 with Google-only login restricted to basis.cloud, a static Route 53 key (no instance role), and password login disabled after the first admin exists. The scaffold currently ships no proxy, so this makes the production path repeatable from the repo.

Output: proxy/caddy/Dockerfile, proxy/caddy/Caddyfile, compose.caddy.yaml (new); compose.yaml, .env.example, README.md (edited). Three atomic commits, not pushed.

Decision notes (Claude's discretion, documented for the coordinator):
- Route 53 credentials reach the plugin as AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY / AWS_REGION environment variables in the caddy container (mapped from the CADDY_ROUTE53_* names in .env), not as Caddyfile `{$VAR}` placeholders. The plugin README (v1.6.3, checked at planning time) lists env vars as a supported auth method. `{$VAR}` placeholders are substituted at adapt time, and Caddy persists the adapted JSON to /config/caddy/autosave.json on the caddy_config volume, so placing keys in the Caddyfile would write the secret to disk. Env-only credentials never enter the config. The .env names stay CADDY_ROUTE53_* as specified; only the delivery path differs from the task description.
- `pull_policy: build` on the caddy service. Measured at planning time: without it, `docker compose pull` exits 1 (pull access denied for the local-only image), which would break the README's "pull a newer image" routine once COMPOSE_FILE includes the override. With it, pull reports "Skipped", and `up -d` rebuilds from cache, so Caddyfile edits apply on a plain `docker compose up -d`.
- `hosted_zone_id` is not configured: the plugin discovers the zone via ListHostedZonesByName, which the IAM policy allows.
</objective>

<execution_context>
@~/.claude/gsd-core/workflows/execute-plan.md
@~/.claude/gsd-core/templates/summary.md
</execution_context>

<context>
@.planning/STATE.md
@CLAUDE.md
@compose.yaml
@.env.example

Facts verified at planning time (2026-12-20, HEAD 28c55de):
- Docker Hub has `caddy:2.11.9` and `caddy:2.11.9-builder`. caddy-dns/route53 has tag `v1.6.3` (latest). Its README requires module >= 1.6 for Caddy >= 2.10. Caddyfile fields are `access_key_id`, `secret_access_key`, `region` (defaults to $AWS_REGION, then us-east-1), `wait_for_route53_sync` (default false since 1.6.2), `hosted_zone_id` (optional, discovered otherwise). Auth methods include env vars AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY / AWS_REGION. Module ID is `dns.providers.route53`. Its minimal TXT-only IAM policy: ListHostedZonesByName + ListHostedZones on `*`; ListResourceRecordSets on the hostedzone ARN; GetChange on `arn:aws:route53:::change/*`; ChangeResourceRecordSets on the hostedzone ARN with conditions `ForAllValues:StringEquals route53:ChangeResourceRecordSetsRecordTypes = TXT` and `ForAllValues:StringLike route53:ChangeResourceRecordSetsNormalizedRecordNames = _acme-challenge.*`.
- The official `caddy:2.11.9` image CMD is `caddy run --config /etc/caddy/Caddyfile --adapter caddyfile` (WORKDIR /srv). `caddy list-modules --versions` prints `<module> <version>` per line. `caddy fmt <file>` prints the formatted file to stdout (tab indentation).
- Local Docker 29.7.2 / Compose v5.3.1, jq at /usr/bin/jq. The `ports: !override` merge was tested: it yields exactly one coder port with host_ip 127.0.0.1. `docker compose stop coder` does NOT stop a dependent service, so scripts/restore.sh's stop/start of coder leaves caddy running.
- Coder v2.34.6 `server --help` for `--disable-password-auth` says owners can still sign in with a password "regardless of this setting to avoid potential lock out", and points to `create-admin` for lock-out recovery. The current web docs instead say "unset the option, restart, and use `coder server create-admin-user`". `coder server create-admin-user` exists (flags --username/--email/--password, $CODER_PG_CONNECTION_URL). The pinned v2.39.7 text MUST be re-checked (Task 3).
- `CODER_TELEMETRY_ENABLE` default is true (Coder CLI reference).
</context>

<tasks>

<task type="tracer">
  <name>Task 1: Caddy image + Caddyfile + compose.caddy.yaml, wired to coder:7080 end to end (tracer)</name>
  <files>proxy/caddy/Dockerfile, proxy/caddy/Caddyfile, compose.caddy.yaml</files>
  <precondition>A local Docker daemon is running and can reach Docker Hub and the Go module proxy (`docker info` succeeds); without it, stop and report rather than skipping the build gates.</precondition>
  <action>
SECRET GUARD for this whole plan: never read, cat, grep or source the real `.env`. Every `docker compose ... config` call MUST pass `--env-file <dummy file>`, because a bare `docker compose config` in the repo root loads `.env` and prints its secrets.

1. proxy/caddy/Dockerfile (new). Header comment: what it builds, why a custom build is needed (the stock image has no DNS provider modules, and the wildcard certificate needs DNS-01), how to bump (change both caddy tags together and the image tag in compose.caddy.yaml; the route53 module must stay >= v1.6 for Caddy >= 2.10, per its README). Stage 1 `FROM caddy:2.11.9-builder AS builder`, then `RUN xcaddy build --with github.com/caddy-dns/route53@v1.6.3`. Stage 2 `FROM caddy:2.11.9`, `COPY --from=builder /usr/bin/caddy /usr/bin/caddy`, `COPY Caddyfile /etc/caddy/Caddyfile`. Keep the literal tags in the FROM lines. Do NOT declare an ARG named CADDY_VERSION: the builder image exports that name as an env var that xcaddy reads, and an in-stage ARG would shadow it. Do not override CMD; the base CMD already runs /etc/caddy/Caddyfile.

2. proxy/caddy/Caddyfile (new), tab-indented, so that `caddy fmt` produces no diff. Contents:
   - A header comment: env vars read (CODER_DOMAIN = bare host without scheme, CADDY_ACME_EMAIL; Route 53 credentials come only from AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY / AWS_REGION in the container environment, set by compose.caddy.yaml, which keeps them out of Caddy's autosaved JSON config); and that edits apply on `docker compose up -d` (the image is rebuilt from cache).
   - Global options block with `email {$CADDY_ACME_EMAIL}`.
   - One site block addressed `{$CODER_DOMAIN}, *.{$CODER_DOMAIN}`, containing:
     - `tls` with `dns route53` and no credential subdirectives. Use the bare one-line form. Only if the adapter rejects it, use an empty `{ }` block; README v1.6.3 shows that form for instance roles.
     - `reverse_proxy coder:7080` with `flush_interval -1`.
   - A comment above reverse_proxy that records why no header directives are needed. Before writing it, check https://caddyserver.com/docs/caddyfile/directives/reverse_proxy ("Headers" and "Streaming" sections) and write down only what that page confirms. Expected: Caddy passes the incoming Host through unchanged; it sets X-Forwarded-For, X-Forwarded-Proto and X-Forwarded-Host; flush_interval -1 disables response buffering (terminal and log streaming); and the proxy handles protocol upgrades. For upgrades, state explicitly that any `Upgrade` token passes, covering websocket and Coder's `Upgrade: derp`, only if the docs or the Caddy source (`reverseproxy` handleUpgradeResponse) confirm it; otherwise cite Coder's official Caddy tutorial (https://coder.com/docs/tutorials/reverse-proxy-caddy), which uses a plain `reverse_proxy coder:7080`. Also note that HTTP to HTTPS redirects on :80 are automatic.

3. compose.caddy.yaml (new, Compose merge file). Header comment: activation via `COMPOSE_FILE=compose.yaml:compose.caddy.yaml` in .env (Compose reads COMPOSE_FILE from the project .env, so the scripts in scripts/ pick it up too) or via explicit `-f compose.yaml -f compose.caddy.yaml`. Also say it needs Docker Compose 2.24.4+ for `!override`; confirm that version against https://docs.docker.com/reference/compose-file/merge/ before writing it.
   - `services.coder.ports: !override` with the single entry "127.0.0.1:7080:7080". Comment: plain HTTP 7080 must not be reachable from the internet and bypass TLS; Caddy reaches coder over the Compose network; host-local `curl http://127.0.0.1:7080/healthz` still works. Do NOT touch the coder image reference (CLAUDE.md constraint); this file overrides ports only.
   - `services.caddy`:
     - `build: ./proxy/caddy`, `image: coder-caddy:2.11.9-route53`, `pull_policy: build` (comment with the measured reason from the objective's decision notes), `restart: unless-stopped`.
     - ports "80:80", "443:443", "443:443/udp" (comment: 80 serves the HTTP to HTTPS redirect, ACME uses DNS-01 so 80 is not needed for issuance, and 443/udp is HTTP/3 and optional in the security group).
     - environment:
       - CODER_DOMAIN: "${CODER_DOMAIN:?...}"
       - CADDY_ACME_EMAIL: "${CADDY_ACME_EMAIL:?...}"
       - AWS_ACCESS_KEY_ID: "${CADDY_ROUTE53_ACCESS_KEY_ID:?...}"
       - AWS_SECRET_ACCESS_KEY: "${CADDY_ROUTE53_SECRET_ACCESS_KEY:?...}"
       - AWS_REGION: "${CADDY_ROUTE53_REGION:-us-east-1}"
       Each `:?` gets a short hint that names the .env variable. Comment: Route 53 is global and us-east-1 is the plugin default. The AWS_* names exist only inside this container, which avoids collisions with BACKUP_AWS_* and with host tooling.
     - volumes `caddy_data:/data` (certificates + ACME account; comment: do not delete, Let's Encrypt rate limits) and `caddy_config:/config`.
     - `depends_on: coder: condition: service_healthy`.
   - Top-level `volumes:` declaring caddy_data and caddy_config.

4. Commit: `feat(quick-261220-ern): Caddy reverse proxy override with Route 53 DNS-01 wildcard (tracer)`. Do not push.
  </action>
  <verify>
    <automated>T=$(mktemp -d) && printf '%s\n' CODER_DOMAIN=coder.example.test CADDY_ACME_EMAIL=ops@example.test CADDY_ROUTE53_ACCESS_KEY_ID=AKIAERNDUMMY00000000 CADDY_ROUTE53_SECRET_ACCESS_KEY=ern-dummy-secret > "$T/ok.env" && docker compose --env-file "$T/ok.env" -f compose.yaml -f compose.caddy.yaml config --format json > "$T/cfg.json" && jq -e '(.services.coder.ports | length == 1) and (.services.coder.ports[0].host_ip == "127.0.0.1") and (.services.coder.ports[0].published == "7080") and (.services.coder.image == "ghcr.io/coder/coder:v2.39.7") and (.services.caddy.image == "coder-caddy:2.11.9-route53") and (.services.caddy.pull_policy == "build") and ([.services.caddy.ports[] | "\(.published)/\(.protocol)"] | sort == ["443/tcp","443/udp","80/tcp"]) and (.services.caddy.depends_on.coder.condition == "service_healthy") and (.services.caddy.environment.AWS_ACCESS_KEY_ID == "AKIAERNDUMMY00000000") and (.services.caddy.environment.AWS_REGION == "us-east-1") and (.services.caddy.environment.CODER_DOMAIN == "coder.example.test")' "$T/cfg.json" && grep -v '^CADDY_ROUTE53_SECRET' "$T/ok.env" > "$T/bad.env" && ! docker compose --env-file "$T/bad.env" -f compose.yaml -f compose.caddy.yaml config >/dev/null 2>&1 && echo COMPOSE-MERGE-OK # [HEAD=error:1 EXPECT==0 @28c55de] (compose.caddy.yaml absent at HEAD)</automated>
    <automated>T=$(mktemp -d) && E="-e CODER_DOMAIN=coder.example.test -e CADDY_ACME_EMAIL=ops@example.test -e AWS_ACCESS_KEY_ID=AKIAERNDUMMY00000000 -e AWS_SECRET_ACCESS_KEY=ern-dummy-secret" && docker build -q -t coder-caddy:ern-verify proxy/caddy > /dev/null && docker run --rm coder-caddy:ern-verify caddy version > "$T/ver" && grep -q '^v2\.11\.9' "$T/ver" && docker run --rm coder-caddy:ern-verify caddy list-modules --versions > "$T/mods" && grep -Eq '^dns\.providers\.route53[[:space:]]+v1\.6\.3' "$T/mods" && docker run --rm $E coder-caddy:ern-verify caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile && docker run --rm coder-caddy:ern-verify caddy fmt /etc/caddy/Caddyfile > "$T/fmt" && diff proxy/caddy/Caddyfile "$T/fmt" && docker run --rm $E coder-caddy:ern-verify caddy adapt --config /etc/caddy/Caddyfile --adapter caddyfile > "$T/adapted.json" 2> "$T/adapt.err" && jq -e 'any(.. | objects; .name? == "route53") and any(.. | objects | .dial? // empty; . == "coder:7080") and any(.. | objects | .flush_interval? // empty; . == -1) and any(.. | objects | .host? // empty | .[]?; . == "*.coder.example.test") and any(.. | objects | .host? // empty | .[]?; . == "coder.example.test") and any(.. | objects | .email? // empty; . == "ops@example.test") and (tostring | contains("ern-dummy-secret") | not)' "$T/adapted.json" && docker image rm coder-caddy:ern-verify > /dev/null && echo CADDY-IMAGE-OK # [HEAD=error:1 EXPECT==0 @28c55de] (proxy/caddy absent at HEAD; build takes 1-3 min)</automated>
    <human-check>Live gate (operator, on the EC2 host after Task 2's .env settings are in place): `docker compose up -d --build`, then `docker compose logs caddy` shows certificates obtained for both the apex and the wildcard name, and `curl -I https://$CODER_DOMAIN` answers over a valid certificate.</human-check>
  </verify>
  <done>The merged compose config binds coder to 127.0.0.1:7080 only and defines a caddy service with 80/443/443-udp, pull_policy build, service_healthy dependency and required-variable guards. The image builds as Caddy v2.11.9 with dns.providers.route53 v1.6.3. The Caddyfile validates, is fmt-clean, proxies apex + wildcard to coder:7080 with flush_interval -1, and its adapted JSON carries no AWS secret. Committed, not pushed.</done>
</task>

<task type="auto">
  <name>Task 2: compose.yaml toggles + .env.example (OIDC scopes fix, Caddy section, IAM policy, telemetry, password auth)</name>
  <files>compose.yaml, .env.example</files>
  <action>
SECRET GUARD applies (see Task 1): edit .env.example only and never touch .env.

1. compose.yaml, coder `environment` only (the image line, ports and everything else stay byte-identical):
   - Directly after CODER_AI_GATEWAY_ENABLED, add `CODER_TELEMETRY_ENABLE: "${CODER_TELEMETRY_ENABLE:-true}"` with a one-line comment: anonymized usage telemetry to Coder; true is Coder's own default; set false in .env to opt out.
   - Directly after CODER_OIDC_EMAIL_DOMAIN, add `CODER_DISABLE_PASSWORD_AUTH: "${CODER_DISABLE_PASSWORD_AUTH:-false}"` with a short comment: default false keeps the first-run admin setup working; set true once an identity provider (Google OIDC) owns sign-in; break-glass in README "First-admin bootstrap".

2. .env.example:
   - Replace the CODER_OIDC_SCOPES line with `CODER_OIDC_SCOPES=openid,profile,email,offline_access`. Add a comment above it: a value in .env overrides the compose default, and without offline_access Google issues no refresh token, so Coder ends the session at Google's 1-hour token expiry (the "logged out after an hour" symptom). Existing users must sign out and in once to re-consent. Keep `CODER_OIDC_EMAIL_DOMAIN=basis.cloud` exactly as it is; it enforces the basis.cloud-only rule the user asked for.
   - In the OIDC section, after the email domain, add an active `CODER_DISABLE_PASSWORD_AUTH=false` line with a comment covering:
     - when to flip it: only after a Google (basis.cloud) user has signed in and holds the Owner role;
     - how to apply it: `docker compose up -d coder`;
     - break-glass: over SSH set it back to false and run `docker compose up -d coder`; if no password-capable owner remains, run `docker compose exec coder coder server create-admin-user`;
     - a pointer to README "First-admin bootstrap" for owner behavior. Do not state owner behavior here; Task 3 verifies it against the pinned version.
   - In the Coder Server section, after CODER_AI_GATEWAY_ENABLED, add an active `CODER_TELEMETRY_ENABLE=true` with a one-line comment (set false to opt out of Coder's anonymized usage telemetry).
   - New commented section titled `# ── Reverse proxy: Caddy (optional, production) ──` (match the existing box-drawing header style), placed after the Google login (OIDC) section and before PostgreSQL. All lines are commented out, so the quickstart is unaffected. It contains:
     (a) a short explanation: compose.caddy.yaml adds a Caddy service that obtains a Let's Encrypt certificate for CODER_DOMAIN and *.CODER_DOMAIN via Route 53 DNS-01 and publishes coder on 127.0.0.1:7080 only; details in README "Production: Caddy reverse proxy (Let's Encrypt wildcard)";
     (b) `# COMPOSE_FILE=compose.yaml:compose.caddy.yaml` as its own line, exactly;
     (c) `# CODER_DOMAIN=coder.example.com`, with a note that it must be the bare host of CODER_ACCESS_URL and the suffix of CODER_WILDCARD_ACCESS_URL;
     (d) `# CADDY_ACME_EMAIL=ops@example.com`;
     (e) `# CADDY_ROUTE53_ACCESS_KEY_ID=AKIAXXXXXXXXXXXXXXXX`, `# CADDY_ROUTE53_SECRET_ACCESS_KEY=replace-with-the-route53-secret`, and `# CADDY_ROUTE53_REGION=us-east-1` (optional; Route 53 is global);
     (f) a note that this is a dedicated IAM user (manual setup, no instance role) whose key can only write `_acme-challenge` TXT records in one hosted zone; it is separate from the BACKUP_AWS_* writer key;
     (g) the minimal IAM policy JSON. Every line is prefixed with `# `. The block starts with a line `# BEGIN caddy-route53-iam-policy` and ends with a line `# END caddy-route53-iam-policy`. The JSON is the plugin README's TXT-only policy: Version 2012-10-17, four statements as listed in the context section, and the hosted zone written as `arn:aws:route53:::hostedzone/REPLACE_WITH_HOSTED_ZONE_ID` in both places. Add a one-line hint that the zone ID is in the Route 53 console under the parent zone of CODER_DOMAIN.

3. Commit: `feat(quick-261220-ern): telemetry and password-auth toggles, OIDC scopes fix, Caddy env docs`. Do not push.
  </action>
  <verify>
    <automated>T=$(mktemp -d) && git show 28c55de:compose.yaml > "$T/base.yaml" && docker compose --env-file /dev/null --project-directory . -f "$T/base.yaml" config > "$T/a" && docker compose --env-file /dev/null -f compose.yaml config > "$T/b" && diff "$T/a" "$T/b" > "$T/d"; awk '/^[<>]/{n++} END{exit n!=2}' "$T/d" && grep -q '^> *CODER_TELEMETRY_ENABLE: "true"$' "$T/d" && grep -q '^> *CODER_DISABLE_PASSWORD_AUTH: "false"$' "$T/d" && echo COMPOSE-DELTA-OK # [HEAD=error:1 EXPECT==0 @28c55de] (awk exit; the diff has 0 changed lines at HEAD, 2 expected)</automated>
    <automated>grep -qx 'CODER_OIDC_SCOPES=openid,profile,email,offline_access' .env.example && awk '/^CODER_OIDC_SCOPES=/{n++} END{exit n!=1}' .env.example && grep -qx 'CODER_OIDC_EMAIL_DOMAIN=basis.cloud' .env.example && grep -qx 'CODER_DISABLE_PASSWORD_AUTH=false' .env.example && grep -qx 'CODER_TELEMETRY_ENABLE=true' .env.example && grep -qx '# COMPOSE_FILE=compose.yaml:compose.caddy.yaml' .env.example && grep -q '^# CADDY_ROUTE53_SECRET_ACCESS_KEY=' .env.example && echo ENV-EXAMPLE-OK # [HEAD=error:1 EXPECT==0 @28c55de] (offline_access line absent at HEAD; the email-domain check inside is a guard, GUARD MUTATION: removing or changing the basis.cloud line)</automated>
    <automated>T=$(mktemp -d) && sed -n '/^# BEGIN caddy-route53-iam-policy$/,/^# END caddy-route53-iam-policy$/p' .env.example | sed '1d;$d' | sed 's/^# \{0,1\}//' > "$T/policy.json" && jq -e '.Version == "2012-10-17" and (.Statement | length == 4) and ([.Statement[].Action] | flatten | sort == ["route53:ChangeResourceRecordSets","route53:GetChange","route53:ListHostedZones","route53:ListHostedZonesByName","route53:ListResourceRecordSets"]) and (tostring | contains("_acme-challenge.*")) and (tostring | contains("arn:aws:route53:::change/*"))' "$T/policy.json" && echo IAM-POLICY-OK # [HEAD=error:4 EXPECT==0 @28c55de] (no marker block at HEAD; jq on empty input)</automated>
  </verify>
  <done>Rendering compose.yaml alone differs from 28c55de only by the two new env lines. .env.example has the offline_access scopes (single CODER_OIDC_SCOPES line), basis.cloud email domain intact, active telemetry and password-auth toggles with break-glass text, and a commented Caddy section with COMPOSE_FILE, CODER_DOMAIN, CADDY_ACME_EMAIL, CADDY_ROUTE53_* and a jq-valid 4-statement IAM policy between markers. Committed, not pushed.</done>
</task>

<task type="auto">
  <name>Task 3: README — Caddy production section, proxy-contract update, password-auth break-glass</name>
  <files>README.md</files>
  <action>
Use generic example names (coder.example.com, ops@example.com) throughout; do not put the real host or domain into committed docs.

0. Verify the pinned password-auth semantics first. Run `docker run --rm --entrypoint /opt/coder ghcr.io/coder/coder:v2.39.7 server --help` and read the `--disable-password-auth` paragraph. This pulls the pinned image, which is fine; v2.34.6 is cached locally but is not the pinned version. Base the README wording on that text, not on memory. If v2.39.7 still says owners can always sign in with a password, write that plainly. In that case, password login is fully gone for everyone else, but the bootstrap admin (an Owner) keeps a password path. To close it, once a Google user holds Owner, suspend the bootstrap password account (or demote it) in Users. If the text instead says passwords are disabled for everyone, write the unset-and-restart break-glass. Either way, mention `docker compose exec coder coder server create-admin-user` (prompts for username/email/password, uses the container's CODER_PG_CONNECTION_URL) as the lock-out recovery.

1. "## First-admin bootstrap": add a short subsection or paragraph, "Google-only sign-in (disable password login)", covering:
   - the order: create the first admin on the setup screen; set the CODER_OIDC_* values (CODER_OIDC_EMAIL_DOMAIN=basis.cloud restricts sign-in to that domain); sign in with a Google account; promote that user to Owner; set CODER_DISABLE_PASSWORD_AUTH=true in .env; run `docker compose up -d coder`;
   - the verified owner behavior from step 0;
   - the break-glass procedure over SSH.

2. "## Reverse-proxy contract": replace the closing paragraph of that section (the one claiming the repo ships no proxy config file and pointing only at the Apache vhost). The replacement says the repo ships an opt-in Caddy override (compose.caddy.yaml + proxy/caddy/) that satisfies every row of the table, with a link to the new section, and that the Apache vhost remains as a template for hosts that already run Apache. Optionally adjust the Prerequisites bullet ("an external reverse proxy") to mention the shipped Caddy option.

3. New subsection `### Production: Caddy reverse proxy (Let's Encrypt wildcard)`, inserted directly BEFORE `### Production: Apache reverse proxy` (recommended path first). Fenced code blocks are fine in the README. Cover:
   - **What ships**: the three files and what each does. The caddy image is built locally (pinned Caddy 2.11.9 + caddy-dns/route53 v1.6.3). Coder is published on 127.0.0.1:7080 only once the override is active. Requires Compose 2.24.4+ (state the version Task 1 confirmed).
   - **Prerequisites**:
     - DNS A/AAAA records for the apex host and `*.` wildcard pointing at the host; use an Elastic IP so the address survives stop/start.
     - Security group inbound 80/tcp and 443/tcp, plus 443/udp optionally for HTTP/3. Workspaces reach CODER_ACCESS_URL through the host's public address, so if 443 is restricted by source, the host's own public IP must be allowed.
     - A dedicated IAM user with the policy from .env.example. Show the one-liner that extracts it: the sed pipeline between the BEGIN/END markers that strips the leading `# `, the same command Task 2's gate uses, writing to route53-policy.json. Then create an access key for that user (manual console steps are fine; no automation).
   - **.env settings** (code block):
     - `COMPOSE_FILE=compose.yaml:compose.caddy.yaml`
     - `CODER_ACCESS_URL=https://coder.example.com`
     - `CODER_WILDCARD_ACCESS_URL=*.coder.example.com`
     - `CODER_DOMAIN=coder.example.com`
     - `CADDY_ACME_EMAIL`
     - `CADDY_ROUTE53_ACCESS_KEY_ID` and `CADDY_ROUTE53_SECRET_ACCESS_KEY`
     - the Google OAuth redirect URI `https://coder.example.com/api/v2/users/oidc/callback`
   - **Start**: `docker compose up -d --build`.
   - **Verify**:
     - `docker compose ps` (caddy up, coder healthy);
     - `docker compose logs caddy` shows certificates obtained for both names;
     - `curl -I https://coder.example.com`;
     - an `openssl s_client -connect coder.example.com:443 -servername test.coder.example.com </dev/null 2>/dev/null | openssl x509 -noout -ext subjectAltName` check whose output lists `DNS:*.coder.example.com`;
     - `docker compose port coder 7080` prints 127.0.0.1:7080.
   - **Operations notes**:
     - Caddyfile edits apply on `docker compose up -d` (pull_policy build rebuilds from cache), and `docker compose pull` skips the caddy image.
     - Never delete the caddy_data volume (certificates + ACME account; Let's Encrypt rate limits).
     - Credentials go to the caddy container as env only and never into Caddy's saved config.
     - To upgrade Caddy, bump both Dockerfile tags and the image tag in compose.caddy.yaml.

4. Commit: `docs(quick-261220-ern): README Caddy reverse proxy section and password-auth break-glass`. Do not push.
  </action>
  <verify>
    <automated>grep -qx "### Production: Caddy reverse proxy (Let's Encrypt wildcard)" README.md && ! grep -q 'No proxy configuration is shipped as a standalone file' README.md && grep -q 'compose.caddy.yaml' README.md && grep -q 'CODER_DISABLE_PASSWORD_AUTH' README.md && grep -q 'create-admin-user' README.md && grep -q 'subjectAltName' README.md && grep -q 'BEGIN caddy-route53-iam-policy' README.md && awk '/^### Production: Caddy reverse proxy/{c=NR} /^### Production: Apache reverse proxy/{a=NR} END{exit !(c && a && c < a)}' README.md && echo README-OK # [HEAD=error:1 EXPECT==0 @28c55de] (Caddy heading absent at HEAD; old contract sentence present at HEAD)</automated>
  </verify>
  <done>README has the Caddy section before the Apache one, with prerequisites, .env settings, start, verify and operations notes. The contract paragraph points to the shipped override. The first-admin section documents Google-only sign-in, the CODER_DISABLE_PASSWORD_AUTH flip and the break-glass, with owner behavior matching the v2.39.7 help text. Committed, not pushed.</done>
</task>

</tasks>

<threat_model>
## Trust Boundaries

| Boundary | Description |
|----------|-------------|
| internet -> caddy :80/:443 | Untrusted clients; TLS terminates here |
| caddy -> coder:7080 | Plain HTTP on the private Compose network |
| host -> internet :7080 | Must be closed; only loopback publish allowed with the override |
| caddy -> AWS Route 53 API | Static IAM key leaves the host |
| repo -> git remote | .env secrets must never be committed or printed in gates |

## STRIDE Threat Register

| Threat ID | Category | Component | Severity | Disposition | Mitigation Plan |
|-----------|----------|-----------|----------|-------------|-----------------|
| T-ern-01 | Information disclosure / Elevation | Route 53 IAM key | high | mitigate | TXT-only `_acme-challenge.*` policy on one hosted zone (Task 2 jq gate checks the 4 statements). Key lives only in gitignored .env and reaches the caddy container as AWS_* env, never the Caddy config or autosave.json (Task 1 adapt gate asserts the dummy secret is absent). Dedicated user, separate from BACKUP_AWS_* |
| T-ern-02 | Information disclosure / Spoofing | Coder plain-HTTP 7080 exposed publicly, bypassing TLS | high | mitigate | `ports: !override` publishes 127.0.0.1:7080 only (Task 1 jq gate: exactly one port, host_ip 127.0.0.1) |
| T-ern-03 | Elevation of privilege | Password login on an internet-facing server | medium | mitigate | CODER_DISABLE_PASSWORD_AUTH toggle + documented order and break-glass. The owner password path is described per the verified v2.39.7 help text, with suspending the bootstrap account to close it. CODER_OIDC_EMAIL_DOMAIN=basis.cloud guard (Task 2 gate) |
| T-ern-04 | Information disclosure | Gates printing secrets via `docker compose config` | medium | mitigate | Every config gate passes a dummy `--env-file`; the plan forbids reading .env |
| T-ern-05 | Denial of service | Let's Encrypt rate limits after certificate loss | low | mitigate | caddy_data named volume persists certificates and the ACME account; README warns not to delete it |
| T-ern-06 | Spoofing | Client-supplied X-Forwarded-* headers | low | accept | Caddy does not trust inbound forwarded headers by default and sets its own. Coder does not trust proxy headers (CODER_PROXY_TRUSTED_HEADERS unset), so audit logs show the proxy IP: an accepted trade-off, out of scope |
| T-ern-SC | Tampering | Build-time supply chain (official caddy images, Go module caddy-dns/route53) | medium | mitigate | Pinned tags caddy:2.11.9 / 2.11.9-builder (Docker official image) and route53@v1.6.3 (caddy-dns org, referenced by Coder's own Caddy tutorial); Go module checksums verified by sum.golang.org during xcaddy build. No npm/pip/cargo installs, so the package-legitimacy gate does not apply |
</threat_model>

<verification>
- All five `<automated>` gates above pass from the repo root (Task 1 needs a running Docker daemon and network; build 1-3 min).
- `git log --oneline -3` shows the three task commits; `git status` is clean; nothing pushed.
- `git diff 28c55de --stat` lists only the six files in files_modified (plus .planning artifacts).
- Live gate (operator, end of phase, on the host): `docker compose up -d --build`, certificates issued for the apex and wildcard names, `curl -I https://<domain>` OK, the openssl SAN check lists the wildcard, `docker compose port coder 7080` prints 127.0.0.1:7080, Google sign-in limited to basis.cloud works.
</verification>

<success_criteria>
- Opt-in Caddy override that issues an apex + wildcard Let's Encrypt certificate via Route 53 DNS-01 and proxies to coder:7080 with streaming and upgrades intact.
- Coder 7080 reachable only on loopback when the override is active; quickstart unchanged otherwise.
- OIDC scopes regression fixed; telemetry and password-auth toggles exposed and documented, with a break-glass that matches the pinned Coder version.
- README documents the full production path for the new host without real domains or secrets.
</success_criteria>

<output>
Create `.planning/quick/261220-ern-production-caddy-reverse-proxy-le-wildca/261220-ern-SUMMARY.md` when done
</output>
