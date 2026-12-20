#!/usr/bin/env bash
set -euo pipefail

# Sets up the 3-mount issuers-based Vault PKI hierarchy:
#   1. pki_root     (labops-root-ca)      — signs intermediates only, no leaf roles
#   2. pki_identity (labops-identity-int) — runner identity certs (30d TTL) for Vault cert auth
#   3. pki_ra       (labops-aws-ra-int)   — AWS Roles Anywhere leaf certs (this intermediate is the AWS trust anchor)
OP_TOKEN_FILE=".local/vault/operator.token"
VAULT_ADDR_INTERNAL="https://127.0.0.1:8200"
IDENTITY_TTL="${IDENTITY_TTL:-30d}"
PKI_OUT=".local/pki"

mkdir -p "$PKI_OUT"

if [ ! -f "$OP_TOKEN_FILE" ]; then
    echo "ERROR: $OP_TOKEN_FILE not found. Run scripts/vault-init-unseal.sh first." >&2
    exit 1
fi
OP_TOKEN=$(cat "$OP_TOKEN_FILE")

vexec() {
    docker compose exec -T \
        -e VAULT_ADDR="$VAULT_ADDR_INTERNAL" \
        -e VAULT_CACERT="/vault/tls/ca.crt" \
        -e VAULT_TOKEN="$OP_TOKEN" \
        vault vault "$@"
}

enable_pki() {
    local mount="$1"
    local max_ttl="$2"
    if ! vexec secrets list -format=json | jq -e "has(\"${mount}/\")" >/dev/null; then
        vexec secrets enable -path="$mount" pki
    fi
    vexec secrets tune -max-lease-ttl="$max_ttl" "$mount"
}

echo "1. Configuring pki_root (labops-root-ca)..."
enable_pki "pki_root" "87600h"
if ! vexec list -format=json pki_root/issuers >/dev/null 2>&1; then
    vexec write pki_root/root/generate/internal \
        common_name="labops-root-ca" \
        issuer_name="labops-root-ca" \
        key_type="ec" key_bits="256" \
        ttl="87600h" >/dev/null
    vexec write pki_root/config/urls \
        issuing_certificates="https://vault:8200/v1/pki_root/ca" \
        crl_distribution_points="https://vault:8200/v1/pki_root/crl" >/dev/null
fi
vexec read -field=certificate pki_root/issuer/default/pem > "$PKI_OUT/pki_root_ca.pem"

sign_intermediate() {
    local mount="$1"
    local cn="$2"
    local ttl="$3"
    local out_pem="$4"

    enable_pki "$mount" "$ttl"
    if ! vexec list -format=json "${mount}/issuers" >/dev/null 2>&1; then
        echo "Generating and signing intermediate $mount ($cn)..."
        local csr signed
        csr=$(vexec write -field=csr "${mount}/intermediate/generate/internal" \
            common_name="$cn" \
            key_type="ec" key_bits="256" \
            ttl="$ttl")
        signed=$(printf '%s' "$csr" | vexec write -field=certificate pki_root/root/sign-intermediate \
            issuer_ref="labops-root-ca" \
            csr=- \
            format="pem_bundle" \
            ttl="$ttl")
        printf '%s' "$signed" | vexec write "${mount}/intermediate/set-signed" certificate=- >/dev/null
        vexec write "${mount}/config/urls" \
            issuing_certificates="https://vault:8200/v1/${mount}/ca" \
            crl_distribution_points="https://vault:8200/v1/${mount}/crl" >/dev/null
    fi
    vexec read -field=certificate "${mount}/issuer/default/pem" > "$out_pem"
}

echo "2. Configuring pki_identity (labops-identity-int)..."
sign_intermediate "pki_identity" "labops-identity-int" "26280h" "$PKI_OUT/pki_identity_ca.pem"

# Role runner-identity: CSR-signed, 30d TTL, EC P-256, clientAuth only. Operator policy only.
vexec write pki_identity/roles/runner-identity \
    allow_any_name=false \
    allow_bare_domains=true \
    allowed_domains="runner-pi-01" \
    enforce_hostnames=false \
    allow_subdomains=false \
    allow_wildcard_certificates=false \
    allow_ip_sans=false \
    client_flag=true \
    server_flag=false \
    key_type="ec" \
    key_bits=256 \
    key_usage="DigitalSignature" \
    organization="labops-identity" \
    ttl="$IDENTITY_TTL" \
    max_ttl="$IDENTITY_TTL" \
    no_store=false >/dev/null

echo "3. Configuring pki_ra (labops-aws-ra-int — AWS trust anchor)..."
sign_intermediate "pki_ra" "labops-aws-ra-int" "26280h" "$PKI_OUT/pki_ra_ca.pem"

echo "4. Enabling auth/cert..."
if ! vexec auth list -format=json | jq -e 'has("cert/")' >/dev/null; then
    vexec auth enable cert
fi

echo "PKI setup complete."
echo "  Root CA:     $PKI_OUT/pki_root_ca.pem (treat as offline in production)"
echo "  Identity CA: $PKI_OUT/pki_identity_ca.pem (Vault cert auth only; NOT trusted by AWS)"
echo "  RA CA:       $PKI_OUT/pki_ra_ca.pem (upload THIS intermediate as AWS Trust Anchor)"
