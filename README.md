# n8n Low-Cost AWS Starter

Launch an ephemeral, low-cost n8n server on AWS using:
- EC2 ARM (t4g.small) + Ubuntu 24.04
- Dockerized n8n
- Nginx reverse proxy + Certbot (Route 53 DNS-01)
- Persistent gp3 EBS volume for data
- Route 53 A record for your chosen subdomain

This is a sanitized, open-source starter with placeholders you must replace.

## Quick Start

1) Edit `n8n-toolbelt.sh` and set the placeholders under “Config (EDIT THESE ONCE)”: 
- `VPC_ID` → your VPC (e.g., vpc-0abc123456789def0)
- `SUBNET_ID` → a subnet in your desired AZ (must match `AZ`)
- `HOSTED_ZONE_ID` → your Route 53 HostedZoneId (e.g., Z0123456789ABC)
- `FQDN` → your subdomain (e.g., n8n.example.com)
- `VPN_CIDR` → your IP/CIDR for access (e.g., 203.0.113.10/32)
- optional `EXISTING_EIP_ALLOC_ID` → reuse an existing Elastic IP AllocationId

2) Optional: use a local .env

Copy `.env.example` to `.env` and edit values. The script will auto-load `.env` if present; you can also export variables manually if you prefer.

```bash
cp .env.example .env
# auto-loaded by the script, no extra steps required
```

3) Make the script executable

```bash
chmod +x n8n-toolbelt.sh
```

4) Create the persistent data volume (one-time)

```bash
./n8n-toolbelt.sh init-data
```

5) Launch the n8n server

```bash
./n8n-toolbelt.sh run
# override n8n image tag if needed
./n8n-toolbelt.sh run --image-tag 1.110.1
```

6) Check status

```bash
./n8n-toolbelt.sh status
```

7) Destroy when done (optional snapshot)

```bash
./n8n-toolbelt.sh destroy
./n8n-toolbelt.sh destroy --create-snapshot true
```

## Templates

- Default CloudFormation templates are included under `templates/`:
  - `n8n-data.yml`
  - `n8n-run-arm-route53.yml`
- You can override their paths:
  - `init-data --template-data <path>`
  - `run --template-run <path> [--template-data <path>]`

## Useful Flags

- `run --generic-timezone Europe/Berlin --tz Europe/Berlin` to set timezones.
- `run --block-env true|false` to control env access from n8n Code/expressions.
- `run --image-tag <tag>` to choose the n8n Docker image tag.
- `destroy --create-snapshot true` to snapshot before teardown (default: false).

## Notes

- The script validates placeholders and will fail fast if you forget to set them.
- Certbot retries: 2 attempts total to avoid rate limits; fallback to self-signed cert for initial boot if issuance fails.
- Default fallback email for certs is `noreply@example.com` if `CertbotEmail` is not provided.

## Why "Low‑Cost"

- Ephemeral pattern: spin up when needed, destroy when idle; only the EBS data volume persists.
- ARM instance (t4g.small): Graviton2 is cheaper per vCPU vs. x86 for this workload.
- Single instance, single AZ: no load balancer, no multi‑AZ redundancy.
- Free TLS via Let’s Encrypt (Route 53 DNS‑01); no paid certificate or ALB needed.
- Tight inbound access (your VPN IP/CIDR) reduces attack surface and avoids world‑open services.

## Cost Estimate (region dependent)

Example for ap-southeast-1; check your region’s prices:

- Compute (t4g.small): ~$0.018–$0.020/hr
- Elastic IP (IPv4): $0.0050/hr
- EBS gp3 (30–42 GiB): ~$0.004–$0.006/hr
- Total while running: ~$0.027–$0.031/hr (excl. data transfer)

Notes:
- EBS volume cost accrues even when EC2 is terminated (data persists by design).
- Elastic IPs may incur cost regardless of association status (per AWS’ 2024 policy update).
- Always verify current pricing in your AWS region.

## Scope & Use

- Intended for solo‑development, demos, and personal automation.
- Not production‑grade: no HA, no auto‑scaling, minimal monitoring, manual snapshot strategy.
- Use at your own risk. Review security controls before exposing more broadly.

## License

MIT — see `LICENSE` for details.

## Security & Privacy

- Do not commit real infrastructure identifiers or secrets:
  - `VPC_ID`, `SUBNET_ID`, `HOSTED_ZONE_ID`, `EXISTING_EIP_ALLOC_ID`, IPs, emails, domains.
  - Use environment variables or a local `.env` (not committed) when possible.
- Review pull requests for accidental leakage of IDs or addresses.
- Enable GitHub security features on your repo: Secret scanning and Push protection.
