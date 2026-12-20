# Roles Anywhere + Vault PKI Runner (Raspberry Pi to ECR, no secret zero)

Proof of concept where a Raspberry Pi (or local Docker simulator) pushes and pulls images in AWS private ECR (`ap-south-1`) using **AWS IAM Roles Anywhere** backed by **HashiCorp Vault PKI** running in Docker on a laptop—with **no pre-shared secrets** and **no ACM Private CA**.

## Architecture

```mermaid
flowchart LR
    subgraph Laptop["Laptop (Debian 13)"]
        V["Vault Server (Docker, TLS, file storage)"]
        Root["pki_root (labops-root-ca)"]
        IdCA["pki_identity (labops-identity-int)"]
        RaCA["pki_ra (labops-aws-ra-int)"]
        V --- Root
        Root --> IdCA
        Root --> RaCA
    end

    subgraph Pi["Raspberry Pi / Simulator"]
        Broker["labops-broker (owns keys)"]
        Runner["runner (CI jobs, sudoers rule only)"]
        Helper["aws_signing_helper"]
        Broker --> Helper
        Runner -. "sudo labops-ecr-login" .-> Broker
    end

    subgraph AWS["AWS Account 586177432842"]
        TA["Trust Anchor (pki_ra intermediate)"]
        Prof["Profile (900s + inline session policy)"]
        Role["IAM Role labops-runner-ecr"]
        ECR["Private ECR (ap-south-1, labops-*)"]
        TA --> Prof --> Role --> ECR
    end

    Broker -- "1. auth/cert (identity.crt, CIDR bound)" --> V
    Broker -- "2. pki_ra/sign/runner-pi-01 (5m leaf)" --> RaCA
    Helper -- "3. CreateSession (leaf cert)" --> TA
    Runner -- "4. docker login/push/pull" --> ECR
```

## Key Security Properties

- **No secret zero:** The Pi generates its EC P-256 identity key locally (`0600`, `labops-broker` only). Enrollment requires an out-of-band human check of the CSR public-key SHA-256 fingerprint. The remaining trust root is that fingerprint check plus the identity private key on the Pi.
- **CA separation:** `pki_root` signs only the two intermediates (treat it as offline in production). AWS trusts **only** `pki_ra`. An identity certificate from `pki_identity` presented to AWS is useless.
- **Sign-only issuance:** Runner policy allows `update` on `pki_ra/sign/<runner>` only, with `common_name` and `ttl` pinned. `pki_ra/issue/*` is denied; private keys never touch Vault.
- **Dockerized Vault:** Runs `hashicorp/vault:1.18.3` non-root with `IPC_LOCK`, bound strictly to `${LAN_IP}:8200:8200` (never `0.0.0.0`). Storage, config, TLS, unseal keys, and audit logs live in gitignored `.local/`. The root token is revoked immediately after bootstrap.
- **Regions kept separate:** `RA_REGION` (Roles Anywhere) and `ECR_REGION` (`ap-south-1` for private ECR login) are separate variables.

## Quickstart (Laptop)

```bash
cp .env.example .env   # set LAN_IP, ALLOWED_ECR_REPOS
make vault-up          # generates TLS certs and starts Vault container
make vault-init        # init/unseal, enable audit log, create operator token, revoke root
make vault-pki         # create pki_root, pki_identity, pki_ra, enable auth/cert
make helper            # build unmodified aws_signing_helper (amd64) in golang Docker container
make sim-up            # start runner simulator container (172.28.0.10)
```

## Quickstart (Enrollment — no secret zero)

```bash
# On simulator (or Pi as labops-broker):
docker compose exec simulator labops-enroll-request
# Copy the printed CSR path and SHA-256 fingerprint, verify out-of-band, then on laptop:
make approve CSR=.local/sim/identity.csr FINGERPRINT=<sha256> RUNNER=runner-pi-01 IP=172.28.0.10
cp .local/enrolled/runner-pi-01/identity.crt .local/sim/identity.crt
```

## Kill Switch

To cut off all runners immediately:
- Set `ProfileEnabled=false` in the CloudFormation stack (or run `aws rolesanywhere disable-profile --profile-arn <ARN>`), **or**
- Disable the Trust Anchor (`aws rolesanywhere disable-trust-anchor --trust-anchor-id <ID>`).

See [docs/threat-model.md](docs/threat-model.md) and [docs/production-notes.md](docs/production-notes.md).
