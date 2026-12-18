# cert-manager: sign CSRs against the internal intermediate CA only.
path "pki_int/sign/platform-internal" {
  capabilities = ["create", "update"]
}
