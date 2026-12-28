# Vault policy for the SSP (LTB Self-Service-Password) job.
#
# Least privilege: SSP reads ONLY its own dedicated bind-account secret
# (read-only LDAP bind password + token keyphrase). It issues no PKI certs
# and reads no cluster/AD secrets — the bind account only searches for the
# user entry; the password change itself binds as the user.

path "secret/data/ssp/service-account" {
  capabilities = ["read"]
}

path "secret/metadata/ssp/service-account" {
  capabilities = ["read", "list"]
}
