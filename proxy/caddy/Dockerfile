# Caddy with the Route 53 DNS provider, for the production reverse proxy.
#
# Why a custom build: the stock caddy image ships no DNS provider modules, and a
# wildcard certificate (apex + *.apps domain) can only be issued via the ACME
# DNS-01 challenge. This builds Caddy with github.com/caddy-dns/route53 and bakes
# in the Caddyfile next to it.
#
# Used by compose.caddy.yaml (build: ./proxy/caddy). See README, "Production:
# Caddy reverse proxy (Let's Encrypt wildcard)".
#
# Bumping: change BOTH caddy tags below together (builder and runtime must match)
# and the image tag in compose.caddy.yaml. The route53 module must stay >= v1.6
# for Caddy >= 2.10 (per the module README).
#
# Note: no ARG named CADDY_VERSION here. The builder image exports that name as an
# env var that xcaddy reads, and an in-stage ARG would shadow it.

FROM caddy:2.11.9-builder AS builder

RUN xcaddy build --with github.com/caddy-dns/route53@v1.6.3

FROM caddy:2.11.9

COPY --from=builder /usr/bin/caddy /usr/bin/caddy
COPY Caddyfile /etc/caddy/Caddyfile
