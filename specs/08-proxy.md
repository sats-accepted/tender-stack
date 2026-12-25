# Spec 08: Proxy

## Motivation

Spec 04 (Rejected) ruled out the host's web server because "the module
would write another service's configuration, and every host would repeat
the rewrite." `nixosModules.proxy` avoids both objections as an opt-in
separate module (`services.nginx` + `security.acme`) fronting VSS,
Esplora, and RGS that writes the rewrite once for every host without
changing any core service module's defaults.

Rejected:
- Embedding nginx or ACME config inside `vss-server`, `esplora`, or
  `rgs`: couples unrelated services to one web server and duplicates
  listener, certificate, and rate-limit configuration.
- Sharing one `server` block across ports 80 and 443: risks serving
  backends over plaintext HTTP or logging Esplora query URLs on
  redirect.
- Disabling TLS or allowing `sslCertificateKey` inside `/nix/store`:
  exposes private keys or backend traffic.

## Behaviour

- `services.lsp.proxy.enable` is `false` by default and enables
  `services.nginx` with `recommendedTlsSettings = true` (default) when
  turned on.
- `bindAddresses` (non-empty list of IPv4 or non-link-local IPv6
  addresses, excluding `::ffff:0:0/96` and `fe80::/10`, default
  `[ "127.0.0.1" ]`) are deduplicated and wildcard-collapsed per family.
  Explicit non-loopback non-wildcard addresses are awaited up to 60 s
  before `nginx -t` using `ip -o addr show to "$address" -tentative
  -dadfailed`, with `TimeoutStartSec` defaulting to `120s`.
- `firewall.managed` (default `true`) enforces the same three listener
  invariants as `nix/listener.nix` across `bindAddresses` and
  `firewall.interfaces`, opening TCP `443` (and TCP `80` when
  `httpRedirect` is `true`) on `firewall.interfaces` only.
- When `defaultServer` is `true` (default), nginx emits non-logging
  catch-all `default_server` blocks on port `443` (`rejectSSL = true`
  for `ssl_reject_handshake on`, plus `locations."/".return = "444"`
  for valid-SNI unknown-`Host` requests) and, when `httpRedirect` is
  `true`, on port `80` (`return 444`). Setting `defaultServer = false`
  weakens Esplora privacy unless the host provides its own non-logging
  `default_server` on ports `443` and `80` (otherwise unknown-`Host`
  requests fall to the first vhost, which may log the URL).
- Service vhosts are configured under `services.lsp.proxy.vss.<net>`
  (five networks), `services.lsp.proxy.esplora.<net>` (five networks),
  and `services.lsp.proxy.rgs.<net>` (four networks; `testnet4` is
  omitted to match spec 04). Domains must be unique case-insensitively
  across all enabled vhosts, and at least one vhost must be enabled.
- Rate limiting keys on IPv4 `/32` and IPv6 `/64` via
  `map $binary_remote_addr $lsp_rl_key`. `limit_req_status 429` (all
  service vhosts) and `limit_conn_status 429` (VSS vhosts) are set per
  service vhost rather than at `http {}` scope so unrelated host vhosts
  are unaffected.
- Every port-`443` service vhost uses `onlySSL = true`. When
  `httpRedirect` is `true` (default when HTTP-01 ACME is active), a
  separate port-`80` vhost (`<domain>-http`) redirects `/` to HTTPS
  with `301` and serves `/.well-known/acme-challenge/` when HTTP-01
  ACME is active.
- `acme.enable` (default `true`) configures `security.acme.certs.<domain>`
  with `email` and `acceptTerms = true` (defining
  `security.acme.acceptTerms = true` only when both `acme.enable` and
  `acme.acceptTerms` are `true`, so a host setting it globally does not
  hit a definition conflict):
  - HTTP-01 (`dnsProvider = null`): requires non-loopback
    `bindAddresses` and `httpRedirect = true`. Setting
    `acme.environmentFile` with `dnsProvider = null` fails evaluation.
  - DNS-01 (`dnsProvider != null`): sets `acmeRoot = null` on each
    443 vhost so `security.acme` receives `dnsProvider` alone, and
    accepts an optional `environmentFile` outside `/nix/store` without
    `%`.
