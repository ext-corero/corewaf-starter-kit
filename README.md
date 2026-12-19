# CoreWAF Starter Kit

Point one host at CoreWAF, run one command, and you're up.

This repo is the customer-facing entry point to the CoreWAF Web Application
Firewall service. Run a single curl-pipe-to-bash, answer two prompts, and a
self-bootstrapping data plane registers with the CoreWAF backend and starts
protecting your traffic.

## Two kits, one repo

| | Directory | curl entry point | Status |
|---|---|---|---|
| **Kit v3** | `v3/` | `bootstrap.sh` | current: the bridge stack runs under the orchestrator's attested `run`; images come through the gateway's registry relay |
| Kit v2 | `v2/` | `bootstrap-v2.sh` | legacy, kept until every installed kit has moved to v3 |

Each kit is an individual build in its own directory. Both name their Compose
project `corewaf-starter-kit`, so a host runs one kit at a time.

## Install kit v3

```bash
TOKEN=v1.eyJ... KIT_BUNDLE_REF=<kit bundle> \
  bash <(curl -fsSL https://raw.githubusercontent.com/ext-corero/corewaf-starter-kit/main/bootstrap.sh)
```

The installer (`v3/scripts/install.sh`, `--help` for every option) prepares the
host, then starts the kit:

1. **TPM.** The kit's identity is TPM-bound, and the kit always uses
   `/dev/tpmrm0`: real hardware, or a VM's vTPM (for example AWS NitroTPM). On
   a host without one, the installer runs a **software TPM on the host** (swtpm
   through the kernel's vTPM proxy, a systemd unit ordered before Docker), so
   the kit still finds `/dev/tpmrm0`. `COREWAF_KIT_SOFT_TPM=deny` refuses that.
2. **Kit-local state** goes to `/etc/corewaf-kit/` (mode 0700), never into the
   checkout: `config.ini` (the token), `tunnel.env` (the PKCS#11 PIN, kept once
   set), `operator-ca.crt` (optional, `COREWAF_OPERATOR_CA`), `compose.env`
   (linked as the kit's `.env`), and an optional site `compose.override.yml`.
3. **Bring-up:** init, then the tunnel (enroll or reconnect), then the attested
   bridge stack and the WAF.

Interim, until the kit bundle also comes through the relay: `KIT_BUNDLE_REF`
and a registry login for it (`COREWAF_REGISTRY`, `COREWAF_REGISTRY_USERNAME`,
`COREWAF_REGISTRY_PASSWORD`) are given to the installer.

## Install kit v2 (legacy)

```bash
TOKEN=v1.eyJ... bash <(curl -fsSL https://raw.githubusercontent.com/ext-corero/corewaf-starter-kit/main/bootstrap-v2.sh)
```

## Requirements on your host

- Docker with the Compose plugin (v2), and `git`.
- Root, or `sudo` (TPM and `/etc/corewaf-kit` setup).
- Reach to your CoreWAF gateway (WireGuard). Kit v3 pulls its images through
  the gateway; for now the kit bundle comes from its registry directly.

## License

Apache-2.0 — see `LICENSE`.
