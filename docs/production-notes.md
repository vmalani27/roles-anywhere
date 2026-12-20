# Production Notes

- **Offline Root CA:** In production, generate `pki_root` (`labops-root-ca`) on an air-gapped machine, sign the `pki_identity` and `pki_ra` intermediates offline, and never mount `pki_root` on the running Vault server.
- **HSM / TPM-backed keys:** Store the Raspberry Pi identity private key in a TPM 2.0 module or hardware token (PKCS#11) rather than a file on disk, and use Vault Enterprise HSM auto-unseal or AWS KMS auto-unseal instead of `.local/vault/init.json`.
- **CRL import:** Publish CRLs from `pki_ra` and import them into IAM Roles Anywhere (`aws rolesanywhere import-crl`) on a schedule so compromised runner leaf certs can be revoked before expiry.
- **SourceIp tradeoff:** The CloudFormation template includes an optional `AllowedSourceIp` parameter that adds a `NotIpAddress` deny (`aws:ViaAWSService=false`) to the profile session policy. It is **off by default** because residential ISPs rotate public IPs. Enable it if your runner egresses through a static IP or NAT gateway.
- **OIDC alternative:** If your CI platform supports native OIDC workload identity (e.g., GitHub Actions, GitLab CI, Buildkite), prefer IAM OIDC federation over self-managed X.509 PKI to eliminate operating Vault and enrollment ceremonies.
