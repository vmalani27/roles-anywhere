FROM debian:bookworm-slim

RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends \
    ca-certificates curl jq openssl python3 sudo unzip chrony \
    && rm -rf /var/lib/apt/lists/*

# Create separated users: labops-broker owns identity & RA keys; runner runs CI jobs
RUN useradd -r -m -s /usr/sbin/nologin labops-broker \
    && useradd -m -s /bin/bash runner \
    && mkdir -p /var/lib/labops /run/labops /etc/labops \
    && chown labops-broker:labops-broker /var/lib/labops /run/labops \
    && chmod 700 /var/lib/labops /run/labops

COPY pi/scripts/ /usr/local/lib/labops/
RUN chmod 755 /usr/local/lib/labops/*.sh \
    && ln -sf /usr/local/lib/labops/enroll-request.sh /usr/local/bin/labops-enroll-request \
    && ln -sf /usr/local/lib/labops/renew-leaf.sh /usr/local/bin/labops-renew-leaf \
    && ln -sf /usr/local/lib/labops/labops-ecr-login.sh /usr/local/bin/labops-ecr-login

# Single sudoers rule allowing runner to execute ONLY labops-ecr-login as labops-broker
RUN echo "runner ALL=(labops-broker) NOPASSWD: /usr/local/bin/labops-ecr-login" > /etc/sudoers.d/labops-ecr \
    && chmod 440 /etc/sudoers.d/labops-ecr
