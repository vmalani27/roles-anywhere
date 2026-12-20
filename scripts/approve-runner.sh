#!/usr/bin/env bash
set -euo pipefail

# Out-of-band runner enrollment approval.
# Usage: scripts/approve-runner.sh --csr <path> --fingerprint <sha256> --runner <name> --ip <runner-ip> [--leaf-ttl 5m] [--token-ttl 20m]

CSR=""
EXPECTED_FP=""
RUNNER=""
RUNNER_IP=""
LEAF_TTL="${LEAF_TTL:-5m}"
TOKEN_TTL="${TOKEN_TTL:-20m}"
OP_TOKEN_FILE=".local/vault/operator.token"
VAULT_ADDR_INTERNAL="https://127.0.0.1:8200"

while [ $# -gt 0 ]; do
    case "$1" in
        --csr) CSR="$2"; shift 2 ;;
        --fingerprint) EXPECTED_FP="$2"; shift 2 ;;
        --runner) RUNNER="$2"; shift 2 ;;
        --ip) RUNNER_IP="$2"; shift 2 ;;
        --leaf-ttl) LEAF_TTL="$2"; shift 2 ;;
        --token-ttl) TOKEN_TTL="$2"; shift 2 ;;
        *) echo "Unknown arg: $1" >&2; exit 1 ;;
    esac
done

if [ -z "$CSR" ] || [ -z "$EXPECTED_FP" ] || [ -z "$RUNNER" ] || [ -z "$RUNNER_IP" ]; then
    echo "Usage: $0 --csr <path> --fingerprint <sha256-hex> --runner <name> --ip <runner-ip>" >&2
    exit 1
fi
[ -f "$CSR" ] || { echo "ERROR: CSR file not found: $CSR" >&2; exit 1; }
[ -f "$OP_TOKEN_FILE" ] || { echo "ERROR: Operator token missing: $OP_TOKEN_FILE" >&2; exit 1; }

# Compute SHA-256 fingerprint of the CSR public key (DER)
ACTUAL_FP=$(openssl req -in "$CSR" -pubkey -noout \
    | openssl pkey -pubin -outform DER \
    | openssl dgst -sha256 -r | awk '{print $1}')

NORM_EXPECTED=$(echo "$EXPECTED_FP" | tr -d ':' | tr '[:upper:]' '[:lower:]')
NORM_ACTUAL=$(echo "$ACTUAL_FP" | tr -d ':' | tr '[:upper:]' '[:lower:]')

if [ "$NORM_EXPECTED" != "$NORM_ACTUAL" ]; then
    echo "ERROR: CSR public-key fingerprint mismatch!" >&2
    echo "  Expected (from console): $NORM_EXPECTED" >&2
    echo "  Actual (from CSR file):  $NORM_ACTUAL" >&2
    exit 1
fi
echo "Fingerprint verified: $ACTUAL_FP"

OP_TOKEN=$(cat "$OP_TOKEN_FILE")
vexec() {
    docker compose exec -T \
        -e VAULT_ADDR="$VAULT_ADDR_INTERNAL" \
        -e VAULT_CACERT="/vault/tls/ca.crt" \
        -e VAULT_TOKEN="$OP_TOKEN" \
        vault vault "$@"
}

# 1. Create/update pki_ra role for this runner (sign-only, strict constraints)
echo "Creating pki_ra role '${RUNNER}' (ttl=${LEAF_TTL})..."
vexec write "pki_ra/roles/${RUNNER}" \
    allow_any_name=false \
    allow_bare_domains=true \
    allowed_domains="$RUNNER" \
    enforce_hostnames=false \
    allow_subdomains=false \
    allow_wildcard_certificates=false \
    allow_ip_sans=false \
    use_csr_common_name=false \
    use_csr_sans=false \
    client_flag=true \
    server_flag=false \
    key_type="ec" \
    key_bits=256 \
    key_usage="DigitalSignature" \
    organization="labops-aws-ra" \
    not_before_duration="30s" \
    ttl="$LEAF_TTL" \
    max_ttl="$LEAF_TTL" \
    no_store=false >/dev/null

# 2. Write narrow runner policy (sign endpoint only, pinned CN and TTL)
echo "Writing Vault policy '${RUNNER}'..."
vexec policy write "$RUNNER" - <<EOF
# Narrow runner policy: sign-only on pki_ra/sign/${RUNNER} with pinned common_name and ttl.
path "pki_ra/sign/${RUNNER}" {
  capabilities = ["update"]
  allowed_parameters = {
    "csr"         = []
    "common_name" = ["${RUNNER}"]
    "ttl"         = ["${LEAF_TTL}"]
  }
}
EOF

# 3. Create auth/cert role bound to pki_identity CA, CN, and runner IP/32
echo "Creating auth/cert role '${RUNNER}' (token_bound_cidrs=${RUNNER_IP}/32, token_ttl=${TOKEN_TTL})..."
IDENTITY_CA=$(cat .local/pki/pki_identity_ca.pem)
printf '%s' "$IDENTITY_CA" | vexec write "auth/cert/certs/${RUNNER}" \
    display_name="$RUNNER" \
    certificate=- \
    allowed_common_names="$RUNNER" \
    token_bound_cidrs="${RUNNER_IP}/32" \
    token_policies="$RUNNER" \
    token_ttl="$TOKEN_TTL" \
    token_max_ttl="$TOKEN_TTL" \
    token_no_default_policy=true \
    token_type="batch" >/dev/null

# 4. Sign the runner's identity CSR via pki_identity/sign/runner-identity
OUT_DIR=".local/enrolled/${RUNNER}"
mkdir -p "$OUT_DIR"
echo "Signing identity CSR via pki_identity/sign/runner-identity..."
cat "$CSR" | vexec write -field=certificate pki_identity/sign/runner-identity \
    csr=- \
    common_name="$RUNNER" \
    ttl="${IDENTITY_TTL:-30d}" > "$OUT_DIR/identity.crt"

cp .local/pki/pki_identity_ca.pem "$OUT_DIR/pki_identity_ca.pem"
cp .local/pki/pki_ra_ca.pem "$OUT_DIR/pki_ra_ca.pem"
cp .local/vault/tls/ca.crt "$OUT_DIR/vault-ca.crt"

echo "Enrollment approved. Public artifacts written to $OUT_DIR/:"
ls -la "$OUT_DIR"
