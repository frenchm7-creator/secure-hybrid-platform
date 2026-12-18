# Humans in "k8s-developers": read app config, never production DB creds.
path "secret/data/inventory/*" {
  capabilities = ["read", "list"]
}

path "secret/metadata/*" {
  capabilities = ["list"]
}
