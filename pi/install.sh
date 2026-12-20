#!/usr/bin/env bash
set -euo pipefail

# Installer for Raspberry Pi OS 64-bit (arm64).
# Run with sudo on the Pi after copying the repo (or this pi/ directory).
if [ "$(id -u)" -ne 0 ]; then
    echo "Please run as root (sudo pi/install.sh)." >&2
    exit 1
fi

apt-get update
apt-get install -y --no-install-recommends \
    ca-certificates curl jq openssl chrony docker.io sudo

systemctl enable --now chrony
systemctl enable --now docker

# Create separated users
id -u labops-broker >/dev/null 2>&1 || useradd -r -m -s /usr/sbin/nologin labops-broker
id -u runner >/dev/null 2>&1 || useradd -m -s /bin/bash runner
usermod -aG docker runner

mkdir -p /var/lib/labops /run/labops /etc/labops /usr/local/lib/labops
chown labops-broker:labops-broker /var/lib/labops /run/labops
chmod 700 /var/lib/labops /run/labops

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cp "${SCRIPT_DIR}/scripts/"*.sh /usr/local/lib/labops/
chmod 755 /usr/local/lib/labops/*.sh
ln -sf /usr/local/lib/labops/enroll-request.sh /usr/local/bin/labops-enroll-request
ln -sf /usr/local/lib/labops/renew-leaf.sh /usr/local/bin/labops-renew-leaf
ln -sf /usr/local/lib/labops/labops-ecr-login.sh /usr/local/bin/labops-ecr-login

# Restrict runner to ONLY labops-ecr-login as labops-broker
cat > /etc/sudoers.d/labops-ecr <<'EOF'
runner ALL=(labops-broker) NOPASSWD: /usr/local/bin/labops-ecr-login
EOF
chmod 440 /etc/sudoers.d/labops-ecr

# Install systemd service and timer (every 2 minutes with jitter)
cat > /etc/systemd/system/labops-renew.service <<'EOF'
[Unit]
Description=Renew AWS Roles Anywhere leaf cert from Vault PKI
After=network-online.target chrony.service
Wants=network-online.target

[Service]
Type=oneshot
User=labops-broker
Group=labops-broker
EnvironmentFile=/etc/labops/runner.env
ExecStart=/usr/local/bin/labops-renew-leaf
RuntimeDirectory=labops
RuntimeDirectoryMode=0700
RuntimeDirectoryPreserve=yes
EOF

cat > /etc/systemd/system/labops-renew.timer <<'EOF'
[Unit]
Description=Renew AWS Roles Anywhere leaf cert every 2 minutes

[Timer]
OnBootSec=15s
OnUnitActiveSec=2min
RandomizedDelaySec=15s
Unit=labops-renew.service

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
echo "Pi install complete."
echo "Next steps:"
echo "  1. Create /etc/labops/runner.env with VAULT_ADDR, RUNNER_NAME, TRUST_ANCHOR_ARN, PROFILE_ARN, ROLE_ARN, RA_REGION, ECR_REGION"
echo "  2. Copy bin/aws_signing_helper-arm64 to /usr/local/bin/aws_signing_helper (chmod 755)"
echo "  3. Run: sudo -u labops-broker /usr/local/bin/labops-enroll-request"
echo "  4. Copy identity.crt and vault-ca.crt back, verify Vault CA fingerprint out-of-band, then enable:"
echo "     systemctl enable --now labops-renew.timer"
