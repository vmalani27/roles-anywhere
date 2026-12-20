#!/usr/bin/env bash
set -euo pipefail

# Generates a local EC P-256 identity key (0600, never leaves the device) and a CSR
# with CN = hostname (or RUNNER_NAME), then prints the CSR public-key SHA-256 fingerprint.
RUNNER_NAME="${RUNNER_NAME:-$(hostname)}"
STATE_DIR="${STATE_DIR:-/var/lib/labops}"
KEY_FILE="${STATE_DIR}/identity.key"
CSR_FILE="${STATE_DIR}/identity.csr"

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"

if [ ! -f "$KEY_FILE" ]; then
    openssl ecparam -name prime256v1 -genkey -noout -out "$KEY_FILE"
    chmod 600 "$KEY_FILE"
fi

openssl req -new -key "$KEY_FILE" \
    -subj "/CN=${RUNNER_NAME}/O=labops-identity" \
    -out "$CSR_FILE"
chmod 644 "$CSR_FILE"

FP=$(openssl req -in "$CSR_FILE" -pubkey -noout \
    | openssl pkey -pubin -outform DER \
    | openssl dgst -sha256 -r | awk '{print $1}')

echo "Runner identity CSR created: ${CSR_FILE}"
echo "Runner name (CN):            ${RUNNER_NAME}"
echo "CSR public-key SHA-256 FP:   ${FP}"
echo ""
echo "Copy ${CSR_FILE} (public) to the laptop and run:"
echo "  make approve CSR=${CSR_FILE} FINGERPRINT=${FP} RUNNER=${RUNNER_NAME} IP=<runner-ip>"