- When `acme.enable = false`, every enabled vhost must set both
  `sslCertificate` (readable by user `nginx`) and `sslCertificateKey`
  (outside `/nix/store`, without `%`). Private keys are loaded via
  `systemd.services.nginx`'s `LoadCredential=` so `0600 root:root` keys
  stay readable by `nginx` without `chown`, and `RefreshOnReload =
  "extensions credentials"` refreshes those credential snapshots on
  `systemctl reload nginx` so cert+key rotation does not require a
  restart. Setting custom certs with `acme.enable = true` fails
  evaluation.
- Proxied VSS, Esplora, and HTTP-backed RGS locations set
  `recommendedProxySettings = false` so a host enabling
  `services.nginx.recommendedProxySettings = true` does not emit a
  duplicate `proxy_set_header Host`.
- Backend services must be enabled and bound to loopback unless
  `allowNonLoopbackBackend = true` (skipped for RGS when
  `rgs.<net>.http.enable = false`). Wildcard backend addresses map to
  `127.0.0.1` / `[::1]`.
- VSS vhosts allowlist only
  `^/vss/(getObject|putObjects|deleteObject|listKeyVersions)$`, return
  `404` on `/` (including `/metrics`), set `proxy_http_version 1.1`,
  `proxy_request_buffering off`, `limit_conn`, `limit_req`, and mirror
  `client_max_body_size` to `vss-server.<net>.maxRequestBodySize`
  (asserted non-null).
- Esplora vhosts disable `access_log` and set `error_log /dev/null crit`
  on both the `443` vhost and the port-`80` redirect vhost while
  `accessLog = false` (default).
- RGS vhosts serve only `^/snapshot/v2/(?<ts>[0-9]+)$` and return `404`
  on `/`. When `rgs.<net>.http.enable = false`, nginx serves
  `/var/lib/rgs-<net>/symlinks/v2/$ts.bin` directly and adds
  `rgs-<net>` to `systemd.services.nginx`'s `SupplementaryGroups`.

## Boundaries

The module owns `services.nginx`, `security.acme.certs.<domain>`, the
firewall ports on `firewall.interfaces`, and the `nginx` unit's
`ExecStartPre` bind wait, `LoadCredential`, and RGS `SupplementaryGroups`.
It does not own:
- DNS records, router port forwarding, or public reachability for
  ACME validation;
- DNS-01 provider credentials (`acme.environmentFile`);
- custom TLS certificates and keys when `acme.enable = false`;
- enabling or configuring backend services (it imports the VSS, Esplora,
  and RGS modules only for option access and assertions).

## Failure modes

- Explicit non-loopback `bindAddresses` missing or stuck in IPv6 DAD:
  `proxy-await-binds` fails before `nginx -t` after 60 s with the
  missing or tentative/dadfailed message, and systemd retries `nginx`.
- Backend stopped: nginx returns `502` on proxied vhosts; for Esplora
  with `accessLog = false`, the queried URL is not logged.
- Rate or connection limit exceeded: nginx returns HTTP `429` for the
  IPv4 `/32` or IPv6 `/64` bucket.
- Unknown SNI or unknown `Host` header (with `defaultServer = true`):
  port `443` rejects the TLS handshake on unknown SNI; on valid SNI with
  an unknown `Host`, HTTP/1.1 closes the connection (`444`) and HTTP/2
  returns `421 Misdirected Request`. Port `80` closes the connection
  (`444`).
- Large unauthenticated VSS POST bodies (under `maxRequestBodySize`):
  `vss-server` rejects unauthenticated headers before reading the body
  (`server/src/vss_service.rs:219-222`), so while nginx streams the body
  with `proxy_request_buffering off`, an early upstream close races
  between HTTP `401` and nginx `502` (`EPIPE`) without buffering to a
  temporary file.
- Missing custom `sslCertificateKey`: `LoadCredential=` fails `nginx`
  start.

## Constraints

- `services.lsp.proxy` stays closed by default (`enable = false`,
  `bindAddresses = [ "127.0.0.1" ]`, no firewall interfaces).
