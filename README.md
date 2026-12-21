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
TOKEN=v1.eyJ... bash <(curl -fsSL https://raw.githubusercontent.com/ext-corero/corewaf-starter-kit/main/bootstrap.sh)
```

From gitlab.com (a site whose images are built there), name that face's copy;
the kit then pulls network-loader from that project's registry:

```bash
COREWAF_REPO=https://gitlab.com/tierpoint/iso/corewaf/waf/corewaf-starter-kit.git \
TOKEN=v1.eyJ... bash <(curl -fsSL https://gitlab.com/tierpoint/iso/corewaf/waf/corewaf-starter-kit/-/raw/main/bootstrap.sh)
```

**Each face is self-contained.** Before its tunnel is up a kit fetches only
this repo and one public image, network-loader, from the face it was cloned
from (GHCR, or the gitlab.com project's registry). Each face's bundle CI pins
the digests of the images that face built (`cicd/scripts/pin-kit-bundle.sh`),
so each site's kit records carry that site's digests.

**Which kit version: the site's reference kit.** The site's CI/CD pins it
(`versions.json` `images["kit-bundle"]`, an exact version); the token names
the gateway, and the installer asks it (`GET /api/v1/tunnel/kit-release`,
authorized by the token) for the reference kit's bundle and network-loader
digests, and runs both by digest. An enrolled kit also records the reference
it last heard (`reference_kit_*` in its bootstrap), used when the token has
expired. Kits never upgrade by themselves: re-running the installer moves a
kit to the site's current reference. For development, `KIT_BUNDLE` with
`NETWORK_LOADER_IMAGE` overrides it.

The installer (`v3/scripts/install.sh`, `--help` for every option) prepares the
host, then starts the kit:

1. **TPM.** The kit's identity is TPM-bound. It uses the host's TPM at
   `/dev/tpmrm0` when there is one: real hardware, or a VM's vTPM (for example
   AWS NitroTPM). On a host without one, the kit runs a **software TPM**
   (swtpm, from the kit's own image) in a container and reaches it over TCP:
   no kernel module or host service, so it works on any distribution. Its state
   (the kit's identity) is the `swtpm_state` volume. `COREWAF_KIT_SOFT_TPM=deny`
   refuses a software TPM.
2. **Kit-local state** goes to `/etc/corewaf-kit/` (mode 0700), never into the
   checkout: `config.ini` (the token), `tunnel.env` (the PKCS#11 PIN, kept once
   set), `operator-ca.crt` (optional, `COREWAF_OPERATOR_CA`), `compose.env`
   (linked as the kit's `.env`), and an optional site `compose.override.yml`.
3. **Bring-up:** init, then the tunnel (enroll or reconnect), then the attested
   bridge stack and the WAF.

The kit holds **no registry credential**: the bundle and every image of the
attested stack come through the gateway's registry relay, by digest.

## Install kit v2 (legacy)

```bash
TOKEN=v1.eyJ... bash <(curl -fsSL https://raw.githubusercontent.com/ext-corero/corewaf-starter-kit/main/bootstrap-v2.sh)
```

## Requirements on your host

- Any Linux distribution and init system (systemd, OpenRC, SysV).
- Docker with the Compose plugin (v2), `git`, `curl` and `bash` (Alpine:
  `apk add bash curl git docker docker-cli-compose`).
- A kernel with nftables NAT (`nf_tables`, `nft_nat`, `nft_fib`; standard on
  current distributions). Kit v3 publishes no ports through Docker: the WAF
  sits on its own data network and the kit's front door — nftables rules
  caddy-bridge keeps on the host — sends tcp 80/443 and udp 443 (HTTP/3) to
  it, keeping the client's address. Host-local checks use the host's own
  address, not `127.0.0.1` (loopback is not redirected).
- Root, or `sudo` (TPM and `/etc/corewaf-kit` setup).
- Reach to your CoreWAF gateway (WireGuard). Kit v3 pulls its bundle and
  images through the gateway.

## License

Apache-2.0 — see `LICENSE`.
