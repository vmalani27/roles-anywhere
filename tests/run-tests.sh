#!/usr/bin/env bash
set -euo pipefail

# End-to-end verification tests for Roles Anywhere + Vault PKI runner.
# Designed to run after Vault, simulator, and CloudFormation stack are up.
RUNNER_NAME="${RUNNER_NAME:-runner-pi-01}"
VAULT_CA=".local/vault/tls/ca.crt"
SIM_VAULT_ADDR="https://${SIM_VAULT_IP:-172.28.0.2}:8200"
HOST_VAULT_ADDR="https://${LAN_IP:-10.69.44.134}:${VAULT_PORT:-8200}"

pass() { printf "PASS: %s\n" "$1"; }
fail() { printf "FAIL: %s\n" "$1" >&2; exit 1; }

echo "=== 1. Cert-auth login CIDR binding ==="
SIM_TOKEN=$(docker compose exec -T simulator \
    curl -sfS --cacert /etc/labops/vault-ca.crt \
    --cert /var/lib/labops/identity.crt \
    --key /var/lib/labops/identity.key \
    -X POST -H "Content-Type: application/json" \
    -d "{\"name\":\"${RUNNER_NAME}\"}" \
    "${SIM_VAULT_ADDR}/v1/auth/cert/login" | jq -r '.auth.client_token')
[ -n "$SIM_TOKEN" ] && [ "$SIM_TOKEN" != "null" ] || fail "Simulator cert-auth login failed"
pass "Cert-auth login succeeded from simulator IP"

if curl -sfS --cacert "$VAULT_CA" \
    --cert ".local/enrolled/${RUNNER_NAME}/identity.crt" \
    --key ".local/sim/identity.key" \
    -X POST -H "Content-Type: application/json" \
    -d "{\"name\":\"${RUNNER_NAME}\"}" \
    "${HOST_VAULT_ADDR}/v1/auth/cert/login" >/dev/null 2>&1; then
    fail "Cert-auth login unexpectedly succeeded from host IP"
fi
pass "Cert-auth login rejected from host IP (CIDR bound)"

echo "=== 2. Runner policy denials ==="
for path in \
    "pki_ra/issue/${RUNNER_NAME}" \
    "pki_ra/issue/other-role" \
    "pki_identity/sign/runner-identity" \
    "sys/mounts" \
    "pki_ra/roles/${RUNNER_NAME}"; do
    CODE=$(docker compose exec -T simulator \
        curl -s -o /dev/null -w "%{http_code}" --cacert /etc/labops/vault-ca.crt \
        -X POST -H "X-Vault-Token: ${SIM_TOKEN}" -H "Content-Type: application/json" \
        -d '{"common_name":"evil"}' \
        "${SIM_VAULT_ADDR}/v1/${path}")
    if [ "$CODE" != "403" ]; then
        fail "Expected 403 for ${path}, got ${CODE}"
    fi
    pass "Denied ${path} (HTTP 403)"
done

echo "=== 3. Leaf renewal & CA separation ==="
docker compose exec -T simulator \
    env VAULT_ADDR="$SIM_VAULT_ADDR" RUNNER_NAME="$RUNNER_NAME" \
    labops-renew-leaf >/dev/null
docker compose exec -T simulator \
    openssl verify -partial_chain -CAfile /etc/labops/pki/pki_ra_ca.pem /run/labops/ra.crt >/dev/null \
    || fail "Leaf cert failed validation against pki_ra CA"
pass "Leaf cert validates against pki_ra CA"

if docker compose exec -T simulator \
    openssl verify -partial_chain -CAfile /etc/labops/pki/pki_identity_ca.pem /run/labops/ra.crt >/dev/null 2>&1; then
    fail "Leaf cert unexpectedly validated against pki_identity CA"
fi
pass "Leaf cert fails validation against pki_identity CA"

echo "=== 4. Audit log remote_address inspection ==="
if [ -f .local/vault/audit/audit.log ]; then
    echo "Recent remote_address values in .local/vault/audit/audit.log:"
    grep '"auth/cert/login"' .local/vault/audit/audit.log | jq -r '.request.remote_address' | sort -u || true
fi

echo "All automated Vault & PKI checks completed."
echo "Note: Run AWS STS/ECR tests (steps 4-8) once CloudFormation stack and ECR repo are deployed."
