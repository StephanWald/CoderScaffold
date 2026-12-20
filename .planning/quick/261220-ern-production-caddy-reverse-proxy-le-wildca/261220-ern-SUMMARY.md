---
phase: quick-261220-ern
plan: 01
subsystem: infra
tags: [caddy, letsencrypt, route53, docker-compose, oidc]
requires: []
provides:
  - "Opt-in Caddy reverse proxy override (apex + wildcard Let's Encrypt cert via Route 53 DNS-01)"
  - "CODER_TELEMETRY_ENABLE and CODER_DISABLE_PASSWORD_AUTH toggles"
affects: [compose.yaml, .env.example, README.md]
tech-stack:
  added: ["caddy 2.11.9 (xcaddy build)", "caddy-dns/route53 v1.6.3"]
  patterns: ["Compose merge file with !override via COMPOSE_FILE"]
key-files:
  created: [proxy/caddy/Dockerfile, proxy/caddy/Caddyfile, compose.caddy.yaml]
  modified: [compose.yaml, .env.example, README.md]
key-decisions:
  - "Route 53 credentials reach caddy as AWS_* env only (mapped from CADDY_ROUTE53_*), never as Caddyfile placeholders, so they never land in autosave.json"
  - "pull_policy: build on the caddy service so docker compose pull does not fail for the local-only image"
  - "hosted_zone_id not configured; the plugin discovers the zone"
status: complete
commits: 3
plan_head_before: 28c55de
plan_head_after: 510d9dc
actuals:
  tasks: 3
  commits: 3
---

# Phase quick-261220-ern Plan 01: Production Caddy reverse proxy Summary

Opt-in Caddy override that issues an apex + wildcard Let's Encrypt certificate via Route 53 DNS-01, plus the OIDC scopes fix and telemetry/password-auth toggles.

## Commits

| Task | Commit | Description |
|------|--------|-------------|
| 1 (tracer) | edcddbb | proxy/caddy/Dockerfile, proxy/caddy/Caddyfile, compose.caddy.yaml |
| 2 | 9bd40ff | compose.yaml toggles, .env.example (scopes, Caddy section, IAM policy) |
| 3 | 510d9dc | README Caddy section, contract update, Google-only sign-in + break-glass |

## What was built

- Image builds as Caddy v2.11.9 with `dns.providers.route53 v1.6.3`. Caddyfile validates, is `caddy fmt` clean, serves `CODER_DOMAIN` and `*.CODER_DOMAIN`, proxies to `coder:7080` with `flush_interval -1`; adapted JSON contains no AWS secret.
- `compose.caddy.yaml`: coder published on `127.0.0.1:7080` only (`ports: !override`), caddy on 80/443/443-udp, `service_healthy` dependency, `pull_policy: build`, required-variable guards (missing domain, email or Route 53 key makes `config` fail).
- `compose.yaml` alone differs from 28c55de by exactly two env lines.
- `.env.example`: `CODER_OIDC_SCOPES=openid,profile,email,offline_access`, `CODER_OIDC_EMAIL_DOMAIN=basis.cloud` kept, telemetry and password-auth toggles, commented Caddy section with a jq-valid 4-statement IAM policy between BEGIN/END markers.
- README: Caddy section before the Apache one, contract paragraph updated, first-admin "Google-only sign-in" subsection with break-glass.

## Verification

All five automated gates passed (COMPOSE-MERGE-OK, CADDY-IMAGE-OK, COMPOSE-DELTA-OK, ENV-EXAMPLE-OK, IAM-POLICY-OK) plus README-OK. Dummy env files only; the real `.env` was never read. The validation image `coder-caddy:ern-verify` was removed.

Not done (needs the host): the live gate (`docker compose up -d --build` on EC2, certificate issuance for apex + wildcard, `curl -I`, SAN check, Google sign-in limited to basis.cloud).

## Deviations from Plan

### Auto-fixed Issues

**1. [Rule 1 - Bug] Caddyfile not fmt-clean**
- **Found during:** Task 1 gate
- **Issue:** `caddy fmt` removes the blank line between the header comment and the global options block.
- **Fix:** removed that blank line. Gate now passes.
- **Files modified:** proxy/caddy/Caddyfile (part of commit edcddbb)

### Other notes

- **Pinned help text read from source, not the image.** `docker run ghcr.io/coder/coder:v2.39.7 server --help` failed with `denied` from ghcr.io (the pinned tag is not cached locally and ghcr rejected the anonymous pull, for v2.34.6 too). The text was taken instead from the golden file `cli/testdata/coder_server_--help.golden` at git tag v2.39.7. It says `--disable-password-auth` "applies to all users, including owners", with recovery by unsetting the option, restarting, and using `coder server create-admin-user`. The v2.34.6 behavior the plan cited (owners can still sign in) no longer holds, so the README documents the unset-and-restart break-glass, not the suspend-the-bootstrap-account path. Worth a re-check against the real image on the host.
- **Compose minimum version.** The Docker merge docs page does not state a minimum for `!override`. The README and compose.caddy.yaml say v2.24.4+ (the plan's figure). The only supporting evidence found is the v2.24.4 release note "bump compose-go to fix multiple compose files merge issues". The local Compose v5.3.1 passes.
- **Tracer gate:** interactive mode with `human_verify_mode=end-of-phase`; automated gates were re-run end to end and passed. The plan's human-check is the operator live gate at the host, deferred to the end of the phase.
- The `tls` block in the Caddyfile is `tls { dns route53 }` (the `dns` subdirective needs the block form); no credential subdirectives are used.

## Known Stubs

None.

## Threat Flags

None beyond the plan's threat model (the T-ern-01 to T-ern-05 mitigations are in place).

## Self-Check: PASSED

Files found: proxy/caddy/Dockerfile, proxy/caddy/Caddyfile, compose.caddy.yaml, compose.yaml, .env.example, README.md. Commits found: edcddbb, 9bd40ff, 510d9dc. Nothing pushed.
