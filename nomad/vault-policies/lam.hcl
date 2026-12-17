# Vault policy for LDAP Account Manager (LAM)
# Allows reading cluster config for AD connection details

path "secret/data/config/cluster" {
  capabilities = ["read"]
}

path "secret/data/config/nomad-nodes" {
  capabilities = ["read"]
}

# LAM's own master configuration password (guards the configuration editor)
path "secret/data/lam" {
  capabilities = ["read"]
}

# The lam-admin bind DN: the AD account the server profile offers at login.
path "secret/data/samba-ad/service-accounts" {
  capabilities = ["read"]
}
