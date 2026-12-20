# Roles Anywhere + Vault PKI Runner — Guide

## 1. Summary

This setup lets CI runners push and pull private Amazon ECR images without static AWS access keys, IAM users, or pre-shared Vault secrets (no AppRole `secret_id`, no baked-in tokens).

Each runner generates its own EC P-256 identity key locally and enrolls once through an out-of-band SHA-256 fingerprint check. On a 2-minute cadence, the runner logs into HashiCorp Vault with its identity certificate (source-IP bound), mints a fresh 5-minute X.509 leaf certificate from a dedicated intermediate CA (`pki_ra`), exchanges that leaf certificate with **AWS IAM Roles Anywhere** for 15-minute STS credentials, and requests an ECR authorization token at job time.

Two runners are implemented and tested:
- **Raspberry Pi (`node1`):** external ARM64 device on the LAN.
- **Docker runner simulator (`runner-pi-01`):** internal container on a fixed Docker bridge IP (`172.28.0.10`).

---

## 2. Test Environment

AWS account ID is redacted to `111111111111`. All secrets, tokens, private keys, and unseal keys live in gitignored `.local/` and are never committed.

### Laptop / Vault Host

| Field | Value |
| --- | --- |
| OS | Debian GNU/Linux 13 (trixie) |
| Architecture | `x86_64` (`amd64`) |
| LAN IP (`wlp2s0`) | `10.20.81.241/24` |
| Docker Engine / Compose | `26.1.5+dfsg1` / `2.26.1-4` |
| Vault runtime | Docker container `labops-vault` (`hashicorp/vault:1.18.3`), non-root (`100:1000`), `IPC_LOCK`, `disable_mlock = true`, file storage in `.local/vault/data`, file audit in `.local/vault/audit/audit.log` |
| Published port | `10.20.81.241:8200->8200/tcp` (bound to LAN IP only, never `0.0.0.0`) |
| Docker bridge IP (`labops_net`) | `172.28.0.2` |
| Vault listener CA SHA-256 | `<redacted-after-regeneration; printed by scripts/gen-vault-tls.sh>` |

### Raspberry Pi (`node1`)

| Field | Value |
| --- | --- |
| Hostname / Runner CN | `node1` |
| OS | Debian GNU/Linux 12 (bookworm) |
| Architecture | `aarch64` (`arm64`) |
| LAN IP (`wlan0`) | `10.20.81.169/24` |
| Other interfaces | `eth0: 10.10.10.1/24`, `tailscale0: 100.111.112.51/32` |
| Docker Engine | `20.10.24+dfsg1` |
| Vault endpoint used | `https://10.20.81.241:8200` |

### Docker Runner Simulator (`runner-pi-01`)

| Field | Value |
| --- | --- |
| Container name / Runner CN | `labops-runner-sim` / `runner-pi-01` |
| Base image | `debian:bookworm-slim` |
| Architecture | `x86_64` (`amd64`) |
| Docker network IP (`labops_net`) | `172.28.0.10/24` |
| Vault endpoint used | `https://172.28.0.2:8200` |

---

## 3. How It Works

1. **Enroll (once, out-of-band):** On the runner, `labops-enroll-request` (as `labops-broker`) generates `identity.key` (`0600`, never leaves the device) and `identity.csr`, and prints the CSR public-key SHA-256 fingerprint.
2. **Approve (on laptop):** `make approve CSR=... FINGERPRINT=... RUNNER=... IP=...` verifies the fingerprint, creates the `pki_ra` role, writes the narrow Vault policy, creates the CIDR-bound `auth/cert` role, and signs `identity.crt` via `pki_identity/sign/runner-identity` (**TTL: 30d**).
3. **Copy public artifacts:** Only `identity.crt` and `vault-ca.crt` are copied to the runner (no secrets).
4. **Vault login:** `labops-renew-leaf` calls `POST /v1/auth/cert/login` with `identity.crt` and `identity.key`. Vault enforces `token_bound_cidrs=<runner-ip>/32` and returns a non-renewable batch token (**TTL: 20m**).
5. **Mint leaf cert:** `labops-renew-leaf` generates a fresh ephemeral EC P-256 key and CSR in `/run/labops`, calls `POST /v1/pki_ra/sign/<runner>`, and writes `ra.crt` and `ra.key` (`0600`, `labops-broker` only, **TTL: 5m**).
6. **Renew cadence:** On the Pi, `labops-renew.timer` runs `labops-renew-leaf` every **2 minutes** (`OnBootSec=15s`, `OnUnitActiveSec=2min`, `RandomizedDelaySec=15s`).
7. **Exchange for AWS credentials:** `labops-ecr-login` runs `aws_signing_helper credential-process` with `ra.crt`/`ra.key` against IAM Roles Anywhere (`RA_REGION=ap-south-1`), returning temporary STS credentials (**duration: 900s / 15m**).
8. **ECR login:** `labops-ecr-login` uses those STS credentials to call `aws ecr get-login-password --region "$ECR_REGION"` (**ECR token TTL: 12h**, minted at job time and printed to stdout for `docker login --password-stdin`).

