#!/usr/bin/env bash
set -euo pipefail

# Generates a local TLS CA and Vault listener certificate with SANs for LAN_IP and SIM_VAULT_IP.
LAN_IP="${LAN_IP:-10.69.44.134}"
SIM_VAULT_IP="${SIM_VAULT_IP:-172.28.0.2}"
TLS_DIR=".local/vault/tls"
CFG_DIR=".local/vault/config"

mkdir -p "$TLS_DIR" "$CFG_DIR" ".local/vault/data" ".local/vault/audit" ".local/pki"
chmod 700 ".local"

cp docker/vault/vault.hcl "$CFG_DIR/vault.hcl"

if [ -f "$TLS_DIR/ca.crt" ] && [ -f "$TLS_DIR/vault.crt" ] && [ -f "$TLS_DIR/vault.key" ]; then
    echo "Vault TLS material already exists in $TLS_DIR (delete to regenerate)."
else
    echo "Generating Vault TLS CA and server cert for LAN_IP=${LAN_IP}, SIM_VAULT_IP=${SIM_VAULT_IP}..."

    # Generate EC P-256 listener CA
    openssl ecparam -name prime256v1 -genkey -noout -out "$TLS_DIR/ca.key"
    chmod 600 "$TLS_DIR/ca.key"
    openssl req -x509 -new -nodes -key "$TLS_DIR/ca.key" -sha256 -days 3650 \
        -subj "/CN=labops-vault-listener-ca" \
        -out "$TLS_DIR/ca.crt"

    # Generate Vault server key & CSR
    openssl ecparam -name prime256v1 -genkey -noout -out "$TLS_DIR/vault.key"
    chmod 600 "$TLS_DIR/vault.key"
    openssl req -new -key "$TLS_DIR/vault.key" \
        -subj "/CN=labops-vault" \
        -out "$TLS_DIR/vault.csr"

    cat > "$TLS_DIR/vault-ext.cnf" <<EOF
basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=@alt_names

[alt_names]
DNS.1=localhost
DNS.2=vault
DNS.3=labops-vault
IP.1=127.0.0.1
IP.2=${LAN_IP}
IP.3=${SIM_VAULT_IP}
EOF

    openssl x509 -req -in "$TLS_DIR/vault.csr" \
        -CA "$TLS_DIR/ca.crt" -CAkey "$TLS_DIR/ca.key" -CAcreateserial \
        -out "$TLS_DIR/vault.crt" -days 825 -sha256 \
        -extfile "$TLS_DIR/vault-ext.cnf"

    rm -f "$TLS_DIR/vault.csr" "$TLS_DIR/vault-ext.cnf" "$TLS_DIR/ca.srl"
    chmod 644 "$TLS_DIR/ca.crt" "$TLS_DIR/vault.crt"
    # Readable by non-root vault container (uid 100, gid 1000)
    chmod 640 "$TLS_DIR/vault.key"
    chgrp 1000 "$TLS_DIR/vault.key" 2>/dev/null || true
fi

FP=$(openssl x509 -in "$TLS_DIR/ca.crt" -noout -fingerprint -sha256 | cut -d= -f2)
echo "Vault listener CA SHA-256 fingerprint (verify out-of-band on Pi):"
echo "  ${FP}"
