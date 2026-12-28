# Spec 08: Proxy

## Motivation

Spec 04 (Rejected) ruled out the host's web server because "the module
would write another service's configuration, and every host would repeat
the rewrite." `nixosModules.proxy` avoids both objections. It is a
separate, opt-in module that puts `services.nginx` and `security.acme` in
front of VSS, Esplora, and RGS. It writes the rewrite once for every host
and changes no default of any core service module.

Rejected:
- Embedding nginx or ACME config inside `vss-server`, `esplora`, or
  `rgs`. That couples unrelated services to one web server and duplicates
  listener, certificate, and rate-limit configuration.
- Sharing one `server` block across ports 80 and 443. That risks serving
  backends over plaintext HTTP, or logging Esplora query URLs on
  redirect.
- Disabling TLS, or allowing `sslCertificateKey` inside `/nix/store`.
  Either one exposes private keys or backend traffic.

## Behaviour

- `services.lsp.proxy.enable` is `false` by default. When turned on, it
  enables `services.nginx` with `recommendedTlsSettings = true` (default).
- `bindAddresses` is a non-empty list of IPv4 or non-link-local IPv6
  addresses, excluding `::ffff:0:0/96` and `fe80::/10`. The default is
  `[ "127.0.0.1" ]`. The module deduplicates the addresses and collapses
  wildcards per family. Before `nginx -t`, it waits up to 60 s for each
  explicit non-loopback, non-wildcard address, using
  `ip -o addr show to "$address" -tentative -dadfailed`.
  `TimeoutStartSec` defaults to `120s`.
- `firewall.managed` (default `true`) enforces the same three listener
  invariants as `nix/listener.nix` across `bindAddresses` and
  `firewall.interfaces`. It opens TCP `443` on `firewall.interfaces` only,
  and TCP `80` there too when `httpRedirect` is `true`.
- When `defaultServer` is `true` (default), nginx emits non-logging
  catch-all `default_server` blocks:
  - On port `443`, `rejectSSL = true` for `ssl_reject_handshake on`, plus
    `locations."/".return = "444"` for requests with a valid SNI and an
    unknown `Host`.
  - On port `80`, when `httpRedirect` is `true`, `return 444`.
- Setting `defaultServer = false` weakens Esplora privacy unless the host
  provides its own non-logging `default_server` on ports `443` and `80`.
  Without one, unknown-`Host` requests fall to the first vhost, which may
  log the URL.
- You configure service vhosts under `services.lsp.proxy.vss.<net>` (five
  networks), `services.lsp.proxy.esplora.<net>` (five networks), and
  `services.lsp.proxy.rgs.<net>` (four networks). `rgs` omits `testnet4`
  to match spec 04. Domains must be unique, ignoring case, across all
  enabled vhosts. At least one vhost must be enabled.
- Rate limiting keys on IPv4 `/32` and IPv6 `/64` via
  `map $binary_remote_addr $lsp_rl_key`. The module sets
  `limit_req_status 429` (all service vhosts) and `limit_conn_status 429`
  (VSS vhosts) per service vhost, not at `http {}` scope, so unrelated
  host vhosts are unaffected.
- Every port-`443` service vhost uses `onlySSL = true`. When
  `httpRedirect` is `true`, a separate port-`80` vhost (`<domain>-http`)
  redirects `/` to HTTPS with `301`. That vhost also serves
  `/.well-known/acme-challenge/` when HTTP-01 ACME is active.
  `httpRedirect` defaults to `true` when HTTP-01 ACME is active.
- `acme.enable` (default `true`) configures `security.acme.certs.<domain>`
  with `email` and `acceptTerms = true`. The module defines
  `security.acme.acceptTerms = true` only when both `acme.enable` and
  `acme.acceptTerms` are `true`, so a host that sets it globally does not
  hit a definition conflict.
  - HTTP-01 (`dnsProvider = null`) requires non-loopback `bindAddresses`
    and `httpRedirect = true`. Setting `acme.environmentFile` with
    `dnsProvider = null` fails evaluation.
  - DNS-01 (`dnsProvider != null`) sets `acmeRoot = null` on each 443
    vhost, so `security.acme` receives `dnsProvider` alone. It accepts an
    optional `environmentFile` outside `/nix/store` without `%`.
- When `acme.enable = false`, every enabled vhost must set both
  `sslCertificate` (readable by user `nginx`) and `sslCertificateKey`
  (outside `/nix/store`, without `%`). The module loads private keys
  through the `LoadCredential=` of `systemd.services.nginx`, so `nginx`
  can read `0600 root:root` keys without `chown`.
  `RefreshOnReload = "extensions credentials"` refreshes those credential
  snapshots on `systemctl reload nginx`, so rotating the certificate and
  key does not require a restart. Setting custom certs with
  `acme.enable = true` fails evaluation.
- Proxied VSS, Esplora, and HTTP-backed RGS locations set
  `recommendedProxySettings = false`. A host that enables
  `services.nginx.recommendedProxySettings = true` then gets no duplicate
  `proxy_set_header Host`.