---

## 4. Tools Installed on Each Runner

| Tool | Version | Why it is needed | How installed |
| --- | --- | --- | --- |
| `aws_signing_helper` | `v1.8.7` (commit `de6e086c9c0857e62969c6d7b50be1034c4ede40`, unmodified upstream) | Exchanges X.509 leaf cert for AWS STS creds via `CreateSession` | Built from source in `golang:bookworm` Docker container (`scripts/build-helper.sh amd64` / `arm64`); no Go on host |
| AWS CLI | `2.44.5` (`aarch64`) on `node1`; installed on laptop | Needed by `labops-ecr-login` (`aws ecr get-login-password`) | Official AWS CLI v2 zip installer on `node1` |
| `amazon-ecr-credential-helper` (`docker-credential-ecr-login`) | `v0.9.1` (`6540026091fe97d68c5e653b754cac6a3f5937ee`) | Lets `docker push`/`pull` authenticate to private ECR with no manual `docker login` | Official release binary (`linux-amd64` in `.local/bin/`, `linux-arm64` at `/usr/local/bin/docker-credential-ecr-login` on `node1`) |
| Docker | `20.10.24+dfsg1` on Pi; `26.1.5+dfsg1` on laptop | Runs container builds, pushes, and pulls | `apt-get install docker.io` via `pi/install.sh` |
| `curl`, `jq`, `openssl`, `sudo`, `ca-certificates` | Debian bookworm defaults | Vault API calls, JSON parsing, EC key/CSR generation, restricted privilege handoff | `apt-get install` via `pi/install.sh` / simulator Dockerfile |
| `chrony` | `4.3-2+deb12u3` (Pi) | Keeps system clock synced (Pi has no hardware RTC; TLS/Roles Anywhere reject skew) | `apt-get install chrony && systemctl enable --now chrony` |

---

## 5. Runner Configuration

### User Separation & Permissions

| Path | Owner / Group | Mode | Purpose |
| --- | --- | --- | --- |
| `/var/lib/labops/` | `labops-broker:labops-broker` | `0700` | Long-lived runner state |
| `/var/lib/labops/identity.key` | `labops-broker:labops-broker` | `0600` | Runner identity private key (never leaves device) |
| `/var/lib/labops/identity.crt` | `labops-broker:labops-broker` | `0644` | Signed identity cert from `pki_identity` |
| `/run/labops/` | `labops-broker:labops-broker` | `0700` | tmpfs dir persisted across oneshot runs |
| `/run/labops/ra.key`, `ra.crt` | `labops-broker:labops-broker` | `0600` | Ephemeral 5m Roles Anywhere key and leaf cert |
| `/etc/labops/vault-ca.crt` | `root:root` | `0644` | Vault listener TLS CA cert |
| `/etc/labops/runner.env` | `root:root` | `0644` | Runner environment variables |
| `/etc/sudoers.d/labops-ecr` | `root:root` | `0440` | Allows `runner` to run only `/usr/local/bin/labops-ecr-login` as `labops-broker` |

`runner` cannot read `/var/lib/labops/identity.key`, `/run/labops/ra.key`, or `/run/labops/ra.crt`.

### Sudoers (`/etc/sudoers.d/labops-ecr`)

```text
runner ALL=(labops-broker) NOPASSWD: /usr/local/bin/labops-ecr-login
```

### Environment File (`/etc/labops/runner.env` on `node1`)

