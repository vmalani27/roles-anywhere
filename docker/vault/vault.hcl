ui            = false
disable_mlock = false

storage "file" {
  path = "/vault/data"
}

listener "tcp" {
  address       = "0.0.0.0:8200"
  tls_cert_file = "/vault/tls/vault.crt"
  tls_key_file  = "/vault/tls/vault.key"
  # Request client certificates when presented, but keep them optional
  # so non-cert-auth routes (e.g. operator token, health) continue to work.
  tls_require_and_verify_client_cert = false
}

api_addr = "https://127.0.0.1:8200"