- Backend services must be enabled and bound to loopback unless
  `allowNonLoopbackBackend = true`. RGS skips this check when
  `rgs.<net>.http.enable = false`. Wildcard backend addresses map to
  `127.0.0.1` or `[::1]`.
- VSS vhosts allowlist only
  `^/vss/(getObject|putObjects|deleteObject|listKeyVersions)$` and return
  `404` on `/` (including `/metrics`). They set `proxy_http_version 1.1`,
  `proxy_request_buffering off`, `limit_conn`, and `limit_req`, and they
  mirror `client_max_body_size` to
  `vss-server.<net>.maxRequestBodySize` (asserted non-null).
- While `accessLog = false` (default), Esplora vhosts disable
  `access_log` and set `error_log /dev/null crit` on both the `443` vhost
  and the port-`80` redirect vhost.
- RGS vhosts serve only `^/snapshot/v2/(?<ts>[0-9]+)$` and return `404`
  on `/`. When `rgs.<net>.http.enable = false`, nginx serves
  `/var/lib/rgs-<net>/symlinks/v2/$ts.bin` directly, and the module adds
  `rgs-<net>` to the `SupplementaryGroups` of `systemd.services.nginx`.

## Failure modes

- An explicit non-loopback address in `bindAddresses` is missing or stuck
  in IPv6 DAD. `proxy-await-binds` fails before `nginx -t` after 60 s,
  reporting that no interface has the address or that it is still tentative
  or dadfailed, and systemd retries `nginx`.
- A backend is stopped. nginx returns `502` on proxied vhosts. For Esplora
  with `accessLog = false`, the queried URL is not logged.
- A rate or connection limit is exceeded. nginx returns HTTP `429` for the
  IPv4 `/32` or IPv6 `/64` bucket.
- A request has an unknown SNI or an unknown `Host` header (with
  `defaultServer = true`). Port `443` rejects the TLS handshake on unknown
  SNI. On a valid SNI with an unknown `Host`, HTTP/1.1 closes the
  connection (`444`) and HTTP/2 returns `421 Misdirected Request`. Port
  `80` closes the connection (`444`).
- A client sends a large unauthenticated VSS POST body (under
  `maxRequestBodySize`). `vss-server` rejects unauthenticated headers
  before it reads the body. nginx streams the body with
  `proxy_request_buffering off`, so the early upstream close races
  between HTTP `401` and nginx `502` (`EPIPE`). nginx does not buffer the
  body to a temporary file.
- A client sends a VSS POST body larger than `maxRequestBodySize`. nginx
  returns HTTP `413`.
- A custom `sslCertificateKey` is missing. `LoadCredential=` fails the
  start of `nginx` (inferred).
- Untested: HTTP-01 and DNS-01 certificate issuance against a live ACME
  server is not covered by VM tests.
- Untested: direct static RGS serving in VM tests uses a regular fixture
  file at `symlinks/v2/0.bin` rather than an RGS-written symlink into
  `snapshots/`.

## Boundaries & constraints

The module owns `services.nginx`, `security.acme.certs.<domain>`, the
firewall ports on `firewall.interfaces`, and the `nginx` unit's
`ExecStartPre` bind wait, `LoadCredential`, and RGS `SupplementaryGroups`.
It does not own:
- DNS records, router port forwarding, or public reachability for ACME
  validation.
- DNS-01 provider credentials (`acme.environmentFile`).
- Custom TLS certificates and keys when `acme.enable = false`.
- Enabling or configuring backend services. It imports the VSS, Esplora,
  and RGS modules only for option access and assertions.

Constraints:
- `services.lsp.proxy` stays closed by default (`enable = false`,
  `bindAddresses = [ "127.0.0.1" ]`, no firewall interfaces).
- Secret paths (`acme.environmentFile`, `sslCertificate`,
  `sslCertificateKey`) reject `/nix/store` paths and `%` characters.
- `rgs` omits `testnet4`, matching spec 04.

## External evidence

### nixpkgs nginx and ACME

Checked 2026-12-25 at nixpkgs `d33083e7`:
- `nginx.service` runs as `User = nginx`
  (`nixos/modules/services/web-servers/nginx/default.nix:1656`).
- `rejectSSL = true` emits `ssl_reject_handshake on`
  (`nginx/default.nix:527-529`).
- `recommendedProxySettings` on locations inherits the global option and
  appends an include that sets `Host` (`nginx/default.nix:593-595`).
- `acmeRoot = null` prevents a conflicting `webroot` for DNS-01
  (`nginx/default.nix:1804-1806`,
  `security/acme/default.nix:1243-1265`).
- nixpkgs builds nginx with `--http-log-path=/var/log/nginx/access.log`
  (`pkgs/servers/http/nginx/generic.nix:149`).

### systemd

Checked 2026-12-25 at `systemd 262.2` (`systemd.service(5)`):
- `RefreshOnReload=` defaults to `extensions`. Setting
  `RefreshOnReload = "extensions credentials"` refreshes `LoadCredential=`
  files on service reload.

### vss-server

Checked 2026-12-25 at `vss-server` `4063706`:
- `vss-server` rejects unauthenticated request headers before draining
  the body (`server/src/vss_service.rs:219-222`).
