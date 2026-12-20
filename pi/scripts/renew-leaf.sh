#!/usr/bin/env bash
set -euo pipefail

# Logs into Vault via auth/cert using the runner's identity cert/key, generates a fresh
# ephemeral EC P-256 key and CSR, calls pki_ra/sign/<runner>, and writes leaf cert+key
# to tmpfs (/run/labops, 0600 broker-only).
VAULT_ADDR="${VAULT_ADDR:?VAULT_ADDR must be set}"
VAULT_CACERT="${VAULT_CACERT:-/etc/labops/vault-ca.crt}"
RUNNER_NAME="${RUNNER_NAME:-$(hostname)}"
LEAF_TTL="${LEAF_TTL:-5m}"
STATE_DIR="${STATE_DIR:-/var/lib/labops}"
RUN_DIR="${RUN_DIR:-/run/labops}"

ID_KEY="${STATE_DIR}/identity.key"
ID_CRT="${STATE_DIR}/identity.crt"

# Clock sanity check (Raspberry Pi has no hardware RTC)
if command -v chronyc >/dev/null 2>&1; then
    if ! chronyc tracking >/dev/null 2>&1; then
        echo "WARNING: chrony not synchronized; certificate validation may fail due to clock skew." >&2
    fi
fi

[ -f "$ID_KEY" ] || { echo "ERROR: Missing identity key $ID_KEY" >&2; exit 1; }
[ -f "$ID_CRT" ] || { echo "ERROR: Missing identity cert $ID_CRT" >&2; exit 1; }

mkdir -p "$RUN_DIR"
chmod 700 "$RUN_DIR"

# 1. Authenticate to Vault via auth/cert (no shared secret)
CLIENT_TOKEN=$(curl -sfS \
    --cacert "$VAULT_CACERT" \
    --cert "$ID_CRT" \
    --key "$ID_KEY" \
    -X POST \
    -H "Content-Type: application/json" \
    -d "{\"name\":\"${RUNNER_NAME}\"}" \
    "${VAULT_ADDR}/v1/auth/cert/login" | jq -r '.auth.client_token')

if [ -z "$CLIENT_TOKEN" ] || [ "$CLIENT_TOKEN" = "null" ]; then
    echo "ERROR: Vault cert-auth login failed." >&2
    exit 1
fi

# 2. Generate fresh ephemeral EC P-256 key and CSR (private key never leaves runner)
TMP_KEY="${RUN_DIR}/ra.key.tmp"
TMP_CSR="${RUN_DIR}/ra.csr.tmp"
TMP_CRT="${RUN_DIR}/ra.crt.tmp"
trap 'rm -f "$TMP_CSR" "$TMP_KEY" "$TMP_CRT"' EXIT

openssl ecparam -name prime256v1 -genkey -noout -out "$TMP_KEY"
chmod 600 "$TMP_KEY"
openssl req -new -key "$TMP_KEY" \
    -subj "/CN=${RUNNER_NAME}" \
    -out "$TMP_CSR"

CSR_JSON=$(jq -Rs --arg cn "$RUNNER_NAME" --arg ttl "$LEAF_TTL" \
    '{csr: ., common_name: $cn, ttl: $ttl}' "$TMP_CSR")

# 3. Call sign-only endpoint (issue/* is denied by policy)
LEAF_PEM=$(curl -sfS \
    --cacert "$VAULT_CACERT" \
    -X POST \
    -H "X-Vault-Token: ${CLIENT_TOKEN}" \
    -H "Content-Type: application/json" \
    -d "$CSR_JSON" \
    "${VAULT_ADDR}/v1/pki_ra/sign/${RUNNER_NAME}" | jq -r '.data.certificate')

if [ -z "$LEAF_PEM" ] || [ "$LEAF_PEM" = "null" ]; then
    echo "ERROR: Failed to sign RA leaf certificate." >&2
    exit 1
fi

printf '%s\n' "$LEAF_PEM" > "$TMP_CRT"
chmod 600 "$TMP_CRT"

mv -f "$TMP_KEY" "${RUN_DIR}/ra.key"
mv -f "$TMP_CRT" "${RUN_DIR}/ra.crt"
rm -f "$TMP_CSR"

echo "Renewed RA leaf cert at ${RUN_DIR}/ra.crt (CN=${RUNNER_NAME}, TTL=${LEAF_TTL})"
