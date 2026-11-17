# Security notes

Known gaps that are documented here and deliberately not fixed in this change.

## No integrity check on downloaded code

Everything a customer VM runs is fetched over HTTPS and executed without any
verification beyond TLS to the host:

- `ips1_install.sh` downloads `ips1_agent.sh`, `ips1.cfg` and `ips1_update.sh` from
  `raw.githubusercontent.com/IPS1/novacloud-agent-monitoring/main`.
- `ips1_update.sh` does the same on every update, as root. Its only check is
  `bash -n` (syntax), which says nothing about what the script does. It honours
  `IPS1_AGENT_BASE_URL`, `IPS1_GITHUB_REPO` and `IPS1_AGENT_BRANCH`, so anyone who
  controls root's environment can point it at any server.
- The installer downloads the `creds` binary from the gateway
  (`$IPS1_GATEWAY_URL/api/v1/monitoring/downloads/creds-linux-amd64`), installs it
  as `/usr/local/bin/creds` and later runs it, on every tick and with access to the
  token. There is no checksum, signature or pin.

Consequence: whoever can write to the repository's `main` branch (a compromised
maintainer account, a bad merge), or can intercept or replace the download
(a compromised gateway host or its proxy chain, a rogue CA), gets code execution as
root on every customer VM at the next update. The fleet tracks a moving branch, so
there is also no way to hold a host on a known-good release.

### Recommended (not implemented)

1. Publish releases as git tags and make the installer and updater fetch a pinned
   tag instead of `main`; promote the tag the fleet should run explicitly.
2. Publish a `SHA256SUMS` file per release with a detached signature (minisign or
   `ssh-keygen -Y sign`; `gpg` is not always installed). Ship the public key in the
   installer, verify the signature, then verify each file's hash, before anything is
   moved into place. Refuse on any mismatch.
3. Pin the sha256 of the `creds` binary in the installer (and verify it in the
   updater if it ever refreshes it), so a replaced download host cannot swap it.
   Releasing `creds` already changes only on a deliberate salt/version decision, so
   the pin changes rarely.
4. Drop or restrict the `IPS1_AGENT_BASE_URL` / `IPS1_GITHUB_REPO` /
   `IPS1_AGENT_BRANCH` overrides in the updater, or require the signed manifest to
   come from the pinned key whatever the base URL is.
5. Protect `main` (required review, no force-push, restricted pushers) until the
   above exists.

## Other limits worth knowing

- The sealed credential store is machine-bound but not secret from root, and the
  `ips1` user must be able to read it to report. It protects against copying the
  file to another VM, not against local compromise of the `ips1` account.
- Hosts still on the old layout (all of `/etc/ips1` owned by `ips1`) stay exposed
  until the *new* `ips1_update.sh` has run once. The first update performed by the
  old updater only installs the new files; the migration happens the next time the
  updater runs, or when the installer is re-run.
