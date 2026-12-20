# Threat Model

| Compromised artifact | What an attacker gains | Worst-case window | Mitigation |
| --- | --- | --- | --- |
| **Identity private key** (`identity.key`) | Can authenticate to Vault `auth/cert` as `runner-pi-01` **only from the bound IP/32**, and mint 5m Roles Anywhere leaf certs. Cannot call `issue/*`, `pki_identity/*`, or `sys/*`. | Up to **30 days** (identity cert TTL) until revoked or cert-auth role deleted. | `0600` owned by `labops-broker`, CIDR-bound to runner IP/32, out-of-band fingerprint enrollment. |
| **Leaf cert + ephemeral key** (`ra.crt`, `ra.key`) | Can call `CreateSession` on AWS IAM Roles Anywhere for `labops-runner-ecr` (scoped push/pull on granted `labops-*` repos only). | **5 minutes** (leaf cert TTL). | Stored on tmpfs (`/run/labops`, `0600`), renewed every 2m, no renewal of Vault batch token. |
| **STS session credentials** | Same scoped ECR push/pull permissions as `labops-runner-ecr` (and inline session policy). | **15 minutes** (`durationSeconds=900`). | Short session duration; optional `aws:SourceIp` deny when a static egress IP is available. |
| **ECR authorization token** | Docker registry push/pull on the granted `labops-*` repos. | **12 hours** (fixed AWS ECR token TTL). | Minted at job time only (`labops-ecr-login`), never cached on a long-lived cron. |
| **Vault listener CA** (`vault-ca.crt`) | Public cert; no signing capability. | N/A | Fingerprint verified out-of-band at enrollment. |
