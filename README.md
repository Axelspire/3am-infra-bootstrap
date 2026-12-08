# 3am-infra-bootstrap

Creates the **trust anchor** between a customer's AWS account and
AxelSpire's deployment pipeline. Applied exactly once per customer
account, before any other 3AM stack can run.

The recommended path is the **CloudShell setup script**: one `curl`,
one `apply`, one JSON file to send to AxelSpire. The scripts in
[`_scripts/`](_scripts/) are the single source of truth for every
resource this bootstrap creates and are the canonical reference for the
[security review](docs/REVIEWING.md).

- [Run the setup (CloudShell)](#run-the-setup-cloudshell)
- [The output JSON](#the-output-json)
- [Troubleshooting](#troubleshooting)
- [Hand-off to AxelSpire](#hand-off-to-axelspire)
- [Verify the apply](#verify-the-apply)
- [Reference](#reference) — what it creates, where it fits, security model
- [Appendix A — Manual AWS CLI walkthrough (reference only)](#appendix-a--manual-aws-cli-walkthrough-reference-only)
- [Appendix C — AxelSpire CI role (informational)](#appendix-c--axelspire-ci-role-informational)
- [Appendix D — AxelSpire CI CMK (informational)](#appendix-d--axelspire-ci-cmk-informational)
- [Appendix E — GitHubActions-CiMaster (informational)](#appendix-e--githubactions-cimaster-informational)

---

## Run the setup (CloudShell)

### Where to run (required)

| Script | AWS account for CloudShell / SSO | Not here |
|---|---|---|
| **`customer-org-setup.sh`** | Customer's **Org management** account (Organizations / IDC home). The script then assumes `OrganizationAccountAccessRole` into the 3AM child for Phase 5. | AxelSpire CI `033113129683`, or the workload child alone |
| **`single-account-setup.sh`** | The **same** customer account that is the 3AM workload (org root = workload). | AxelSpire CI `033113129683` |

`outputs` / `outputs-json` use the same account rule. Running org-setup in the CI account returns empty JSON (no Phase 5 there).

Two variants of the same script, depending on account topology. Both
are idempotent (`list → create-if-missing` for every resource),
both embed their policy bodies as heredocs (single-file `curl` deploy),
and both expose the same `apply` / `preflight` / `outputs` /
`outputs-json` sub-commands.

| Variant | Script | When to use |
|---|---|---|
| **Multi-account** | [`_scripts/customer-org-setup.sh`](_scripts/customer-org-setup.sh) | Default. Creates a dedicated 3AM workload AWS account inside a `3AM` OU under the Org root. Attaches `3am-root-user-deny` to the OU and a **per-customer** `3am-region-deny-<customer-id>` SCP to the workload account. Recommended pattern — keeps the 3AM workload separate from the Org-management account. **Run from Org management.** |
| **Single-account** | [`_scripts/single-account-setup.sh`](_scripts/single-account-setup.sh) | The 3AM workload runs in the same AWS account as the Org root (small customers, POCs, freshly-signed-up AWS account used as-is). Skips account / OU creation; assignments target the current caller account. Attaches per-customer region deny + `3am-root-user-deny` to root (no-op for the management account but inherited by any future child accounts). Opt out with `--skip-scps`. **Run in that account.** |

Both create the same downstream Identity Center surface:

- `3am-region-deny-<customer-id>` (per-customer region allow-list) and shared `3am-root-user-deny` SCPs.
- `PlatformAdmin` (8h) and `BreakGlass` (1h) permission sets.
- `3AM-Platform-Admins` and `3AM-BreakGlass` groups, members, and the
  account assignments that bind them to the workload account.

**All identities created by these scripts are customer-owned.** The
`--platform-admin-user`, `--breakglass-user`, the `3AM-Platform-Admins`
and `3AM-BreakGlass` groups, and the `PlatformAdmin` / `BreakGlass`
permission sets all live in the customer's Identity Center directory
and grant access only to the customer's own account. AxelSpire never
appears as a user in the customer's directory; its only foothold is
the separate `ThreeAM-Deployment` IAM role provisioned later by this
module — see [Security model](#security-model) and
[`docs/REVIEWING.md`](docs/REVIEWING.md).

> **AxelSpire-side prerequisite.** The `ThreeAM-Deployment` trust
> policy created in Phase 5 names the AxelSpire CI role
> `arn:aws:iam::033113129683:role/GitHubActions-CustomerDeploy` as
> its principal. IAM validates that this role exists at
> `CreateRole` time and rejects the trust policy with
> `MalformedPolicyDocument: Invalid principal in policy` if it does
> not. **AxelSpire must provision and update
> `GitHubActions-CustomerDeploy` by hand in account `033113129683`
> before any customer bootstrap can run.** This is a one-time
> AxelSpire-side setup, not per-customer; `customer-org-setup.sh`,
> `single-account-setup.sh`, and Terraform do not create or modify it.
> The exact setup, Phase 1 environment-scoped OIDC trust policy, and
> verification steps AxelSpire follows are in
> [Appendix C](#appendix-c--axelspire-ci-role-informational) and
> [`3am-deployments/docs/OIDC-IAM-ISOLATION.md`](https://github.com/Axelspire/3am-deployments/blob/main/docs/OIDC-IAM-ISOLATION.md)
> so customers can audit what trusts what. Override the role name with
> `--axelspire-ci-role-name` if AxelSpire has renamed it; override
> the account with `--axelspire-ci-account-id` for non-production
> AxelSpire environments. See
> [Troubleshooting → Invalid principal in policy](#troubleshooting).

> **Prerequisite — AxelSpire CI CMK.** Phase 5 encrypts the customer's
> Terraform state bucket and DynamoDB lock table with the AxelSpire-owned
> per-customer CI CMK (this is the kill-switch the platform relies on:
> when AxelSpire disables the CMK at license end, state and locks become
> unreadable). The CMK is a multi-region key (MRK) with primary in
> `eu-west-1` and a replica in every customer deployment region; both
> carry the alias `alias/3am-ci/<customer-id>` in account `033113129683`.
> Pass `--axelspire-artifact-kms-key-arn <key-id-arn>` pointing at the
> **same-region replica's key-ID ARN** (alias ARNs are rejected — IAM
> `Resource` matching does not authorize via aliases, and DynamoDB
> SSE-KMS requires a same-region key). Obtain the value by running
> `terragrunt output kms_key_arn` on the `customer-ci-key-replica` leaf
> for this customer/region. See
> [Appendix D](#appendix-d--axelspire-ci-cmk-informational) for the
> CMK topology and key-policy AxelSpire ships, and
> [Troubleshooting → Invalid arn (DynamoDB CreateTable)](#troubleshooting)
> for the corresponding error if the CMK is missing.

```sh
# Multi-account (creates a new child account in a 3AM OU).
# Default --account-name is 3AM-<customer-id> (never the shared
# "3AM Production" label). To link an EXISTING child account, pass
# --aws-account-id <12-digit>; the script prompts when that flag is
# omitted on an interactive TTY.
curl -fsSLO https://raw.githubusercontent.com/Axelspire/3am-infra-bootstrap/main/_scripts/customer-org-setup.sh
chmod +x customer-org-setup.sh
./customer-org-setup.sh apply \
  --customer-name "Acme Corp" \
  --account-email aws-3am@acme.example.com \
  --platform-admin-user alice@acme.example.com \
  --breakglass-user bob@acme.example.com \
  --deployment-region "eu-west-1" \
  --allowed-regions "eu-west-1,us-east-1"
# Prefer pinning the workload id for outputs (avoids name collisions):
./customer-org-setup.sh outputs-json --aws-account-id <workload-12-digit> > org-setup.json

# Single-account (use the current account as the 3AM workload)
# --customer-name and --platform-admin-user are auto-derived from
# the IAM account alias and Organization.MasterAccountEmail; only
# --breakglass-user is mandatory (must be a deliberate identity).
# Confirm the caller account with --aws-account-id (or type it when prompted).
curl -fsSLO https://raw.githubusercontent.com/Axelspire/3am-infra-bootstrap/main/_scripts/single-account-setup.sh
chmod +x single-account-setup.sh
./single-account-setup.sh apply \
  --breakglass-user bob@acme.example.com \
  --aws-account-id <caller-12-digit> \
  --deployment-region "eu-west-1" \
  --allowed-regions "eu-west-1,us-east-1"
./single-account-setup.sh outputs-json > org-setup.json
```

On every run (before `apply`, `preflight`, or `outputs`), the script checks
`main` on GitHub for a newer `BOOTSTRAP_VERSION`. When one exists it downloads
the update, replaces the local copy (or `$HOME/<script-name>` when invoked via
`curl … | bash`), and re-runs with the same arguments — no manual re-download.
Use `--skip-self-update` or `SKIP_SELF_UPDATE=1` to disable. Override the
source with `BOOTSTRAP_GIT_REF` (default `main`).

`--deployment-region` is the **single primary workload region** (state
bucket, lock table, customer CMK, external-ID secret). Always pass it
on Pass A. Without the flag the script defaults to CloudShell /
`AWS_REGION` and prints a warning — it does **not** deploy into every
`--allowed-regions` entry.

`--allowed-regions` (CSV, default `eu-west-1,us-east-1`) is the
parameter for **this customer's** `3am-region-deny-<customer-id>` SCP
only (allow-list, not a deploy matrix). Pass A never creates or updates
the legacy shared Org-wide name `3am-region-deny` — rewriting that body
used to change the allow-list for every account under the shared `3AM`
OU. Anything not in the list is denied for non-global services; IAM,
Organizations, Route 53, CloudFront, WAF, STS, KMS, S3 account-level
reads, Health, Tag and Global Accelerator are always exempt because
they're global or control-plane services. Include at minimum your
primary workload region and `us-east-1` (CloudFront, ACM-for-CloudFront
and several global services have hidden `us-east-1` API hops).

Re-running either script with a different `--allowed-regions` value
calls `organizations:UpdatePolicy` on **that customer's** region-deny
SCP only. Other customers' policies are untouched. If a legacy shared
`3am-region-deny` is still attached higher in the tree, overlapping
Deny SCPs apply (effective allow-list is the intersection) — detach the
legacy policy once every workload account has its own
`3am-region-deny-<customer-id>`.

For accounts onboarded before `0.2.41` (notably `3am-demo`), use
[`_scripts/migrate-region-deny-scp.sh`](_scripts/migrate-region-deny-scp.sh)
from Org management: `attach` the per-customer SCP first, `status` until
the fleet checklist is green, then Dan-gated `detach-legacy` /
`delete-legacy` for `p-0n0msfyr`. See
[3am-deployments OPS-LEGACY-REGION-SCP-CUTOVER](https://github.com/Axelspire/3am-deployments/blob/main/docs/OPS-LEGACY-REGION-SCP-CUTOVER.md).

Logs are written to `$HOME/3am-{org,single-account}-setup-<utc>.log`.
`outputs-json` re-resolves every value from AWS by name, so it always
reflects the live state and is safe to re-run from a fresh session —
see [The output JSON](#the-output-json) for the schema and
`jq`-friendly spot-checks.

---

## The output JSON

Each `apply` writes a single hand-off file to CloudShell's persistent
home so it survives session restarts:

| Script | Output file |
|---|---|
| `customer-org-setup.sh` (multi-account) | `$HOME/3am-org-setup-outputs.json` |
| `single-account-setup.sh` (single-account) | `$HOME/3am-single-account-setup-outputs.json` |

Both files share the same schema: a top-level identity envelope plus
two nested objects — `phase0` (Identity Center / SCPs) and `phase5`
(bootstrap: deployment role, customer CMK, state backend, SSM):

```json
{
  "bootstrap_version": "0.2.34",
  "bootstrap_variant": "multi-account",
  "bootstrap_script": "customer-org-setup.sh",
  "customer_name": "Acme Corp",
  "customer_id": "acme-corp",
  "mgmt_account_id": "111111111111",
  "account_id": "222222222222",
  "account_name": "3AM-acme-corp",
  "ou_id": "ou-abcd-12345678",
  "region": "eu-west-1",
  "deployment_region": "eu-west-1",
  "idc_region": "us-east-1",
  "partition": "aws",
  "phase0": {
    "identity_center_instance_arn": "arn:aws:sso:::instance/ssoins-…",
    "identity_store_id": "d-90661a8c5a",
    "region_deny_policy_id": "p-0n0msfyr",
    "root_user_deny_policy_id": "p-sjxlgst5",
    "platform_admin_user": "alice@acme.example.com",
    "breakglass_user": "bob@acme.example.com",
    "account_email": "aws-3am@acme.example.com",
    "platform_admin_permission_set_arn": "arn:aws:sso:::permissionSet/…",
    "breakglass_permission_set_arn":     "arn:aws:sso:::permissionSet/…",
    "platform_admins_group_id": "64a8f4a8-…",
    "breakglass_group_id":      "d4e89418-…",
    "platform_admin_role_arn":  "arn:aws:iam::222222222222:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_PlatformAdmin_…",
    "breakglass_role_arn":      "arn:aws:iam::222222222222:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_BreakGlass_…",
    "customer_admin_role_arns": ["…PlatformAdmin…", "…BreakGlass…"]
  },
  "phase5": {
    "deployment_role_name":  "ThreeAM-Deployment",
    "deployment_role_arn":   "arn:aws:iam::222222222222:role/ThreeAM-Deployment",
    "customer_cmk_alias":    "alias/3am-customer-cmk",
    "customer_cmk_key_id":   "abcd1234-…",
    "customer_cmk_arn":      "arn:aws:kms:eu-west-1:222222222222:key/abcd1234-…",
    "external_id_secret_name": "/3am/license/external-id",
    "external_id_secret_arn":  "arn:aws:secretsmanager:eu-west-1:222222222222:secret:/3am/license/external-id-…",
    "state_bucket_name":       "3am-state-222222222222-eu-west-1",
    "state_lock_table_name":   "3am-state-lock",
    "axelspire_ci_account_id": "033113129683",
    "axelspire_ci_region":     "eu-west-1",
    "axelspire_ci_role_name":  "GitHubActions-CustomerDeploy",
    "axelspire_artifact_kms_key_arn":   "arn:aws:kms:eu-west-1:033113129683:key/11111111-2222-3333-4444-555555555555",
    "axelspire_artifact_s3_bucket_arn": "arn:aws:s3:::3am-ci-artifacts-033113129683"
  }
}
```

`region` echoes `deployment_region` (where the state bucket, lock
table, customer CMK and external-ID secret live); `idc_region` is the
Identity Center home region the script's `AWS_REGION` was pointing at
when Phase 0 ran. The two are equal for single-region orgs and may
differ when `--deployment-region` was passed.

The **external-ID secret value** is deliberately *not* in this file. It
is generated inside the workload account at `apply` time and stays in
Secrets Manager under `/3am/license/external-id`. See
[Hand-off to AxelSpire](#hand-off-to-axelspire) for how to fetch and
share it.

Re-running `outputs-json` regenerates the file by re-resolving every
value from AWS by name, so it always reflects the live state and is
safe to run from a fresh CloudShell session:

```sh
./customer-org-setup.sh outputs-json > "$HOME/3am-org-setup-outputs.json"
```

For the multi-account script, `outputs-json` transparently
`sts:AssumeRole`s into the workload account using
`OrganizationAccountAccessRole` to re-resolve the `phase5.*` values. If
that assume fails (e.g. the role was deleted) the `phase5` block is
emitted with empty strings rather than aborting.

### Spot-checks before sending the JSON

```sh
OUTPUTS=$HOME/3am-org-setup-outputs.json

# Both AWSReservedSSO role ARNs resolved (not pending)?
jq '.phase0.customer_admin_role_arns | length' "$OUTPUTS"
# → 2

# Region-deny SCP body matches what you passed in --allowed-regions?
aws organizations describe-policy \
  --policy-id "$(jq -r .phase0.region_deny_policy_id "$OUTPUTS")" \
  --query 'Policy.Content' --output text | python3 -m json.tool | head -20

# Phase 5 fully applied?
jq '.phase5 | {deployment_role_arn, customer_cmk_arn, state_bucket_name, external_id_secret_arn}' "$OUTPUTS"
```

If any `phase5.*` value is empty, re-run `apply` — every step is
idempotent.

---

## Troubleshooting

**`outputs-json` is empty / `phase5.*` missing**

You are almost certainly in the **wrong AWS account**.
`customer-org-setup.sh` must run in the customer's **Org management**
account (not AxelSpire CI `033113129683`, and not the 3AM workload child
alone). Check with:

```sh
aws sts get-caller-identity --query Account --output text
```

See **Where to run** under [Run the setup (CloudShell)](#run-the-setup-cloudshell)
and `docs/BOOTSTRAP-OPS.md` §3.1.

**`IAM Identity Center is not enabled in this region. Enable it in the console (one-time, Org-mgmt account) and re-run.`**

AWS Identity Center has no public API for the initial activation; it
must be enabled once per Organization through the AWS console. Both
setup scripts surface this as a preflight failure rather than try to
proceed without it.

To resolve:

1. Sign in to the **Org-management account** (the same account the
   script is running in) with credentials that have
   `AdministratorAccess`.
2. Pick the home region for Identity Center — typically the same
   region you intend to operate the 3AM workload in (e.g.
   `eu-west-1`). The home region is **permanent**; choose deliberately.
   If you need IDC in one region but the 3AM workload (state bucket,
   lock table, customer CMK) in another, pass
   `--deployment-region <workload-region>` to the script. `AWS_REGION`
   selects the IDC region; `--deployment-region` selects the workload
   region. Both must appear in `--allowed-regions`.
3. Console → **IAM Identity Center** → **Enable**. Wait until the
   landing page shows the instance ARN and identity store ID (usually
   under a minute).
4. Point the script at the home region. Two equivalent options:

   ```sh
   # (a) one-off: set AWS_REGION just for this invocation
   AWS_REGION=eu-west-1 ./single-account-setup.sh apply \
     --breakglass-user bob@acme.example.com

   # (b) persistent for the rest of the CloudShell session
   export AWS_REGION=eu-west-1
   ./single-account-setup.sh apply --breakglass-user bob@acme.example.com
   ```

   Replace `eu-west-1` with whichever home region you picked. The
   `AWS_REGION=… ./script.sh …` prefix form is the quickest fix when
   the failure message is still on screen — copy-paste the exact
   command the script printed.
5. The scripts are idempotent — any work completed before the failure
   is detected and reused on the next run.

> **The "Global" indicator in the AWS console does not apply to
> CloudShell.** Pages like Organizations, IAM, and the AWS Accounts
> list show "Global" in the top-right region selector, but CloudShell
> sessions launched from those pages still run in a specific region
> (whichever region was last selected, or your default — often
> `us-east-1`). The scripts query Identity Center with
> `aws sso-admin list-instances`, which is region-scoped: if you
> enabled Identity Center in `eu-west-1` but CloudShell is in
> `us-east-1`, the script will still report it as "not enabled".
>
> Both scripts log their effective region at the start of preflight
> (`preflight: effective region = …`) and include it in the failure
> message, so the mismatch is obvious. To re-run in a different
> region, prefix with `AWS_REGION=<region>` — the failure message
> spells out the exact command.

**`An error occurred (MalformedPolicyDocument) when calling the CreateRole operation: Invalid principal in policy: "AWS":"arn:aws:iam::033113129683:role/GitHubActions-CustomerDeploy"`**

Phase 5 step 3/6 (`ThreeAM-Deployment role`) writes a trust policy
whose principal is the AxelSpire CI role ARN. AWS IAM resolves that
ARN to the role's internal unique-id at save time and rejects the
trust policy as malformed if no such role exists in the principal's
account.

This means **the AxelSpire CI role does not exist in account
`033113129683`** (or whichever account / role name has been passed
via `--axelspire-ci-account-id` / `--axelspire-ci-role-name`). It is
an AxelSpire-side prerequisite, not a customer-side fix.

To resolve:

1. Confirm with AxelSpire that `GitHubActions-CustomerDeploy` is
   provisioned in account `033113129683`. From any session with
   read access to that account:

   ```sh
   aws iam get-role --role-name GitHubActions-CustomerDeploy \
     --query 'Role.Arn' --output text
   ```

   An empty result or `NoSuchEntity` means the role is missing.
2. Once AxelSpire has created the role (see
   [Appendix C](#appendix-c--axelspire-ci-role-informational) for
   the exact console walkthrough AxelSpire follows), re-run the
   script. Phase 0 work and any Phase 5 work completed before the
   failure is idempotently reused; the apply resumes at Phase 5
   step 3/6.
3. If you have been pointed at a non-production AxelSpire
   environment (different account ID or a renamed CI role), pass
   `--axelspire-ci-account-id <id>` and `--axelspire-ci-role-name
   <name>` on the next run. The values are also propagated into
   `phase5.axelspire_ci_account_id` / `phase5.axelspire_ci_role_name`
   in the output JSON, so the hand-off to AxelSpire stays
   self-describing.

**`An error occurred (ValidationException) when calling the CreateTable operation: KMS validation error: …NotFoundException: …`**

The script attempted to encrypt the DynamoDB lock table with the
customer CMK and DynamoDB could not validate the key. Almost always
one of:

- the customer CMK (`alias/3am-customer-cmk`) was deleted or disabled
  between phase 5 step 1 (CMK creation) and step 5 (lock table
  creation) — re-run `apply` to recreate, or
- the script is being run against a partially-cleaned account where
  the alias points at a `PendingDeletion` key — cancel the deletion
  or rotate to a fresh key id, or
- `AWS_REGION` was pivoted away from `DEPLOYMENT_REGION` between
  steps (only possible with local script edits).

To resolve, verify the customer CMK is enabled with
`aws kms describe-key --key-id alias/3am-customer-cmk --region
<deployment-region>` and re-run
the same `apply`. Phase 0 and any Phase 5 work completed before the
failure (IAM role, customer CMK, external-ID secret, state bucket
creation) is idempotently reused.

---

## Hand-off to AxelSpire

The setup script writes a single hand-off file to CloudShell's
persistent home — `$HOME/3am-org-setup-outputs.json` (multi-account)
or `$HOME/3am-single-account-setup-outputs.json` (single-account).
Send that file to AxelSpire over the agreed secure channel. It
contains every ARN/ID that AxelSpire's `customer-onboard` workflow
needs (see [The output JSON](#the-output-json) for the schema).

The **external-ID secret value** is intentionally not in the JSON
(only its ARN, under `phase5.external_id_secret_arn`). It must be
shared separately. To read it:

```sh
# Single-account: read directly from the current account.
aws secretsmanager get-secret-value \
  --secret-id /3am/license/external-id \
  --query SecretString --output text

# Multi-account: assume into the workload account first.
OUTPUTS=$HOME/3am-org-setup-outputs.json
ACCOUNT_ID=$(jq -r .account_id "$OUTPUTS")
PARTITION=$(jq  -r .partition  "$OUTPUTS")
eval "$(aws sts assume-role \
         --role-arn "arn:${PARTITION}:iam::${ACCOUNT_ID}:role/OrganizationAccountAccessRole" \
         --role-session-name read-external-id \
         --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' \
         --output text \
       | awk '{print "export AWS_ACCESS_KEY_ID="$1"; export AWS_SECRET_ACCESS_KEY="$2"; export AWS_SESSION_TOKEN="$3}')"
aws secretsmanager get-secret-value \
  --secret-id /3am/license/external-id \
  --query SecretString --output text
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
```

The customer owns and rotates this secret at any time; the setup
script reuses it on re-run rather than regenerating it. See
[`docs/REVIEWING.md`](docs/REVIEWING.md) § "Hand-off" for the channel
specifics.

If Phase 5 rewrites `ThreeAM-Deployment` trust (`sts:ExternalId`),
AxelSpire must remirror CI Secrets Manager
`/3am/license/external-id/<customer_id>` (`ops-mirror-external-id`) —
see [`docs/BOOTSTRAP-OPS.md`](docs/BOOTSTRAP-OPS.md) §9.2.

---

## Verify the apply

These commands run *inside the workload account*. For the
multi-account script, assume `OrganizationAccountAccessRole` first
using the same snippet as the external-ID read above.

```sh
aws iam get-role --role-name ThreeAM-Deployment --query Role.Arn
aws kms describe-key --key-id alias/3am-customer-cmk --query KeyMetadata.Arn
aws s3api head-bucket --bucket "3am-state-$(aws sts get-caller-identity --query Account --output text)-${AWS_REGION:-eu-west-1}"
aws dynamodb describe-table --table-name 3am-state-lock --query Table.TableStatus
aws ssm get-parameters-by-path --path /3am --recursive --query 'Parameters[].Name'
```

All five commands should succeed and the SSM list should contain at
least nine `/3am/...` entries (including the two `/3am/axelspire/*`
paths).

A quick equivalence check directly from the hand-off JSON, without
assuming into the workload account:

```sh
OUTPUTS=$HOME/3am-org-setup-outputs.json
jq -e '
  .phase5
  | (.deployment_role_arn        // "") != ""
  and (.customer_cmk_arn          // "") != ""
  and (.state_bucket_name         // "") != ""
  and (.external_id_secret_arn    // "") != ""
' "$OUTPUTS" >/dev/null \
  && echo "OK: every phase5 ARN is populated" \
  || echo "phase5 incomplete — re-run apply"
```

---

## Reference

### Who runs it

Two patterns are supported. Both result in the same end state — the
customer owns every resource and can revoke AxelSpire's access without
involving AxelSpire.

| Pattern | Who runs it | When it is appropriate |
|---|---|---|
| **Customer-applied** | The customer's platform team, with their own admin credentials, into an account in the customer's AWS Organization. | Default. The customer's security policy requires that no third party perform the initial setup. Use `customer-org-setup.sh` (multi-account) or `single-account-setup.sh`. |
| **AxelSpire-provisioned** | AxelSpire, into a newly-created AWS account inside the AxelSpire AWS Organization. After bootstrap, the account is invited into the customer's Organization and ownership is transferred. | Optional "managed onboarding" — customer does not have to drive the account-vending process. |

In both patterns the apply runs **inside the target customer account**.
The AxelSpire CI account is a `Principal` in the role's trust policy,
not a runner of this script.

### What it creates

| Resource | Name | Owned by | Purpose |
|---|---|---|---|
| KMS key | `alias/3am-customer-cmk` | Customer | Encryption-at-rest for customer-owned downstream 3AM resources (audit bucket, SSM SecureStrings, application data). |
| IAM role | `ThreeAM-Deployment` | Customer | Cross-account assume target for AxelSpire CI. No `iam:*`, no `organizations:*`, no broad `s3:*` or `ec2:*`. |
| IAM role policies | `ThreeAM-Deployment-Permissions{,-Ec2,-Extra}` | Customer | Narrow allow-list scoped by ARN prefix `3am-*` and resource tag `Service=3am`. |
| Secrets Manager secret | `/3am/license/external-id` | Customer | 32-byte hex external ID used in the deployment role trust policy. |
| S3 bucket | `3am-state-<account>-<region>` | Customer | Terraform state for every 3AM stack. Versioned, TLS-only, **SSE-KMS using the AxelSpire CI CMK** (kill-switch). |
| DynamoDB table | `3am-state-lock` | Customer | Terraform state locking. PITR enabled, **SSE-KMS using the customer CMK** (the table holds only lock IDs and digests; state contents stay in S3 under the CI CMK). |
| SSM parameters | `/3am/{kms,state,iam,bootstrap,axelspire}/...` | Customer | Runtime discovery of the above by downstream stacks. |
| _(reference only)_ KMS key | `alias/3am-ci/<customer-id>` | **AxelSpire CI** | Encrypts customer state + Lambda artifacts. Disabled by AxelSpire at license end to render state and code unreadable without touching customer-owned resources. |
| _(reference only)_ S3 bucket | `3am-ci-artifacts-<ci-account>` | **AxelSpire CI** | Shared bucket (single-region, in the CI primary region) holding encrypted Lambda code zips for all enrolled customers. |

### How it fits the wider 3AM platform

```
Phase 0  3am-infra-bootstrap          <- this module
            creates: role, CMK, state bucket, lock table

Phase 1  3am-customer-onboarding      (applied by 3am-deployments)
            creates: audit bucket, /3am/audit/*, /3am/onboarding/*,
                     /3am/license/* parameters

Phase 2  3am-infra, 3am-core, 3am-ocsp, 3am-datasink
            (applied by 3am-deployments, gated by license/approval tier)
```

See [`3AM_PROJECTS_OVERVIEW.md`](../3AM_PROJECTS_OVERVIEW.md) for the full
dependency map.

### Security model

- Every resource is owned by the customer account. Revocation requires no
  AxelSpire involvement: delete the trust statement on `ThreeAM-Deployment`
  or detach its permission policies, and AxelSpire is locked out within
  minutes.
- The `ThreeAM-Deployment` role is scoped by ARN patterns matching `3am-*`
  and resources tagged `Service=3am`. No `iam:*`, no `organizations:*`, no
  broad `s3:*` or `ec2:*`.
- Trust is conditioned on `sts:RoleSessionName` starting with `3am-` /
  `tg-`, an optional customer-controlled `sts:ExternalId`, and an optional
  `aws:RequestTag/LicenseValid=true` session tag.
- The CMK key policy grants AxelSpire only data-plane operations
  (`Encrypt`, `Decrypt`, `GenerateDataKey`, `DescribeKey`). Key management
  (rotate, disable, modify policy) stays with the customer.

A security reviewer should be able to read this README and
[`docs/REVIEWING.md`](docs/REVIEWING.md) in about 30 minutes and produce an
informed approval decision. The policy JSON embedded in
[`_scripts/customer-org-setup.sh`](_scripts/customer-org-setup.sh) and
[`_scripts/single-account-setup.sh`](_scripts/single-account-setup.sh)
is the canonical source for every permission granted.

### Versioning

Semantic versioning. Major bumps for breaking changes to inputs/outputs;
minor for additive changes; patch for documentation and bug fixes.

---

## Appendix A — Manual AWS CLI walkthrough (reference only)

Step-by-step `aws` CLI v2 reproduction of the OpenTofu module. The
setup script in [`_scripts/`](_scripts/) executes these exact API
calls internally, so most readers will never need this. Use it to:

- Audit what the script does without reading the bash source.
- Recover individual resources manually if a partial failure cannot
  be remediated by re-running the script.
- Adopt the resulting resources into a different IaC tool via `import`
  operations.

The resulting resources are identical to Appendix A — same names,
same policies, same tags — so a subsequent `tofu import` is possible
if the customer later adopts OpenTofu.

This walkthrough assumes the workload account, region, and the
AxelSpire-supplied hand-off values are already set in environment
variables (`ACCOUNT_ID`, `AWS_REGION`, `PARTITION`, `CUSTOMER_ID`,
`AXELSPIRE_CI_ACCOUNT_ID`, `AXELSPIRE_CI_ROLE_NAME`,
`CUSTOMER_ADMIN_ROLE_ARNS`, `AXELSPIRE_ARTIFACT_KMS_KEY_ARN`,
`AXELSPIRE_ARTIFACT_S3_BUCKET_ARN`, `EXTERNAL_ID_SECRET_ARN`); the
setup script derives all of these automatically.

> Run the steps in order. Each step is idempotent within itself but
> assumes the previous step has succeeded. Re-running a step that
> already created its resource will fail with `EntityAlreadyExists` /
> `BucketAlreadyOwnedByYou` — that is expected and safe; skip to the
> next step.

### B.1 — common tags

```sh
export COMMON_TAGS_JSON=$(jq -cn \
  --arg customer "$CUSTOMER_ID" \
  '[
    {Key:"Service",          Value:"3am"},
    {Key:"CustomerID",       Value:$customer},
    {Key:"ManagedBy",        Value:"3am-infra-bootstrap"},
    {Key:"BootstrapVersion", Value:"0.1.0"}
  ]')
```

### B.2 — create the deployment IAM role (trust policy only)

The KMS key policy will reference this role's ARN, so the role must exist
first. Permissions are attached in step B.5 after the KMS key and state
backend exist.

```sh
cat > /tmp/trust-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AllowAxelspireCIAssumeRole",
      "Effect": "Allow",
      "Principal": {
        "AWS": "arn:${PARTITION}:iam::${AXELSPIRE_CI_ACCOUNT_ID}:role/${AXELSPIRE_CI_ROLE_NAME}"
      },
      "Action": "sts:AssumeRole",
      "Condition": {
        "StringLike": {
          "sts:RoleSessionName": ["3am-*", "tg-*"]
        },
        "StringEquals": {
          "sts:ExternalId": "$(aws secretsmanager get-secret-value --secret-id "$EXTERNAL_ID_SECRET_ARN" --query SecretString --output text)"
        }
      }
    },
    {
      "Sid": "AllowAxelspireCITagSession",
      "Effect": "Allow",
      "Principal": {
        "AWS": "arn:${PARTITION}:iam::${AXELSPIRE_CI_ACCOUNT_ID}:role/${AXELSPIRE_CI_ROLE_NAME}"
      },
      "Action": "sts:TagSession",
      "Condition": {
        "StringEquals": {
          "aws:RequestTag/LicenseValid": "true"
        }
      }
    }
  ]
}
EOF

aws iam create-role \
  --role-name ThreeAM-Deployment \
  --description "Cross-account role assumed by AxelSpire CI to deploy 3AM resources for ${CUSTOMER_ID}." \
  --max-session-duration 3600 \
  --assume-role-policy-document file:///tmp/trust-policy.json \
  --tags "$(echo "$COMMON_TAGS_JSON" | jq -c '.')"

export DEPLOYMENT_ROLE_ARN=$(aws iam get-role \
  --role-name ThreeAM-Deployment --query Role.Arn --output text)
```

> The trust policy is split into two statements on purpose.
> `sts:RoleSessionName` and `sts:ExternalId` are not valid context keys
> for `sts:TagSession`, so a single combined statement would silently
> fail the condition check on every `TagSession` call and break the
> CI backend's session-tag handshake. Keep `sts:AssumeRole` and
> `sts:TagSession` in separate statements.
>
> If the customer's policy does **not** require the `LicenseValid`
> session tag, drop the `Condition` block from the
> `AllowAxelspireCITagSession` statement entirely. Likewise, omit the
> `sts:ExternalId` entry from the `AllowAxelspireCIAssumeRole`
> condition if no external ID is in use. Pass `--no-license-session-tag`
> or omit `--external-id-secret-name` to the setup script for the same effect.

### B.3 — create the customer-managed CMK and alias

```sh
ADMINS_JSON=$(echo "$CUSTOMER_ADMIN_ROLE_ARNS" | jq -c '.')

cat > /tmp/kms-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "EnableIAMUserPermissions",
      "Effect": "Allow",
      "Principal": {"AWS": "arn:${PARTITION}:iam::${ACCOUNT_ID}:root"},
      "Action": "kms:*",
      "Resource": "*"
    },
    {
      "Sid": "AllowCustomerAdminsKeyManagement",
      "Effect": "Allow",
      "Principal": {"AWS": ${ADMINS_JSON}},
      "Action": [
        "kms:Create*","kms:Describe*","kms:Enable*","kms:List*","kms:Put*",
        "kms:Update*","kms:Revoke*","kms:Disable*","kms:Get*","kms:Delete*",
        "kms:TagResource","kms:UntagResource",
        "kms:ScheduleKeyDeletion","kms:CancelKeyDeletion"
      ],
      "Resource": "*"
    },
    {
      "Sid": "AllowAxelspireDeploymentRoleDataPlane",
      "Effect": "Allow",
      "Principal": {"AWS": "${DEPLOYMENT_ROLE_ARN}"},
      "Action": [
        "kms:Encrypt","kms:Decrypt","kms:ReEncryptFrom","kms:ReEncryptTo",
        "kms:GenerateDataKey","kms:GenerateDataKeyWithoutPlaintext",
        "kms:DescribeKey"
      ],
      "Resource": "*"
    },
    {
      "Sid": "AllowLambdaServiceUseInThisAccount",
      "Effect": "Allow",
      "Principal": {"Service": "lambda.amazonaws.com"},
      "Action": [
        "kms:Encrypt","kms:Decrypt","kms:ReEncryptFrom","kms:ReEncryptTo",
        "kms:GenerateDataKey","kms:GenerateDataKeyWithoutPlaintext",
        "kms:DescribeKey","kms:CreateGrant"
      ],
      "Resource": "*",
      "Condition": {
        "StringEquals": {
          "kms:ViaService":     "lambda.${AWS_REGION}.amazonaws.com",
          "kms:CallerAccount":  "${ACCOUNT_ID}"
        }
      }
    },
    {
      "Sid": "AllowS3ServiceUseInThisAccount",
      "Effect": "Allow",
      "Principal": {"Service": "s3.amazonaws.com"},
      "Action": [
        "kms:Encrypt","kms:Decrypt","kms:ReEncryptFrom","kms:ReEncryptTo",
        "kms:GenerateDataKey","kms:GenerateDataKeyWithoutPlaintext",
        "kms:DescribeKey"
      ],
      "Resource": "*",
      "Condition": {
        "StringEquals": {
          "kms:ViaService":     "s3.${AWS_REGION}.amazonaws.com",
          "kms:CallerAccount":  "${ACCOUNT_ID}"
        }
      }
    }
  ]
}
EOF

export KMS_KEY_ID=$(aws kms create-key \
  --description "3AM customer-managed CMK for ${CUSTOMER_ID}" \
  --policy file:///tmp/kms-policy.json \
  --tags "$(echo "$COMMON_TAGS_JSON" | jq -c '[.[] | {TagKey:.Key, TagValue:.Value}]')" \
  --query KeyMetadata.KeyId --output text)

aws kms enable-key-rotation --key-id "$KMS_KEY_ID"

aws kms create-alias \
  --alias-name alias/3am-customer-cmk \
  --target-key-id "$KMS_KEY_ID"

export KMS_KEY_ARN=$(aws kms describe-key --key-id "$KMS_KEY_ID" \
  --query KeyMetadata.Arn --output text)
```

### B.4 — create the state backend (S3 + DynamoDB)

```sh
export STATE_BUCKET="3am-state-${ACCOUNT_ID}-${AWS_REGION}"

# Bucket (the LocationConstraint flag is required for every region except us-east-1).
if [ "$AWS_REGION" = "us-east-1" ]; then
  aws s3api create-bucket --bucket "$STATE_BUCKET"
else
  aws s3api create-bucket --bucket "$STATE_BUCKET" \
    --create-bucket-configuration LocationConstraint="$AWS_REGION"
fi

aws s3api put-bucket-tagging --bucket "$STATE_BUCKET" \
  --tagging "TagSet=$(echo "$COMMON_TAGS_JSON" | jq -c '.')"

aws s3api put-bucket-ownership-controls --bucket "$STATE_BUCKET" \
  --ownership-controls 'Rules=[{ObjectOwnership=BucketOwnerEnforced}]'

aws s3api put-public-access-block --bucket "$STATE_BUCKET" \
  --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

aws s3api put-bucket-versioning --bucket "$STATE_BUCKET" \
  --versioning-configuration Status=Enabled

aws s3api put-bucket-encryption --bucket "$STATE_BUCKET" \
  --server-side-encryption-configuration "$(jq -cn --arg arn "$AXELSPIRE_ARTIFACT_KMS_KEY_ARN" '{
    Rules:[{
      ApplyServerSideEncryptionByDefault:{SSEAlgorithm:"aws:kms",KMSMasterKeyID:$arn},
      BucketKeyEnabled:true
    }]
  }')"

aws s3api put-bucket-lifecycle-configuration --bucket "$STATE_BUCKET" \
  --lifecycle-configuration '{
    "Rules":[{
      "ID":"transition-noncurrent-to-glacier","Status":"Enabled","Filter":{},
      "NoncurrentVersionTransitions":[{"NoncurrentDays":90,"StorageClass":"GLACIER"}],
      "NoncurrentVersionExpiration":{"NoncurrentDays":365}
    }]
  }'

aws s3api put-bucket-policy --bucket "$STATE_BUCKET" --policy "$(jq -cn \
  --arg arn "arn:${PARTITION}:s3:::${STATE_BUCKET}" '{
    Version:"2012-10-17",
    Statement:[{
      Sid:"DenyInsecureTransport", Effect:"Deny", Principal:"*", Action:"s3:*",
      Resource:[$arn, ($arn+"/*")],
      Condition:{Bool:{"aws:SecureTransport":"false"}}
    }]
  }')"

# DynamoDB lock table.
aws dynamodb create-table \
  --table-name 3am-state-lock \
  --billing-mode PAY_PER_REQUEST \
  --attribute-definitions AttributeName=LockID,AttributeType=S \
  --key-schema           AttributeName=LockID,KeyType=HASH \
  --sse-specification    "Enabled=true,SSEType=KMS,KMSMasterKeyId=${KMS_KEY_ARN}" \
  --tags "$(echo "$COMMON_TAGS_JSON" | jq -c '.')"

aws dynamodb wait table-exists --table-name 3am-state-lock

aws dynamodb update-continuous-backups \
  --table-name 3am-state-lock \
  --point-in-time-recovery-specification PointInTimeRecoveryEnabled=true

export STATE_LOCK_TABLE_ARN=$(aws dynamodb describe-table \
  --table-name 3am-state-lock --query Table.TableArn --output text)
export STATE_BUCKET_ARN="arn:${PARTITION}:s3:::${STATE_BUCKET}"
```

### B.5 — attach the three inline permission policies

These mirror, statement-for-statement, the policy JSON embedded in
[`_scripts/customer-org-setup.sh`](_scripts/customer-org-setup.sh).

```sh
# ---- ThreeAM-Deployment-Permissions (trust-anchor resources) ----
cat > /tmp/perms.json <<EOF
{
  "Version":"2012-10-17",
  "Statement":[
    {
      "Sid":"LambdaOn3amFunctions","Effect":"Allow","Action":"lambda:*",
      "Resource":"arn:${PARTITION}:lambda:*:${ACCOUNT_ID}:function:3am-*"
    },
    {
      "Sid":"LambdaOn3amLayers","Effect":"Allow","Action":"lambda:*",
      "Resource":"arn:${PARTITION}:lambda:*:${ACCOUNT_ID}:layer:3am-*"
    },
    {
      "Sid":"KmsDataPlaneOnCustomerCmk","Effect":"Allow",
      "Action":["kms:Encrypt","kms:Decrypt","kms:ReEncryptFrom","kms:ReEncryptTo",
                "kms:GenerateDataKey","kms:GenerateDataKeyWithoutPlaintext","kms:DescribeKey"],
      "Resource":"${KMS_KEY_ARN}"
    },
    {
      "Sid":"KmsDataPlaneOnAxelspireArtifactCmk","Effect":"Allow",
      "Action":["kms:Encrypt","kms:Decrypt","kms:ReEncryptFrom","kms:ReEncryptTo",
                "kms:GenerateDataKey","kms:GenerateDataKeyWithoutPlaintext","kms:DescribeKey"],
      "Resource":"${AXELSPIRE_ARTIFACT_KMS_KEY_ARN}"
    },
    {
      "Sid":"S3OnStateBucket","Effect":"Allow",
      "Action":["s3:GetObject","s3:GetObjectVersion","s3:PutObject","s3:DeleteObject",
                "s3:ListBucket","s3:ListBucketVersions","s3:GetBucketVersioning",
                "s3:GetEncryptionConfiguration","s3:GetBucketLocation"],
      "Resource":["${STATE_BUCKET_ARN}","${STATE_BUCKET_ARN}/*"]
    },
    {
      "Sid":"S3ReadOnAxelspireArtifactBucket","Effect":"Allow",
      "Action":["s3:GetObject","s3:GetObjectVersion","s3:ListBucket","s3:GetBucketLocation"],
      "Resource":["${AXELSPIRE_ARTIFACT_S3_BUCKET_ARN}","${AXELSPIRE_ARTIFACT_S3_BUCKET_ARN}/*"]
    },
    {
      "Sid":"DynamoDBOnStateLockTable","Effect":"Allow",
      "Action":["dynamodb:GetItem","dynamodb:PutItem","dynamodb:DeleteItem","dynamodb:DescribeTable"],
      "Resource":"${STATE_LOCK_TABLE_ARN}"
    }
  ]
}
EOF
aws iam put-role-policy --role-name ThreeAM-Deployment \
  --policy-name ThreeAM-Deployment-Permissions \
  --policy-document file:///tmp/perms.json

# ---- ThreeAM-Deployment-Permissions-Ec2 ----
cat > /tmp/perms-ec2.json <<EOF
{
  "Version":"2012-10-17",
  "Statement":[
    {
      "Sid":"Ec2VpcRead","Effect":"Allow",
      "Action":["ec2:DescribeVpcs","ec2:DescribeSubnets","ec2:DescribeRouteTables",
                "ec2:DescribeNetworkInterfaces","ec2:DescribeSecurityGroups",
                "ec2:DescribeAvailabilityZones","ec2:DescribeRegions","ec2:DescribeAccountAttributes"],
      "Resource":"*"
    },
    {
      "Sid":"Ec2SecurityGroupWriteOnTagged","Effect":"Allow",
      "Action":["ec2:AuthorizeSecurityGroupIngress","ec2:AuthorizeSecurityGroupEgress",
                "ec2:RevokeSecurityGroupIngress","ec2:RevokeSecurityGroupEgress",
                "ec2:CreateTags","ec2:DeleteTags"],
      "Resource":"arn:${PARTITION}:ec2:*:${ACCOUNT_ID}:security-group/*",
      "Condition":{"StringEquals":{"aws:ResourceTag/Service":"3am"}}
    },
    {
      "Sid":"Ec2SecurityGroupCreate","Effect":"Allow",
      "Action":"ec2:CreateSecurityGroup","Resource":"*",
      "Condition":{"StringEquals":{"aws:RequestTag/Service":"3am"}}
    }
  ]
}
EOF
aws iam put-role-policy --role-name ThreeAM-Deployment \
  --policy-name ThreeAM-Deployment-Permissions-Ec2 \
  --policy-document file:///tmp/perms-ec2.json

# ---- ThreeAM-Deployment-Permissions-Extra (SSM / Logs / APIGW / R53 / ACM) ----
cat > /tmp/perms-extra.json <<EOF
{
  "Version":"2012-10-17",
  "Statement":[
    {
      "Sid":"SsmReadOn3amParameters","Effect":"Allow",
      "Action":["ssm:GetParameter","ssm:GetParameters","ssm:GetParametersByPath","ssm:DescribeParameters"],
      "Resource":"arn:${PARTITION}:ssm:*:${ACCOUNT_ID}:parameter/3am/*"
    },
    {
      "Sid":"SsmWriteOn3amParameters","Effect":"Allow",
      "Action":["ssm:PutParameter","ssm:DeleteParameter","ssm:DeleteParameters",
                "ssm:AddTagsToResource","ssm:RemoveTagsFromResource","ssm:LabelParameterVersion"],
      "Resource":"arn:${PARTITION}:ssm:*:${ACCOUNT_ID}:parameter/3am/*"
    },
    {
      "Sid":"LogsDescribeLogGroups","Effect":"Allow",
      "Action":["logs:DescribeLogGroups"],
      "Resource":["*"]
    },
    {
      "Sid":"LogsOn3amGroups","Effect":"Allow",
      "Action":["logs:CreateLogGroup","logs:CreateLogStream","logs:DeleteLogGroup",
                "logs:DescribeLogStreams","logs:PutLogEvents",
                "logs:PutRetentionPolicy","logs:TagResource","logs:UntagResource",
                "logs:ListTagsForResource","logs:AssociateKmsKey"],
      "Resource":[
        "arn:${PARTITION}:logs:*:${ACCOUNT_ID}:log-group:/aws/lambda/3am-*",
        "arn:${PARTITION}:logs:*:${ACCOUNT_ID}:log-group:/aws/lambda/3am-*:*",
        "arn:${PARTITION}:logs:*:${ACCOUNT_ID}:log-group:/3am/*",
        "arn:${PARTITION}:logs:*:${ACCOUNT_ID}:log-group:/3am/*:*"
      ]
    },
    {
      "Sid":"ApiGatewayOnTaggedResources","Effect":"Allow",
      "Action":["apigateway:GET","apigateway:POST","apigateway:PUT","apigateway:PATCH",
                "apigateway:DELETE","apigateway:TagResource","apigateway:UntagResource"],
      "Resource":"arn:${PARTITION}:apigateway:*::/*",
      "Condition":{"StringEquals":{"aws:ResourceTag/Service":"3am"}}
    },
    {
      "Sid":"ApiGatewayPrivateCustomDomains","Effect":"Allow",
      "Action":["apigateway:GET","apigateway:POST","apigateway:PUT","apigateway:PATCH",
                "apigateway:DELETE","apigateway:TagResource","apigateway:UntagResource",
                "apigateway:CreateAccessAssociation","apigateway:RejectAccessAssociation"],
      "Resource":["arn:${PARTITION}:apigateway:*:${ACCOUNT_ID}:/domainnames",
                  "arn:${PARTITION}:apigateway:*:${ACCOUNT_ID}:/domainnames/*",
                  "arn:${PARTITION}:apigateway:*:${ACCOUNT_ID}:/domainnameaccessassociations",
                  "arn:${PARTITION}:apigateway:*:${ACCOUNT_ID}:/domainnameaccessassociations/*"]
    },
    {
      "Sid":"Route53Read","Effect":"Allow",
      "Action":["route53:ListHostedZones","route53:GetHostedZone",
                "route53:ListResourceRecordSets","route53:GetChange"],
      "Resource":"*"
    },
    {
      "Sid":"Route53WriteOnTaggedZones","Effect":"Allow",
      "Action":["route53:ChangeResourceRecordSets","route53:ChangeTagsForResource"],
      "Resource":"arn:${PARTITION}:route53:::hostedzone/*",
      "Condition":{"StringEquals":{"aws:ResourceTag/3am-managed":"true"}}
    },
    {
      "Sid":"AcmOnTaggedCertificates","Effect":"Allow",
      "Action":["acm:DescribeCertificate","acm:GetCertificate","acm:ListTagsForCertificate",
                "acm:DeleteCertificate","acm:AddTagsToCertificate","acm:RemoveTagsFromCertificate"],
      "Resource":"*",
      "Condition":{"StringEquals":{"aws:ResourceTag/Service":"3am"}}
    },
    {
      "Sid":"AcmListAndRequest","Effect":"Allow",
      "Action":["acm:ListCertificates","acm:RequestCertificate"],
      "Resource":"*"
    }
  ]
}
EOF
aws iam put-role-policy --role-name ThreeAM-Deployment \
  --policy-name ThreeAM-Deployment-Permissions-Extra \
  --policy-document file:///tmp/perms-extra.json
```

### B.6 — publish `/3am/*` SSM parameters

```sh
TAGS_SSM=$(echo "$COMMON_TAGS_JSON" | jq -c '.')

put_param () {  # name, value, type
  aws ssm put-parameter --name "$1" --value "$2" --type "$3" --overwrite \
    >/dev/null
  aws ssm add-tags-to-resource --resource-type Parameter \
    --resource-id "$1" --tags "$TAGS_SSM" >/dev/null
}

put_param /3am/kms/customer-cmk-arn               "$KMS_KEY_ARN"                       String
put_param /3am/kms/customer-cmk-id                "$KMS_KEY_ID"                        String
put_param /3am/state/bucket-name                  "$STATE_BUCKET"                      String
put_param /3am/state/lock-table-name              "3am-state-lock"                     String
put_param /3am/iam/deployment-role-arn            "$DEPLOYMENT_ROLE_ARN"               String
put_param /3am/axelspire/artifact-kms-key-arn     "$AXELSPIRE_ARTIFACT_KMS_KEY_ARN"    String
put_param /3am/axelspire/artifact-s3-bucket-arn   "$AXELSPIRE_ARTIFACT_S3_BUCKET_ARN"  String
put_param /3am/bootstrap/version                  "0.1.0"                              String
put_param /3am/bootstrap/applied-at               "$(date -u +%Y-%m-%dT%H:%M:%SZ)"     String
```

### B.7 — build the hand-off bundle

```sh
jq -n \
  --arg customer_id        "$CUSTOMER_ID" \
  --arg region             "$AWS_REGION" \
  --arg account_id         "$ACCOUNT_ID" \
  --arg role_arn           "$DEPLOYMENT_ROLE_ARN" \
  --arg cmk_arn            "$KMS_KEY_ARN" \
  --arg state_bucket       "$STATE_BUCKET" \
  --arg state_lock_table   "3am-state-lock" \
  --arg artifact_kms       "$AXELSPIRE_ARTIFACT_KMS_KEY_ARN" \
  --arg artifact_bucket    "$AXELSPIRE_ARTIFACT_S3_BUCKET_ARN" \
  '{
    customer_id:                       $customer_id,
    region:                            $region,
    account_id:                        $account_id,
    deployment_role_arn:               $role_arn,
    customer_kms_key_arn:              $cmk_arn,
    state_bucket_name:                 $state_bucket,
    state_lock_table_name:             $state_lock_table,
    axelspire_artifact_kms_key_arn:    $artifact_kms,
    axelspire_artifact_s3_bucket_arn:  $artifact_bucket,
    bootstrap_version:                 "0.1.0"
  }' > handoff.json
```


## Appendix C — AxelSpire CI role (informational)

This appendix documents the manual AxelSpire-side setup used to
provision and update `GitHubActions-CustomerDeploy` in the AxelSpire CI
account (`033113129683`). It is **not** something customers run —
`customer-org-setup.sh` and `single-account-setup.sh` run only in
customer accounts and never create or modify `GitHubActions-CustomerDeploy`
(and no Terraform in `3am-deployments` manages it). It is published here
so customers can audit which GitHub environments and workflows are
trusted to assume their `ThreeAM-Deployment` role.

For the live OIDC isolation runbook and trust-policy generator, see
[`3am-deployments/docs/OIDC-IAM-ISOLATION.md`](https://github.com/Axelspire/3am-deployments/blob/main/docs/OIDC-IAM-ISOLATION.md)
and [`_scripts/oidc-trust-policy.sh`](https://github.com/Axelspire/3am-deployments/blob/main/_scripts/oidc-trust-policy.sh).

If `GitHubActions-CustomerDeploy` already exists, skip Steps 1–2 and
update the trust policy in Step 3 using CI-account admin / break-glass
SSO (`iam:GetRole` and `iam:UpdateAssumeRolePolicy`). To check:

```bash
aws iam get-role --role-name GitHubActions-CustomerDeploy \
  --query 'Role.Arn' --output text
```

### Step 1 — GitHub OIDC identity provider (one-time per account)

The role is federated by GitHub Actions, so the GitHub OIDC provider
must exist in the AxelSpire CI account before the role can be
created. Skip this step if the provider is already present:

```bash
aws iam list-open-id-connect-providers \
  --query "OpenIDConnectProviderList[?contains(Arn,'token.actions.githubusercontent.com')].Arn" \
  --output text
```

If empty:

1. Sign in to the AxelSpire CI account (`033113129683`) with
   `AdministratorAccess`.
2. **IAM → Identity providers → Add provider**.
3. Provider type: **OpenID Connect**.
4. Provider URL: `https://token.actions.githubusercontent.com` →
   click **Get thumbprint**.
5. Audience: `sts.amazonaws.com`.
6. **Add provider**.

### Step 2 — Create the role

1. **IAM → Roles → Create role**.
2. Trusted entity type: **Web identity**.
3. Identity provider: `token.actions.githubusercontent.com`.
4. Audience: `sts.amazonaws.com`.
5. GitHub organization: `Axelspire`.
6. GitHub repository: `3am-deployments`.
7. Leave GitHub branch empty — the Phase 1 trust policy in Step 3
   restricts assumption to named GitHub Environments
   (`customer-plan-*`, `customer-apply-*`, `customer-destroy-*`,
   `lambda-migration-approve`) and `refs/heads/main` for scheduled/ops
   workflows.
8. **Next**. Do **not** attach any managed policies — they are
   added inline in Step 4. **Next**.
9. Role name: `GitHubActions-CustomerDeploy`.
10. Description: `Assumed by Axelspire/3am-deployments workflows to chain into each customer's ThreeAM-Deployment role.`
11. Tags: `Service=3am`, `ManagedBy=console`,
    `Repo=Axelspire/3am-deployments`.
12. **Create role**.

### Step 3 — Apply the Phase 1 environment-scoped trust policy

The console-generated trust policy allows any branch of the repo and
omits `sts:TagSession`. The deploy chain in
`3am-deployments/_common/provider.tftpl` sets session tags, so
`TagSession` must be allowed, and Phase 1 OIDC isolation restricts
`token.actions.githubusercontent.com:sub` to named GitHub Environments
(plus `refs/heads/main` via `--include-main-ops` while legacy
scheduled/ops workflows still use this role).

Render the policy from `Axelspire/3am-deployments` and apply it by hand
with CI-account admin / break-glass SSO credentials (`iam:GetRole` and
`iam:UpdateAssumeRolePolicy`):

```bash
export AWS_PROFILE=axelspire-ci-admin   # account 033113129683
export AXELSPIRE_CI_ACCOUNT_ID=033113129683
ROLE=GitHubActions-CustomerDeploy

# 1. Back up current trust (rollback artifact)
aws iam get-role --role-name "$ROLE" --query 'Role.AssumeRolePolicyDocument' \
  > "customer-deploy-trust-before-$(date +%Y%m%d%H%M).json"

# 2. Render and review the Phase 1 trust policy
./_scripts/oidc-trust-policy.sh --phase 1 --ci-account-id "$AXELSPIRE_CI_ACCOUNT_ID" \
  --include-main-ops | jq '.trust_policy' > /tmp/customer-deploy-trust-phase1.json

# 3. Apply
aws iam update-assume-role-policy --role-name "$ROLE" \
  --policy-document file:///tmp/customer-deploy-trust-phase1.json

# 4. Confirm live trust policy
aws iam get-role --role-name "$ROLE" --query 'Role.AssumeRolePolicyDocument'
```

The rendered Phase 1 trust policy is:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "GitHubActionsOIDC",
      "Effect": "Allow",
      "Principal": {
        "Federated": "arn:aws:iam::033113129683:oidc-provider/token.actions.githubusercontent.com"
      },
      "Action": [
        "sts:AssumeRoleWithWebIdentity",
        "sts:TagSession"
      ],
      "Condition": {
        "StringEquals": {
          "token.actions.githubusercontent.com:aud": "sts.amazonaws.com"
        },
        "StringLike": {
          "token.actions.githubusercontent.com:sub": [
            "repo:Axelspire/3am-deployments:environment:customer-apply-*",
            "repo:Axelspire/3am-deployments:environment:customer-plan-*",
            "repo:Axelspire/3am-deployments:environment:customer-destroy-*",
            "repo:Axelspire/3am-deployments:environment:lambda-migration-approve",
            "repo:Axelspire/3am-deployments:ref:refs/heads/main"
          ]
        }
      }
    }
  ]
}
```

Or in the AWS console: open `GitHubActions-CustomerDeploy` → **Trust
relationships → Edit trust policy**, paste the JSON above, and click
**Update policy**.

**Verify trust isolation (canary only):**

```bash
# Allowed: plan runs inside environment customer-plan-<id>-<region>
gh workflow run customer-deploy.yml --ref main -f customer_id=3am-demo -f region=eu-west-1 -f action=plan
gh run watch   # plan (3am-demo, eu-west-1, canary) must pass "Configure AWS credentials"
# Allowed: scheduled/ops workflow on main (e.g. usage-report.yml --ref main)
# Denied: dispatch the same workflow from a non-main branch without an environment;
#   expect "Not authorized to perform sts:AssumeRoleWithWebIdentity".
```

**Rollback:** re-apply the backup from step 1:

```bash
aws iam update-assume-role-policy --role-name "$ROLE" \
  --policy-document file://customer-deploy-trust-before-<timestamp>.json
```

> **Fleet rings, deploy gates, and Phase 2 split (PR 5b).** In
> `3am-deployments`, every customer belongs to a `deployment.ring`
> (`canary`, `early`, or `general`): pushes to `main` touching
> `_stacks/**` or `_modules/**` fan out to `canary` only, promotion
> across rings uses `promote-ring.yml`, and `early`/`general` applies
> pass `approval-gate` (`license.deployment_mode`: `anytime`,
> `change_window`, or `external_change_mgmt`). Before onboarding the
> first paying `general` customer, AxelSpire executes PR 5b (`_scripts/oidc-trust-policy.sh --phase 2`)
> to split this role into `GitHubActions-CustomerDeploy-Canary` and
> `GitHubActions-CustomerDeploy-Prod` with explicit per-ring customer
> account ARNs. See
> [`3am-deployments/docs/ARCHITECTURE.md`](https://github.com/Axelspire/3am-deployments/blob/main/docs/ARCHITECTURE.md)
> and
> [`3am-deployments/docs/OIDC-IAM-ISOLATION.md`](https://github.com/Axelspire/3am-deployments/blob/main/docs/OIDC-IAM-ISOLATION.md).

### Step 4 — Attach the inline permissions policy

1. **Permissions → Add permissions → Create inline policy → JSON**.
2. Paste:

   ```json
   {
     "Version": "2012-10-17",
     "Statement": [
       {
         "Sid": "AssumeCustomerDeploymentRole",
         "Effect": "Allow",
         "Action": "sts:AssumeRole",
         "Resource": "arn:aws:iam::*:role/ThreeAM-Deployment",
         "Condition": {
           "StringLike": {
             "sts:RoleSessionName": ["tg-*", "3am-*"]
           }
         }
       },
       {
         "Sid": "TagCustomerDeploymentSession",
         "Effect": "Allow",
         "Action": "sts:TagSession",
         "Resource": "arn:aws:iam::*:role/ThreeAM-Deployment",
         "Condition": {
           "StringEquals": {
             "aws:RequestTag/LicenseValid": "true"
           }
         }
       },
       {
         "Sid": "ReadWriteCustomerState",
         "Effect": "Allow",
         "Action": [
           "s3:GetObject", "s3:PutObject", "s3:DeleteObject",
           "s3:ListBucket", "s3:GetBucketVersioning"
         ],
         "Resource": [
           "arn:aws:s3:::3am-state-*",
           "arn:aws:s3:::3am-state-*/*"
         ]
       },
       {
         "Sid": "LockCustomerState",
         "Effect": "Allow",
         "Action": [
           "dynamodb:GetItem", "dynamodb:PutItem",
           "dynamodb:DeleteItem", "dynamodb:DescribeTable"
         ],
         "Resource": "arn:aws:dynamodb:*:*:table/3am-state-lock"
       },
       {
         "Sid": "UseAxelspireCiKeys",
         "Effect": "Allow",
         "Action": [
           "kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*",
           "kms:GenerateDataKey*", "kms:DescribeKey"
         ],
         "Resource": "arn:aws:kms:*:033113129683:key/*",
         "Condition": {
           "ForAnyValue:StringLike": {
             "kms:ResourceAliases": "alias/3am-ci/*"
           }
         }
       },
       {
         "Sid": "ManageCustomerExternalId",
         "Effect": "Allow",
         "Action": [
           "secretsmanager:GetSecretValue",
           "secretsmanager:DescribeSecret",
           "secretsmanager:CreateSecret",
           "secretsmanager:PutSecretValue",
           "secretsmanager:TagResource"
         ],
         "Resource": "arn:aws:secretsmanager:*:033113129683:secret:/3am/license/external-id/*"
       },
       {
         "Sid": "ReadEnvDnsZoneSsm",
         "Effect": "Allow",
         "Action": "ssm:GetParameter",
         "Resource": "arn:aws:ssm:eu-west-1:033113129683:parameter/3am/dns/env-zones/*"
       },
       {
         "Sid": "DelegateCustomerSubzones",
         "Effect": "Allow",
         "Action": [
           "route53:ChangeResourceRecordSets",
           "route53:GetChange"
         ],
         "Resource": "arn:aws:route53:::hostedzone/*"
       },
       {
         "Sid": "WritePendingApprovalHashes",
         "Effect": "Allow",
         "Action": [
           "ssm:GetParameter",
           "ssm:PutParameter"
         ],
         "Resource": "arn:aws:ssm:eu-west-1:033113129683:parameter/3am/pending-approvals/*"
       },
       {
         "Sid": "SignAuditReceipts",
         "Effect": "Allow",
         "Action": [
           "kms:Sign",
           "kms:DescribeKey",
           "kms:GetPublicKey"
         ],
         "Resource": "arn:aws:kms:eu-west-1:033113129683:key/*",
         "Condition": {
           "ForAnyValue:StringLike": {
             "kms:ResourceAliases": "alias/3am-ci/audit-receipt-signing"
           }
         }
       },
       {
         "Sid": "ReadAuditReceiptSigningKeyArn",
         "Effect": "Allow",
         "Action": "ssm:GetParameter",
         "Resource": "arn:aws:ssm:eu-west-1:033113129683:parameter/3am/ci/audit-receipt-signing-key-arn"
       }
     ]
   }
   ```

3. Policy name: `customer-deploy-permissions`. **Create policy**.

> **`ManageCustomerExternalId` is required for remirror.** That
> statement (GetSecretValue / DescribeSecret / CreateSecret /
> PutSecretValue / TagResource on
> `arn:aws:secretsmanager:*:033113129683:secret:/3am/license/external-id/*`
> only — **do not** grant `secretsmanager:*`) is what
> `3am-deployments` `ops-mirror-external-id` and Pass B remirror need
> to write CI `/3am/license/external-id/<customer_id>`. The live
> `GitHubActions-CustomerDeploy` role has historically lagged this
> appendix (GetSecretValue-only). After any CI IAM edit, re-check the
> inline policy Sids before relying on remirror.

### Step 5 — Verify

```bash
aws iam get-role --role-name GitHubActions-CustomerDeploy \
  --query 'Role.Arn' --output text
aws iam get-role --role-name GitHubActions-CustomerDeploy \
  --query 'Role.AssumeRolePolicyDocument'
aws iam list-role-policies --role-name GitHubActions-CustomerDeploy
```

Expect `arn:aws:iam::033113129683:role/GitHubActions-CustomerDeploy`,
the Phase 1 `GitHubActionsOIDC` statement in `AssumeRolePolicyDocument`
(`sts:AssumeRoleWithWebIdentity` + `sts:TagSession` scoped to
`environment:customer-{apply,plan,destroy}-*`,
`environment:lambda-migration-approve`, and `ref:refs/heads/main`), and
`customer-deploy-permissions` in the inline policies list. To confirm all
inline statement Sids are present:

```sh
aws iam get-role-policy \
  --role-name GitHubActions-CustomerDeploy \
  --policy-name customer-deploy-permissions \
  --query 'PolicyDocument.Statement[].Sid'
# expect: ["AssumeCustomerDeploymentRole","TagCustomerDeploymentSession",
#          "ReadWriteCustomerState","LockCustomerState","UseAxelspireCiKeys",
#          "ManageCustomerExternalId","ReadEnvDnsZoneSsm",
#          "DelegateCustomerSubzones","WritePendingApprovalHashes",
#          "SignAuditReceipts","ReadAuditReceiptSigningKeyArn"]
```

**Already provisioned with the original six-statement policy?** Replace the
inline policy in place (same name `customer-deploy-permissions`):

```sh
# Save the full JSON from Step 4 above to customer-deploy-permissions.json, then:
aws iam put-role-policy \
  --role-name GitHubActions-CustomerDeploy \
  --policy-name customer-deploy-permissions \
  --policy-document file://customer-deploy-permissions.json
```

Customer-side `apply` runs can now proceed.

### What customers should verify on their side

After AxelSpire has provisioned the role, a customer can confirm
the trust relationship from their own workload account at any time:

```sh
aws iam get-role --role-name ThreeAM-Deployment \
  --query 'Role.AssumeRolePolicyDocument.Statement[0].Principal.AWS' \
  --output text
# → arn:aws:iam::033113129683:role/GitHubActions-CustomerDeploy
```

That single ARN is the entirety of AxelSpire's access. Revocation
is unilateral: remove the trust statement or detach the inline
permissions on `ThreeAM-Deployment`, and AxelSpire's pipeline is
locked out within seconds.

## Appendix D — AxelSpire CI CMK (informational)

This appendix documents the per-customer CI CMK that the AxelSpire
customer-deploy pipeline uses to encrypt the customer's Terraform
state bucket and DynamoDB lock table. The CMK is the platform's
kill-switch: disabling or scheduling deletion of this key at license
end makes the customer's state unreadable and halts all
`3am-deployments` runs against that customer.

It is **not** something customers run — it is published here so
customers can audit the topology and policy and confirm the
kill-switch model is what they were told.

### Topology

Each customer gets one logical CMK in the AxelSpire CI account
(`033113129683`), provisioned as a **multi-region key (MRK)**:

- **Primary** — region `eu-west-1`, created by Terragrunt from the
  module at `3am-deployments/_modules/customer-ci-key/` via the
  per-customer leaf
  `platform/ci/eu-west-1/customer-keys/<customer-id>/`.
- **Replica(s)** — one per customer deployment region (e.g.
  `us-east-1`), created from
  `3am-deployments/_modules/customer-ci-key-replica/` via the leaf
  `platform/ci/<customer-region>/customer-keys/<customer-id>/`.

Both primary and replicas share key material and the same alias
name `alias/3am-ci/<customer-id>` in their respective regions.
Replicas are required because the customer's state bucket uses
SSE-KMS with this key and S3 demands a same-region key for every
object PUT, and because the `ThreeAM-Deployment` inline policy
references the deployment-region key-ID ARN by `Resource` (IAM
`Resource` matching does not follow MRK aliases across regions).

### Step 1 — Apply the Terragrunt leaves

The two leaves above are scaffolded by the customer-onboarding
workflow. Merging the onboarding PR triggers
`.github/workflows/platform-deploy.yml`, which applies the primary
leaf and any replica leaves. There is no console walkthrough — the
modules are the canonical source for the resource definitions and
key policy.

### Step 2 — Key policy

Both `customer-ci-key` (primary) and `customer-ci-key-replica` ship
the same six-statement policy — MRK replicas in AWS KMS do **not**
inherit the primary's key policy, so each region gets the policy
set explicitly by its respective module. The statements are:

| Sid | Principal | Actions |
|---|---|---|
| `EnableRootPermissions` | CI account root | `kms:*` |
| `AllowAxelspireCIKeyManagement` *(conditional)* | AxelSpire CI admin roles (from `platform/ci/account.hcl → ci_key_admin_role_arns`) | `kms:*` |
| `AllowCustomerDeploymentRoleDataPlane` | `arn:aws:iam::<customer-account>:role/ThreeAM-Deployment` | `Encrypt`, `Decrypt`, `ReEncrypt{From,To}`, `GenerateDataKey{,WithoutPlaintext}`, `DescribeKey` |
| `AllowCustomerDriftReaderDecrypt` | `arn:aws:iam::<customer-account>:role/ThreeAM-DriftReader` | `Decrypt`, `DescribeKey` |
| `AllowCustomerS3Service` | `s3.amazonaws.com` (gated by `kms:CallerAccount` = customer + `kms:ViaService` in customer's regions) | `Encrypt`, `Decrypt`, `ReEncrypt*`, `GenerateDataKey*`, `DescribeKey` |
| `AllowCustomerLambdaService` | `lambda.amazonaws.com` (same conditions) | `Decrypt`, `DescribeKey` |

The customer's `ThreeAM-Deployment` role is named explicitly rather
than granting the customer account at large, so the data-plane grant
is pinned to the one role the customer-deploy pipeline actually
assumes. The S3 and Lambda service grants exist so customer-region
SSE-KMS calls against the state bucket (and Lambda code zips) can
resolve the CMK on the customer's behalf without needing a separate
`kms:CreateGrant` statement — the modules use `kms:ViaService` and
`kms:CallerAccount` to bound those service principals to the
specific customer account and regions.

The canonical sources for the policy and its rationale:

- `3am-deployments/_modules/customer-ci-key/kms.tf` (primary)
- `3am-deployments/_modules/customer-ci-key-replica/kms.tf` (replica)

`GitHubActions-CustomerDeploy` does **not** appear as a principal on
the key policy. At runtime the GHA role `AssumeRole`s into the
customer's `ThreeAM-Deployment` role, and that role is what touches
the CMK — granting the GHA role directly would weaken the kill-switch
boundary (a disabled key would still leave the GHA role with a stale
data-plane grant).

### Step 3 — Send the replica's key-ID ARN to the customer

The customer-side bootstrap script requires the **key-ID ARN** of
the MRK replica in the customer's deployment region — alias ARNs
are rejected (IAM `Resource` matching does not authorize via
aliases) and DynamoDB SSE-KMS requires a same-region key.

Obtain it from the `customer-ci-key-replica` Terragrunt leaf for the
customer/region pair:

```sh
cd 3am-deployments/platform/ci/<customer-region>/customer-keys/<customer-id>/
terragrunt output -raw kms_key_arn
# => arn:aws:kms:<customer-region>:033113129683:key/12345678-1234-1234-1234-123456789012
```

The customer passes this value via `--axelspire-artifact-kms-key-arn
<key-id-arn>`.

### Step 4 — Verify

Run against each region the customer is deployed in (primary +
replicas):

```sh
for region in eu-west-1 <customer-region> ; do
  aws kms describe-key --region "${region}" \
    --key-id alias/3am-ci/<customer-id> \
    --query '{Region:`'"${region}"'`,Arn:KeyMetadata.Arn,State:KeyMetadata.KeyState,Enabled:KeyMetadata.Enabled,MultiRegion:KeyMetadata.MultiRegion,Role:KeyMetadata.MultiRegionConfiguration.MultiRegionKeyType}' \
    --output table
  aws kms get-key-policy --region "${region}" \
    --key-id alias/3am-ci/<customer-id> \
    --policy-name default --output text
done
```

Expect `Enabled = True`, `KeyState = Enabled`, `MultiRegion = True`,
`Role = PRIMARY` for `eu-west-1` and `REPLICA` for the customer
region(s), and the six statements from Step 2 in each region's
policy.

### Revocation / kill-switch

To suspend a customer:

```sh
aws kms disable-key --region eu-west-1 \
  --key-id alias/3am-ci/<customer-id>
for region in <customer-region-1> <customer-region-2> ; do
  aws kms disable-key --region "${region}" \
    --key-id alias/3am-ci/<customer-id>
done
```

Each region's primary/replica must be disabled individually — MRK
replicas share key material but each has its own enable/disable
state. Effect: every subsequent S3 `GetObject` / `PutObject`
against the customer's state bucket fails with
`KMSDisabledException`, and every Lambda invocation that reads
encrypted artifacts from `3am-ci-artifacts-<ci-account>` fails the
same way. All `3am-deployments` Terraform plans / applies for that
customer abort immediately when they try to read state. The lock
table is encrypted under the customer CMK, so it remains readable
— but with state unreadable, Terraform never reaches the lock
step. Re-enable each region's key to resume.

To permanently terminate, schedule deletion of every replica
first, then the primary. AWS will not destroy the primary's
material while any replica still exists, even if its waiting
window has elapsed — the primary stays in `PendingDeletion` until
all replicas are gone.

```sh
for region in <customer-region-1> <customer-region-2> ; do
  aws kms schedule-key-deletion --region "${region}" \
    --key-id alias/3am-ci/<customer-id> \
    --pending-window-in-days 30
done
# Only after all replicas are scheduled for deletion:
aws kms schedule-key-deletion --region eu-west-1 \
  --key-id alias/3am-ci/<customer-id> \
  --pending-window-in-days 30
```

Once the pending window elapses on all keys, the material is
destroyed and the customer's existing state objects become
permanently unreadable — this is intentional and irreversible.

## Appendix E — GitHubActions-CiMaster (informational)

This appendix documents the AxelSpire-side IAM role used by
`Axelspire/3am-ci-master` workflows (`xpki-seed-cert.yml`,
`public-ca-library.yml`). It is **not** something customers run —
`customer-org-setup.sh` / `single-account-setup.sh` never create or
modify it, and no Terraform in `3am-deployments` manages the role
itself (TF only attaches an S3 bucket policy when
`public_ca_library_writer_role_names` lists the role name).

Prefer this **dedicated** role. Do **not** widen
`GitHubActions-PlatformDeploy` (AdministratorAccess) to trust
`3am-ci-master`.

| Field | Value |
| --- | --- |
| Role name | `GitHubActions-CiMaster` |
| Account | `033113129683` |
| ARN | `arn:aws:iam::033113129683:role/GitHubActions-CiMaster` |
| Repo secret | `AWS_CI_OIDC_ROLE_ARN` on `Axelspire/3am-ci-master` = ARN above |
| Used by | `public-ca-library.yml`, `xpki-seed-cert.yml` |

Also see the twin runbook in the
[`3am-ci-master` README](https://github.com/Axelspire/3am-ci-master/blob/main/README.md#iam--oidc-githubactions-cimaster)
and [`docs/PUBLIC-CA-LIBRARY.md`](https://github.com/Axelspire/3am-ci-master/blob/main/docs/PUBLIC-CA-LIBRARY.md).

### Prerequisites

GitHub OIDC provider in the CI account (same as Appendix C Step 1):

```bash
aws iam list-open-id-connect-providers \
  --query "OpenIDConnectProviderList[?contains(Arn,'token.actions.githubusercontent.com')].Arn" \
  --output text
```

### Create the role (console)

1. Sign in to CI account `033113129683` with `AdministratorAccess`.
2. **IAM → Roles → Create role** → **Web identity**.
3. Identity provider: `token.actions.githubusercontent.com`; Audience:
   `sts.amazonaws.com`.
4. GitHub organization: `Axelspire`; repository: `3am-ci-master`
   (any branch / `*` — trust policy below uses
   `repo:Axelspire/3am-ci-master:*`).
5. Do **not** attach managed policies — inline policy in the next step.
6. Role name: `GitHubActions-CiMaster`.
7. Tags: `Service=3am`, `ManagedBy=console`, `Repo=Axelspire/3am-ci-master`.
8. **Create role**, then replace the console-generated trust policy
   with the JSON below (console omits `sts:TagSession` and may use a
   narrower `sub`).

### Trust policy

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Sid": "AllowGitHubActions3amCiMaster",
    "Effect": "Allow",
    "Principal": {
      "Federated": "arn:aws:iam::033113129683:oidc-provider/token.actions.githubusercontent.com"
    },
    "Action": ["sts:AssumeRoleWithWebIdentity", "sts:TagSession"],
    "Condition": {
      "StringEquals": {
        "token.actions.githubusercontent.com:aud": "sts.amazonaws.com"
      },
      "StringLike": {
        "token.actions.githubusercontent.com:sub": "repo:Axelspire/3am-ci-master:*"
      }
    }
  }]
}
```

```bash
export AWS_PROFILE=axelspire-ci-admin   # account 033113129683
ROLE=GitHubActions-CiMaster
aws iam update-assume-role-policy --role-name "$ROLE" \
  --policy-document file://cimaster-trust.json
```

### Inline permissions

Note `ForAnyValue:StringLike` on `kms:ResourceAliases` (required for
alias-scoped KMS on `alias/3am-xpki-auth/*`):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "PublicCaLibraryList",
      "Effect": "Allow",
      "Action": ["s3:ListBucket", "s3:GetBucketLocation"],
      "Resource": "arn:aws:s3:::3am-ci-artifacts-033113129683"
    },
    {
      "Sid": "PublicCaLibraryReadWrite",
      "Effect": "Allow",
      "Action": [
        "s3:GetObject",
        "s3:GetObjectVersion",
        "s3:PutObject",
        "s3:PutObjectTagging",
        "s3:AbortMultipartUpload",
        "s3:ListMultipartUploadParts"
      ],
      "Resource": "arn:aws:s3:::3am-ci-artifacts-033113129683/public-ca-library/*"
    },
    {
      "Sid": "XpkiAuthKms",
      "Effect": "Allow",
      "Action": [
        "kms:Sign",
        "kms:Verify",
        "kms:GetPublicKey",
        "kms:DescribeKey",
        "kms:UpdateAlias"
      ],
      "Resource": "*",
      "Condition": {
        "ForAnyValue:StringLike": {
          "kms:ResourceAliases": ["alias/3am-xpki-auth/*"]
        }
      }
    },
    {
      "Sid": "AssumeCustomerDeploymentRole",
      "Effect": "Allow",
      "Action": "sts:AssumeRole",
      "Resource": "arn:aws:iam::*:role/ThreeAM-Deployment"
    }
  ]
}
```

```bash
aws iam put-role-policy \
  --role-name GitHubActions-CiMaster \
  --policy-name cimaster-permissions \
  --policy-document file://cimaster-permissions.json
```

### After the role exists

1. Set `AWS_CI_OIDC_ROLE_ARN` =
   `arn:aws:iam::033113129683:role/GitHubActions-CiMaster` on
   `Axelspire/3am-ci-master`.
2. In `3am-deployments` set
   `public_ca_library_writer_role_names = ["GitHubActions-CiMaster"]`
   in `platform/ci/account.hcl`, then apply
   `platform/ci/eu-west-1/ci-artifacts` (TF attaches the matching S3
   bucket policy for `public-ca-library/*`).
3. Verify:

```bash
aws iam get-role --role-name GitHubActions-CiMaster \
  --query 'Role.Arn' --output text
# → arn:aws:iam::033113129683:role/GitHubActions-CiMaster

aws iam get-role --role-name GitHubActions-CiMaster \
  --query 'Role.AssumeRolePolicyDocument'
aws iam list-role-policies --role-name GitHubActions-CiMaster
```

```bash
gh workflow run public-ca-library.yml -R Axelspire/3am-ci-master
# xpki-seed-cert.yml as needed for seed/rotate
```

