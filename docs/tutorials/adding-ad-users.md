# Adding Active Directory Users

Users can be added to the Samba AD domain via two methods: the SAMADCON web console or the `samba-tool` CLI.

## Method 1: SAMADCON console

SAMADCON is a web console for managing Samba AD — users, groups, and group policy. Unlike a shared-bind tool, each administrator signs in with their own AD credentials, so every change is attributed to the person who made it.

### Accessing SAMADCON

Via DNS:
```
https://samadcon.<dns-suffix>
```

Protected by Authentik forward auth (admin group required).

### SAMADCON Login

There is no shared bind account. Sign in with your own AD administrator account — a member of Domain Admins, or an account delegated the rights you need:

- **Domain**: your AD realm (e.g. `MYLAB.LAN`)
- **Username / Password**: your own AD admin credentials

SAMADCON obtains a Kerberos ticket for that session and acts as you; the ticket lives in memory for the session only.

### Creating a User

1. Open the **Users** view
2. Choose **Create user**
3. Fill in:
   - **First name**, **Last name**
   - **Username** (sAMAccountName)
   - **Password** (must meet domain complexity policy)
   - **Email** (optional)
4. Click **Save**

### Creating a Group

1. Navigate to **Groups** tab
2. Click **Create group**
3. Enter group name
4. Add members
5. Click **Save**

## Method 2: samba-tool CLI

Connect to the Samba AD container and use `samba-tool` directly.

### Accessing the Samba Container

```bash
# SSH to nomad01, find the container
ssh labadmin@nomad01

# Find the DC01 container
CONTAINER=$(docker ps --format '{{.ID}} {{.Names}}' | grep 'samba-ad' | head -1 | awk '{print $1}')

# Open a shell
docker exec -it $CONTAINER /bin/bash
```

### Creating a User

```bash
# Basic user
samba-tool user create john.doe 'SecurePassword123!'

# With full details
samba-tool user create jane.doe 'SecurePassword123!' \
  --given-name="Jane" \
  --surname="Doe" \
  --mail-address="jane.doe@mylab.lan" \
  --telephone-number="555-1234"

# Set password to never expire
samba-tool user setexpiry jane.doe --noexpiry
```

### Creating a Group and Adding Members

```bash
# Create group
samba-tool group add "IT Admins"

# Add user to group
samba-tool group addmembers "IT Admins" jane.doe

# Verify membership
samba-tool group listmembers "IT Admins"
```

### Resetting a Password

```bash
samba-tool user setpassword john.doe --newpassword='NewSecurePassword456!'
```

### Disabling/Enabling Users

```bash
# Disable
samba-tool user disable john.doe

# Enable
samba-tool user enable john.doe
```

### Listing Users

```bash
# List all users
samba-tool user list

# Show details for a user
samba-tool user show john.doe
```

## User Organization

### Organizational Units (OUs)

The following OUs are created automatically during Samba AD deployment:

| OU | Purpose |
|----|---------|
| `CN=Users` | Default user container (service accounts) |
| `OU=Workstations` | Computer accounts for domain-joined workstations |
| `OU=Service Accounts` | Dedicated service accounts |

To create a custom OU for lab users:

```bash
# Via samba-tool
samba-tool ou create "OU=Lab Users,DC=mylab,DC=lan"

# Move a user to the OU
samba-tool user move john.doe "OU=Lab Users,DC=mylab,DC=lan"
```

### Service Accounts

The following service accounts are created automatically:

| Account | Purpose | Credentials location |
|---------|---------|---------------------|
| `domain-join-svc` | Domain join operations for NAS/workstations | `secret/samba-ad/service-accounts` |
| `authentik-sync` | Read-only LDAP bind for Authentik user sync | `secret/samba-ad/service-accounts` |
| `kasm-bind` | Read-only LDAP bind for Kasm Workspaces | `secret/samba-ad/service-accounts` |

Do not delete these accounts. They are managed by Terraform.

## Authentik Sync

If Authentik AD sync is configured (`authentik_ad_sync: true` in `bootstrap.yml`), users created in Samba AD are automatically synced to Authentik within the configured interval (default: 5 minutes).

To trigger an immediate sync:

1. Log in to Authentik admin (`https://auth.<dns-suffix>`)
2. Navigate to **Directory** > **Federation and Social login**
3. Find **Samba AD** source
4. Click **Run sync**

Or via the Authentik API:
```bash
API="https://auth.<dns-suffix>/api/v3"
TOKEN=$(vault kv get -field=api_token secret/authentik)

# Get source slug
curl -sk -H "Authorization: Bearer $TOKEN" "$API/sources/ldap/" | jq '.results[].slug'

# Trigger sync
curl -sk -H "Authorization: Bearer $TOKEN" \
  -X POST "$API/sources/ldap/samba-ad/sync/"
```

## Domain Password Policy

The default Samba AD password policy requires:
- Minimum 7 characters
- Complexity enabled (uppercase, lowercase, digit or symbol)
- No account lockout by default

To view or change the policy:

```bash
# View policy
samba-tool domain passwordsettings show

# Change minimum length
samba-tool domain passwordsettings set --min-pwd-length=12

# Enable account lockout after 5 failed attempts
samba-tool domain passwordsettings set \
  --account-lockout-threshold=5 \
  --account-lockout-duration=30 \
  --reset-account-lockout-after=5
```