```dotenv
VAULT_ADDR=https://10.20.81.241:8200
VAULT_CACERT=/etc/labops/vault-ca.crt
RUNNER_NAME=node1
LEAF_TTL=5m
TRUST_ANCHOR_ARN=arn:aws:rolesanywhere:ap-south-1:111111111111:trust-anchor/<trust-anchor-id>
PROFILE_ARN=arn:aws:rolesanywhere:ap-south-1:111111111111:profile/<profile-id>
ROLE_ARN=arn:aws:iam::111111111111:role/labops-runner-ecr
RA_REGION=ap-south-1
ECR_REGION=ap-south-1
```

### Systemd Service (`/etc/systemd/system/labops-renew.service`)

```ini
[Unit]
Description=Renew AWS Roles Anywhere leaf cert from Vault PKI
After=network-online.target chrony.service
Wants=network-online.target

[Service]
Type=oneshot
User=labops-broker
Group=labops-broker
EnvironmentFile=/etc/labops/runner.env
ExecStart=/usr/local/bin/labops-renew-leaf
RuntimeDirectory=labops
RuntimeDirectoryMode=0700
RuntimeDirectoryPreserve=yes
```

### Systemd Timer (`/etc/systemd/system/labops-renew.timer`)

```ini
[Unit]
Description=Renew AWS Roles Anywhere leaf cert every 2 minutes

[Timer]
OnBootSec=15s
OnUnitActiveSec=2min
RandomizedDelaySec=15s
Unit=labops-renew.service

[Install]
WantedBy=timers.target
```

### AWS Config Profile (`credential_process`)

Used for `docker-credential-ecr-login` (tested on both laptop and `node1` with `AWS_SHARED_CREDENTIALS_FILE=/dev/null` and `AWS_EC2_METADATA_DISABLED=true`):

```ini
[default]
region = ap-south-1
credential_process = /usr/local/bin/aws_signing_helper credential-process --certificate /run/labops/ra.crt --private-key /run/labops/ra.key --trust-anchor-arn arn:aws:rolesanywhere:ap-south-1:111111111111:trust-anchor/<trust-anchor-id> --profile-arn arn:aws:rolesanywhere:ap-south-1:111111111111:profile/<profile-id> --role-arn arn:aws:iam::111111111111:role/labops-runner-ecr --region ap-south-1
```

### Docker Config (`~/.docker/config.json` `credHelpers`)

```json
{
  "credHelpers": {
    "111111111111.dkr.ecr.ap-south-1.amazonaws.com": "ecr-login",
    "111111111111.dkr.ecr.us-west-1.amazonaws.com": "ecr-login",
    "111111111111.dkr.ecr.us-west-2.amazonaws.com": "ecr-login"
  }
}
```

`docker/config.json` stores no token. However, `docker-credential-ecr-login` (`v0.9.1`) **does write `~/.ecr/cache.json` (`0600`) on disk** containing the cached 12-hour ECR authorization token (verified on `node1`: `18028` bytes). Delete `~/.ecr/cache.json` after jobs or set `AWS_ECR_IGNORE_CREDS_CACHE=true` if you do not want the token cached on disk.

---

## 6. Multi-Region Behavior

- **Implemented & tested regions:** `ap-south-1` (Roles Anywhere trust anchor & profile), plus private ECR pushes in **`ap-south-1`, `us-west-1`, and `us-west-2`**.
- **No-login `docker push` via `docker-credential-ecr-login`:** **Verified (PASS).** Chain:
  `docker push` → `docker-credential-ecr-login` (`v0.9.1`, via `credHelpers` in `DOCKER_CONFIG/config.json`) → `AWS_CONFIG_FILE` `credential_process` → `aws_signing_helper` (`v1.8.7`) → IAM Roles Anywhere (`ap-south-1`) → STS temporary credentials → ECR auth token for the target registry's region → image push.
- **Exact test run (no manual `aws ecr get-login-password`, no `docker login`):**
  - `AWS_SHARED_CREDENTIALS_FILE=/dev/null`, `AWS_EC2_METADATA_DISABLED=true`, static AWS env vars unset.
  - `busybox:latest` → `111111111111.dkr.ecr.<region>.amazonaws.com/labops-test-1:latest`
  - `alpine:latest` → `111111111111.dkr.ecr.<region>.amazonaws.com/labops-test-2:latest`
  - Results: **PASS** `ap-south-1`, **PASS** `us-west-1`, **PASS** `us-west-2` (all 6 pushes succeeded).
