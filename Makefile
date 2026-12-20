SHELL := /usr/bin/env bash
-include .env
export

LAN_IP       ?= 10.69.44.134
RUNNER_NAME  ?= runner-pi-01
SIM_RUNNER_IP ?= 172.28.0.10
LEAF_TTL     ?= 5m
TOKEN_TTL    ?= 20m

.PHONY: help vault-tls vault-up vault-init vault-pki approve \
        helper helper-arm64 verify-patch sim-up sim-down test

help:
	@echo "Targets:"
	@echo "  vault-tls     Generate local TLS CA and Vault server cert (SANs: LAN_IP, SIM_VAULT_IP)"
	@echo "  vault-up      Start Vault container (bound to LAN_IP:8200 only)"
	@echo "  vault-init    Initialize, unseal, enable audit log, create operator token, revoke root"
	@echo "  vault-pki     Configure pki_root, pki_identity, pki_ra, and auth/cert"
	@echo "  approve       Approve a runner CSR (CSR=... FINGERPRINT=... [RUNNER=...] [IP=...])"
	@echo "  helper        Build unmodified aws_signing_helper (amd64) in golang Docker container"
	@echo "  helper-arm64  Cross-build aws_signing_helper (arm64) for Raspberry Pi"
	@echo "  verify-patch  Verify optional patches/*.patch apply cleanly"
	@echo "  sim-up        Build and start the runner simulator container"
	@echo "  sim-down      Stop the runner simulator container"
	@echo "  test          Run end-to-end verification tests"

vault-tls:
	./scripts/gen-vault-tls.sh

vault-up: vault-tls
	docker compose up -d vault

vault-init:
	./scripts/vault-init-unseal.sh

vault-pki:
	./scripts/vault-setup-pki.sh

approve:
	@test -n "$(CSR)" || (echo "Usage: make approve CSR=path FINGERPRINT=sha256 [RUNNER=name] [IP=ip]" >&2; exit 1)
	@test -n "$(FINGERPRINT)" || (echo "Usage: make approve CSR=path FINGERPRINT=sha256 [RUNNER=name] [IP=ip]" >&2; exit 1)
	./scripts/approve-runner.sh \
		--csr "$(CSR)" \
		--fingerprint "$(FINGERPRINT)" \
		--runner "$(or $(RUNNER),$(RUNNER_NAME))" \
		--ip "$(or $(IP),$(SIM_RUNNER_IP))" \
		--leaf-ttl "$(LEAF_TTL)" \
		--token-ttl "$(TOKEN_TTL)"

helper:
	./scripts/build-helper.sh amd64

helper-arm64:
	./scripts/build-helper.sh arm64

verify-patch:
	./scripts/verify-patch.sh

sim-up:
	docker compose --profile simulator up -d --build simulator

sim-down:
	docker compose --profile simulator rm -sf simulator

test:
	./tests/run-tests.sh
