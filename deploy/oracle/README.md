# Auto-provision the Oracle VM from GitHub Actions (no machine of yours stays on)

This turns the capacity-retry launcher into a **scheduled GitHub Action**. Every 15
minutes GitHub tries to launch the `VM.Standard.A1.Flex` VM; the first time a slot
frees, it creates the instance and then **disables its own schedule** so it stops
polling. You get an ntfy push (optional) with the public IP.

Files that make up the provisioner (this is all it needs — **no app code**):
```
.github/workflows/oracle-create-vm.yml   # the schedule + secrets wiring
deploy/oracle/create-vm.sh               # the launcher (SWEEP_ONCE mode in CI)
deploy/oracle/cloud-init.yaml            # first-boot: installs docker + git
```

---

## 1. Create the dedicated public repo

Public repos get **unlimited free Actions minutes**; your secrets stay encrypted
either way. From this repo's root:

```bash
mkdir /tmp/oracle-vm-provisioner && cd /tmp/oracle-vm-provisioner && git init
# copy just the provisioner, preserving paths:
mkdir -p .github/workflows deploy/oracle
cp ~/Codes/Practice/code-with-ai/.github/workflows/oracle-create-vm.yml .github/workflows/
cp ~/Codes/Practice/code-with-ai/deploy/oracle/create-vm.sh            deploy/oracle/
cp ~/Codes/Practice/code-with-ai/deploy/oracle/cloud-init.yaml         deploy/oracle/
printf 'deploy/oracle/oci.env\ndeploy/oracle/.oci/\n' > .gitignore
git add -A && git commit -m "Oracle A1 capacity-retry provisioner"
gh repo create oracle-vm-provisioner --public --source=. --push
```

## 2. Add your OCI credentials as repo secrets

Get these from **OCI Console → your Profile → API keys → Add API key** (the
"Configuration file preview" shows four of them; download the private `.pem`).
Set them on the new repo (run from inside the repo dir):

```bash
gh secret set OCI_TENANCY_OCID     -b "ocid1.tenancy.oc1..xxxx"
gh secret set OCI_USER_OCID        -b "ocid1.user.oc1..xxxx"
gh secret set OCI_FINGERPRINT      -b "aa:bb:cc:...:99"
gh secret set OCI_REGION           -b "ap-hyderabad-1"
gh secret set OCI_KEY              < ~/.oci/oci_api_key.pem     # the PRIVATE key file
gh secret set SSH_PUBLIC_KEY       < ~/.ssh/id_ed25519.pub      # to log into the VM
# optional:
gh secret set OCI_COMPARTMENT_OCID -b "ocid1.compartment.oc1..xxxx"   # blank = tenancy root
gh secret set NTFY_TOPIC           -b "your-private-ntfy-topic"        # push on success/fatal
```

| Secret | Required | Notes |
|---|---|---|
| `OCI_TENANCY_OCID` `OCI_USER_OCID` `OCI_FINGERPRINT` `OCI_REGION` | ✅ | from the API-key config preview |
| `OCI_KEY` | ✅ | **contents** of the private `.pem` (multi-line is fine) |
| `SSH_PUBLIC_KEY` | ✅ | your public key — how you SSH into the VM |
| `OCI_COMPARTMENT_OCID` | ⬜ | blank → uses the tenancy root |
| `NTFY_TOPIC` | ⬜ | ntfy.sh topic for a push when it succeeds/fails |

**Shape (optional repo *variables*, not secrets):** defaults are the Always-Free
ceiling 2 OCPU / 12 GB. On a Pay-As-You-Go tenancy set:
```bash
gh variable set OCPUS     -b "4"
gh variable set MEMORY_GB -b "24"
```

## 3. Let it run

- It runs automatically every 15 min. Kick a first run now with:
  `gh workflow run oracle-create-vm` (or the Actions tab → "Run workflow").
- Watch: `gh run watch` or the Actions tab. "Out of capacity" runs finish **green**
  with a log line and retry next tick; only a real auth/quota error goes **red**.
- On success the launch step disables the workflow automatically. Re-enable later
  with `gh workflow enable oracle-create-vm` if you ever delete the VM and want another.

## 4. After the VM is up

`ssh ubuntu@<public-ip>` (cloud-init already installed docker + git), then follow
`deploy/ORACLE_CLOUD_SETUP.md` from **step 3** to deploy the app itself.

---

### Caveats (read once)
- **Cadence:** GitHub's scheduled runs can be delayed 5–15 min under load and aren't
  guaranteed exactly on time. `*/15` is a fine balance; tighten to `*/5` if you're impatient.
- **60-day rule:** GitHub disables scheduled workflows after 60 days with no repo
  commits. This provisioner should succeed long before that; if not, push any commit.
- **Secrets in a public repo are safe** — GitHub encrypts them and never exposes them
  to forks or logs. Only the harmless launch script is public.
- **Capacity is the only thing retried.** If you keep going red on `LimitExceeded`,
  you're at your free-tier limit or need the **Pay-As-You-Go** upgrade (which also
  removes the A1 capacity deprioritization that causes the retries in the first place).