- **Regionality rules:**
  - **Regional:** IAM Roles Anywhere Trust Anchor, Profile, and private ECR repositories.
  - **Global / cross-region:** IAM Role (`labops-runner-ecr`) and the temporary STS session credentials returned by `CreateSession` in `ap-south-1` worked seamlessly against `us-west-1` and `us-west-2` once the role/session policy allowed `labops-*` ARNs in those regions.
- **ECR token caching:** `docker-credential-ecr-login` caches ECR authorization tokens under `~/.ecr/cache.json` by default unless configured otherwise. `labops-ecr-login` prints the token to stdout and does not cache it on disk.

---

## 7. Vault Setup (Rules)

### CA Hierarchy

| Mount | Common Name | Key Type | Purpose | Trusted by AWS? |
| --- | --- | --- | --- | --- |
| `pki_root` | `labops-root-ca` | EC P-256 | Signs intermediates only; no leaf roles | No (treat as offline in production) |
| `pki_identity` | `labops-identity-int` | EC P-256 | Signs runner identity certs (`30d` TTL) for Vault `auth/cert` | **No** (useless against AWS) |
| `pki_ra` | `labops-aws-ra-int` | EC P-256 | Signs Roles Anywhere leaf certs (`5m` TTL) | **Yes** (uploaded as Trust Anchor) |

### PKI Roles

- `pki_identity/roles/runner-identity`: EC P-256, `key_usage=DigitalSignature`, `client_flag=true`, `server_flag=false`, `organization=labops-identity`, `allow_bare_domains=true`, `allowed_domains="runner-pi-01,node1"`, no subdomains/wildcards/IP SANs, `ttl=max_ttl=30d`.
- `pki_ra/roles/<runner>` (`runner-pi-01`, `node1`): sign-only usage, EC P-256, `key_usage=DigitalSignature`, `client_flag=true`, `server_flag=false`, `organization=labops-aws-ra`, `allow_bare_domains=true`, `allowed_domains="<runner>"`, `use_csr_common_name=false`, `use_csr_sans=false`, no subdomains/wildcards/IP SANs, `not_before_duration=30s`, `ttl=max_ttl=5m`.

### Auth Method & Roles (`auth/cert`)

| Role | Bound CA | Allowed CN | `token_bound_cidrs` | Token policy | Token TTL / max TTL | Type |
| --- | --- | --- | --- | --- | --- | --- |
| `runner-pi-01` | `pki_identity` | `runner-pi-01` | `172.28.0.10/32` | `runner-pi-01` | `20m` / `20m` | `batch` (no renewal, no default policy) |
| `node1` | `pki_identity` | `node1` | `10.20.81.169/32` | `node1` | `20m` / `20m` | `batch` (no renewal, no default policy) |

### Runner Policy Statements

For each `<runner>`:
- Path: `pki_ra/sign/<runner>`
- Capabilities: `["update"]`
- `allowed_parameters`: `csr = []`, `common_name = ["<runner>"]`, `ttl = ["5m"]`

### Must Be Denied (HTTP 403)

- `pki_ra/issue/<runner>` and `pki_ra/issue/*`
- `pki_ra/sign/<another-runner>` or another `common_name`
- `pki_identity/*`
- `sys/*`
- `pki_ra/roles/*`

### Operator & Root Token Handling

- `scripts/vault-init-unseal.sh` enables the file audit device at `/vault/audit/audit.log`, writes the `operator` policy (including `sudo` on `sys/mounts*` and `sys/auth*`), creates an **orphan** 24h periodic operator token saved to `.local/vault/operator.token`, and revokes the initial root token (removing `root_token` from `.local/vault/init.json`).

---

## 8. AWS Setup (Rules)

