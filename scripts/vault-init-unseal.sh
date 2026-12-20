#!/usr/bin/env bash
set -euo pipefail

# Idempotently initializes and unseals the Dockerized Vault server, enables file audit,
# creates an operator-policy token, and revokes the initial root token.
INIT_FILE=".local/vault/init.json"
OP_TOKEN_FILE=".local/vault/operator.token"
VAULT_ADDR_INTERNAL="https://127.0.0.1:8200"

vexec() {
    docker compose exec -T \
        -e VAULT_ADDR="$VAULT_ADDR_INTERNAL" \
        -e VAULT_CACERT="/vault/tls/ca.crt" \
        vault vault "$@"
}

echo "Waiting for Vault container to respond..."
for i in $(seq 1 30); do
    if vexec status >/dev/null 2>&1 || [ $? -eq 2 ]; then
        break
    fi
    sleep 1
done

INIT_STATUS=$(vexec status -format=json 2>/dev/null || true)
INITIALIZED=$(echo "$INIT_STATUS" | jq -r '.initialized // false')
SEALED=$(echo "$INIT_STATUS" | jq -r '.sealed // true')

if [ "$INITIALIZED" != "true" ]; then
    echo "Initializing Vault (3 key shares, threshold 2)..."
    mkdir -p .local/vault
    vexec operator init -key-shares=3 -key-threshold=2 -format=json > "$INIT_FILE"
    chmod 600 "$INIT_FILE"
    SEALED="true"
fi

if [ "$SEALED" = "true" ]; then
    if [ ! -f "$INIT_FILE" ]; then
        echo "ERROR: Vault is sealed and $INIT_FILE is missing." >&2
        exit 1
    fi
    echo "Unsealing Vault..."
    for idx in 0 1; do
        KEY=$(jq -r ".unseal_keys_b64[$idx]" "$INIT_FILE")
        vexec operator unseal "$KEY" >/dev/null
    done
fi

if [ -f "$OP_TOKEN_FILE" ]; then
    echo "Vault is unsealed and operator token already exists at $OP_TOKEN_FILE."
    exit 0
fi

ROOT_TOKEN=$(jq -r '.root_token // empty' "$INIT_FILE")
if [ -z "$ROOT_TOKEN" ]; then
    echo "ERROR: No root token found in $INIT_FILE and no operator token at $OP_TOKEN_FILE." >&2
    exit 1
fi

echo "Enabling file audit device at /vault/audit/audit.log..."
vexec_root() {
    docker compose exec -T \
        -e VAULT_ADDR="$VAULT_ADDR_INTERNAL" \
        -e VAULT_CACERT="/vault/tls/ca.crt" \
        -e VAULT_TOKEN="$ROOT_TOKEN" \
        vault vault "$@"
}

if ! vexec_root audit list -format=json | jq -e 'has("file/")' >/dev/null; then
    vexec_root audit enable file file_path=/vault/audit/audit.log
fi

echo "Writing operator policy..."
vexec_root policy write operator - <<'EOF'
# Operator policy for bootstrapping PKI, cert-auth roles, and runner policies.
path "sys/mounts*"          { capabilities = ["create", "read", "update", "delete", "list", "sudo"] }
path "sys/auth*"            { capabilities = ["create", "read", "update", "delete", "list", "sudo"] }
path "sys/policies/acl/*"   { capabilities = ["create", "read", "update", "delete", "list"] }
path "auth/cert/*"          { capabilities = ["create", "read", "update", "delete", "list"] }
path "pki_root/*"           { capabilities = ["create", "read", "update", "delete", "list"] }
path "pki_identity/*"       { capabilities = ["create", "read", "update", "delete", "list"] }
path "pki_ra/*"             { capabilities = ["create", "read", "update", "delete", "list"] }
EOF

echo "Creating operator token (saving to $OP_TOKEN_FILE)..."
OP_TOKEN=$(vexec_root token create -orphan -policy=operator -period=24h -format=json | jq -r '.auth.client_token')
printf '%s' "$OP_TOKEN" > "$OP_TOKEN_FILE"
chmod 600 "$OP_TOKEN_FILE"

echo "Revoking initial root token..."
vexec_root token revoke -self
jq 'del(.root_token)' "$INIT_FILE" > "${INIT_FILE}.tmp" && mv "${INIT_FILE}.tmp" "$INIT_FILE"
chmod 600 "$INIT_FILE"

echo "Done. Root token revoked; future commands use $OP_TOKEN_FILE."