- Secret paths (`acme.environmentFile`, `sslCertificate`,
  `sslCertificateKey`) reject `/nix/store` paths and `%` characters.
- `rgs` omits `testnet4`, matching spec 04.

## Evidence

- Read 2026-12-25, nixpkgs `d33083e7` (`nginx/default.nix` and
  `security/acme/default.nix`): `nginx.service` runs as `User = nginx`
  (`nginx/default.nix:1656`), `rejectSSL = true` emits
  `ssl_reject_handshake on` (`nginx/default.nix:527-529`),
  `recommendedProxySettings` on locations inherits the global option and
  appends an include setting `Host` (`nginx/default.nix:593-595`),
  `acmeRoot = null` prevents emitting a conflicting `webroot` for
  DNS-01 (`nginx/default.nix:1804-1806`,
  `security/acme/default.nix:1243-1265`), and nixpkgs builds nginx with
  `--http-log-path=/var/log/nginx/access.log`
  (`pkgs/servers/http/nginx/generic.nix:149`).
- Read 2026-12-25, `systemd 262.2` `systemd.service(5)`:
  `RefreshOnReload=` defaults to `extensions`; setting
  `RefreshOnReload = "extensions credentials"` refreshes
  `LoadCredential=` files on service reload.
- `tests/proxy-assertions.nix` (2026-12-25) pins HTTP-01 and DNS-01 ACME
  evaluation, `acme.environmentFile` requiring `dnsProvider`,
  non-conflicting `security.acme.acceptTerms`,
  `recommendedProxySettings = false` (and single `Host` header per
  proxied location in rendered `nginx.conf`), per-vhost
  `limit_req_status`/`limit_conn_status 429` absent from `http {}`
  scope, firewall port generation (`[ 443 ]` and `[ 80 443 ]`) and
  mixed wildcard-collapse bind deduplication, duplicate
  case-insensitive domains, disabled and non-loopback backends, finite
  VSS `maxRequestBodySize`, ACME/custom certificate mutual exclusion,
  valid and invalid (`/nix/store`, `%`) secret paths, firewall
  invariants, omitted `rgs.testnet4`, `SupplementaryGroups`,
  `LoadCredential`, `RefreshOnReload`, and `ExecStartPre`
  `proxy-await-binds` ordering.
- `tests/proxy.nix` (2026-12-25) verifies late-assigned
  `bindAddresses` (`SubState == "start-pre"` before assignment and
  `NRestarts == "0"` after), `0600 root:root` custom keys via
  `LoadCredential` and live cert+key rotation via
  `systemctl reload nginx` preserving `MainPID`, VSS allowlist (`401`
  on `/vss/getObject`, `404` on `/metrics`), rendered
  `proxy_request_buffering off;` plus 10x 2 MiB unsigned POSTs returning
  `401` or `502` (due to `vss-server` `server/src/vss_service.rs:219-222`
  closing before draining the body on auth failure) with no `"a client
  request body is buffered to a temporary file"` warning under
  `services.nginx.logError = "stderr warn"` (confirmed to emit that
  warning when `proxy_request_buffering off;` is removed), an oversized
  5 MiB POST returning `413` (also serving as a journal error-log
  positive control logging `/vss/putObjects`), IPv6 `/64` rate-limit bucketing (`429`
  within `/64`, `200` from another `/64`), Esplora privacy with
  `/var/log/nginx/access.log` positive control (`POST /vss/getObject`)
  across `429`, `502`, port-`80` `301`, wrong-`Host` on `80` (curl exit
  `52`), wrong-SNI on `443` (curl exit `35`), and valid-SNI wrong-`Host`
  on `443` (HTTP/1.1 curl exit `56`, HTTP/2 `421`), and direct static
  RGS serving over IPv4 and IPv6 (`200` on `/snapshot/v2/0`, `404` on
  `/other`; using a regular fixture file at `symlinks/v2/0.bin` rather
  than RGS's symlink into `snapshots/`).
- `checks/shellcheck-services.nix` (2026-12-25) scans
  `proxy-await-binds`.

## Open questions

- None for initial release; HTTP-01 and DNS-01 issuance against a live
  ACME server are untested in VM checks.
