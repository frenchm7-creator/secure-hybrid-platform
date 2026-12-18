# inventory service: its own static config in KV v2, read-only.
path "secret/data/inventory/*" {
  capabilities = ["read"]
}