Defined in [aws/roles-anywhere.yaml](file:///home/flash/Documents/github/roles-anywhere-implementation/aws/roles-anywhere.yaml) (stack `labops-roles-anywhere`, region `ap-south-1`):

| Resource | Configuration |
| --- | --- |
| `AWS::RolesAnywhere::TrustAnchor` | `Name: labops-ra-int-anchor`, `SourceType: CERTIFICATE_BUNDLE`, `X509CertificateData`: Vault `pki_ra` intermediate PEM (`labops-aws-ra-int`) |
| `AWS::IAM::Role` | `RoleName: labops-runner-ecr`. Trust policy allows `rolesanywhere.amazonaws.com` to `sts:AssumeRole`, `sts:TagSession`, `sts:SetSourceIdentity` with `ArnEquals aws:SourceArn` = Trust Anchor ARN and `StringEquals aws:PrincipalTag/x509Subject/CN` in `RunnerCommonNames` (`runner-pi-01,node1`). |
| Permissions policy | `ecr:GetAuthorizationToken` on `*`; `ecr:BatchCheckLayerAvailability`, `ecr:GetDownloadUrlForLayer`, `ecr:BatchGetImage`, `ecr:DescribeImages`, `ecr:InitiateLayerUpload`, `ecr:UploadLayerPart`, `ecr:CompleteLayerUpload`, `ecr:PutImage` on `AllowedRepoArns` (default: `arn:aws:ecr:ap-south-1:111111111111:repository/labops-*`). No create, delete, set-policy, or lifecycle actions. |
| `AWS::RolesAnywhere::Profile` | `Name: labops-runner-ecr-profile`, `DurationSeconds: 900`, `Enabled` controlled by `ProfileEnabled` parameter (kill switch). Inline `SessionPolicy` mirrors the same ECR actions; optional `AllowedSourceIp` adds a `NotIpAddress` deny (`aws:ViaAWSService=false`), off by default. |

To scope to exact repositories instead of the wildcard, pass a comma-separated list to `AllowedRepoArns` (for example `arn:aws:ecr:ap-south-1:111111111111:repository/labops-app`).

---

## 9. Rebuild Checklist

Prerequisites you must supply: AWS CLI session with IAM/CloudFormation/Roles Anywhere access, laptop LAN IP, runner IPs/hostnames, ECR repo ARNs/pattern, and target region(s).

1. **Install Docker on laptop (no host Vault or Go)** — Done when `docker --version` and `docker compose version` succeed without `sudo`.
2. **Configure `.env`** — Copy `.env.example` to `.env`, set `LAN_IP`, `VAULT_ADDR`, `RA_REGION`, `ECR_REGION`. Done when `.env` exists and is gitignored.
3. **Generate Vault TLS and start Vault** — Run `make vault-up`. Done when `docker ps` shows `labops-vault` Up bound strictly to `${LAN_IP}:8200->8200/tcp`.
4. **Init, unseal, enable audit, revoke root** — Run `make vault-init`. Done when `.local/vault/operator.token` exists and `root_token` is removed from `.local/vault/init.json`.
5. **Create PKI hierarchy and `auth/cert`** — Run `make vault-pki`. Done when `.local/pki/pki_root_ca.pem`, `pki_identity_ca.pem`, and `pki_ra_ca.pem` exist.
6. **Build `aws_signing_helper` in Docker** — Run `make helper` (and `make helper-arm64` for Pi). Done when `bin/aws_signing_helper version` succeeds and `bin/aws_signing_helper-arm64` exists.
7. **Deploy CloudFormation stack** — Deploy `aws/roles-anywhere.yaml` with `TrustAnchorCertPem` = `.local/pki/pki_ra_ca.pem`, `RunnerCommonNames`, and `AllowedRepoArns`. Done when outputs return `TrustAnchorArn`, `ProfileArn`, and `RoleArn`.
8. **Start and enroll Docker simulator** — Run `make sim-up`, `docker compose exec -T simulator env RUNNER_NAME=runner-pi-01 labops-enroll-request`, copy CSR out, run `make approve`, copy `identity.crt` in, restart simulator. Done when `make test` passes.
9. **Install and enroll Raspberry Pi** — Copy `pi/` and `bin/aws_signing_helper-arm64`, run `sudo ~/labops-pi/install.sh`, install helper to `/usr/local/bin/aws_signing_helper`, run `labops-enroll-request` as `labops-broker`, approve CSR on laptop with Pi LAN IP, copy `identity.crt` and `vault-ca.crt`, write `/etc/labops/runner.env`, enable `labops-renew.timer`. Done when `/run/labops/ra.crt` and `ra.key` exist (`0600 labops-broker`) and `aws_signing_helper credential-process` returns `Version: 1`.

---

## 10. Verified Behaviors and Kill Switch

| Test | Result |
| --- | --- |
| Cert-auth login from simulator IP (`172.28.0.10`) | **PASS** |
| Cert-auth login from host IP (`10.20.81.241`) | **PASS** (rejected) |
| Audit log `remote_address` for simulator and Pi | **PASS** (`172.28.0.10`, `10.20.81.169` — real client IPs) |
| Policy deny: `pki_ra/issue/runner-pi-01`, `pki_ra/issue/other-role`, `pki_identity/sign/runner-identity`, `sys/mounts`, `pki_ra/roles/runner-pi-01` | **PASS** (all HTTP 403) |
| Leaf cert validates against `pki_ra` (`-partial_chain`) and fails against `pki_identity` | **PASS** |
| `aws_signing_helper credential-process` (`runner-pi-01` + `aws sts get-caller-identity`) | **PASS** (assumed `labops-runner-ecr`) |
| `aws_signing_helper credential-process` on `node1` (Pi) | **PASS** (`Version: 1`, 15m expiration) |
| `aws ecr get-login-password --region ap-south-1` | **PASS** (token returned) |
| ECR `describe-images` on allowed repo (`labops-test-1`) | **PASS** (`latest`) |
| ECR `create-repository` and `batch-delete-image` | **PASS** (both denied) |
| Expired (>5m) leaf cert fails `CreateSession` | **PASS** (HTTP 403 `AccessDeniedException: Untrusted signing certificate` at ~3m past `notAfter`) |
| Disabling profile fails `CreateSession` (kill switch) | **PASS** (re-enabled immediately after) |
| Already-issued 12h ECR token after profile disable | **Verified: STILL WORKS** (`docker login` + `docker pull labops-test-1:latest` succeeded while profile was disabled) |
| Multi-region push (3 regions: `ap-south-1`, `us-west-1`, `us-west-2`) via `arm64` `docker-credential-ecr-login` on **Pi (`node1`)** (no manual `docker login`) | **PASS** (`labops-test-1:from-node1-credhelper` pushed to all 3 regions) |
| ECR token cached on disk by `docker-credential-ecr-login` | **Verified:** `~/.ecr/cache.json` (`0600`, `18028` bytes) written; `docker/config.json` stores only `credHelpers` |
| Multi-region push (3 regions: `ap-south-1`, `us-west-1`, `us-west-2`) via `docker-credential-ecr-login` (no manual `docker login`) | **PASS** (2 images × 3 regions = 6 pushes succeeded) |

**Kill switch (instant cut-off for all runners):**
- Set `ProfileEnabled=false` on the CloudFormation stack, **or** run:
  ```bash
  aws rolesanywhere disable-profile --region ap-south-1 --profile-arn <PROFILE_ARN>
  ```
- Or disable the trust anchor:
  ```bash
  aws rolesanywhere disable-trust-anchor --region ap-south-1 --trust-anchor-id <TRUST_ANCHOR_ID>
  ```

---

## 11. Known Limitations and Open Items

- **AWS CLI on runners:** Not yet installed on `node1` or the simulator container (`pi/install.sh` does not install it yet).
- **ECR credential helper (`amazon-ecr-credential-helper`):** Not installed or configured in `~/.docker/config.json`.
- **Untested AWS behaviors:** ECR push/pull/deny tests, expired-cert `CreateSession` failure, profile-disable kill-switch test, already-issued ECR token revocation behavior, and 3-region ECR push tests are all **not tested**.
- **CIDR binding scope:** Vault `token_bound_cidrs` blocks a stolen `identity.key` used from another IP from minting new leaf certs, but does **not** restrict source IPs for already-minted 5m leaf certs, 15m STS creds, or 12h ECR tokens (`AllowedSourceIp` is off by default due to dynamic home IP).
- **Local Vault PoC:** `pki_root` runs in the same Vault container (not offline), unseal keys are stored in `.local/vault/init.json`, and `disable_mlock = true` is set for non-root Docker execution.
- **No CRL import:** `pki_ra` CRLs are not yet imported into IAM Roles Anywhere.
- **Static LAN IP:** Both laptop (`10.20.81.241`) and Pi (`10.20.81.169`) use DHCP; reserve them in DHCP so TLS SANs and `token_bound_cidrs` stay valid.
