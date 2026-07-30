# Deployment Runbook — Static Site on AWS

**Stack:** Git · GitHub · Jenkins · Terraform · S3 · CloudFront · ACM
**Scope:** Provisioning, CI/CD wiring, DNS cutover, and steady-state operations for a static site served from S3 via CloudFront, with a domain registered on Namecheap.

This document is written to be reused for future projects on the same stack. Placeholders (`<bucket-name>`, `<domain>`, etc.) are the only parts that change between projects; the phase structure and reasoning stay the same.

---

## How to use this document

Each phase is a self-contained unit of work with a clear exit condition. Each step states **why** the step exists before **what** to do — the "why" is what transfers to other projects; the "what" is the specific command or config for this stack. Steps reference exact file paths in the repo rather than repeating code inline where the code is long.

⚠️ **A note before you start, learned the hard way:** when copying hostnames, ARNs, or values between a browser, a chat window, and a terminal, some clipboard tools or browser extensions silently convert plain text into markdown link syntax (`[text](url)`) on copy. If a pasted command ever contains a `[` or `(https://` you didn't type yourself, that's the tell — not a DNS or AWS problem. Prefer copying directly from a source's own copy button (AWS console fields have them) over copying from chat/documentation text, and when in doubt, paste into a plain text editor first to visually check before using a value.

---

## Architecture

```
Developer ──push──▶ GitHub ──webhook──▶ Jenkins
                                          │
                    ┌─────────────────────┼─────────────────────┐
                    │                                            │
             site-infra pipeline                          site-deploy pipeline
             (Jenkinsfile.infra)                           (Jenkinsfile.deploy)
             runs on terraform/** changes                  runs on every push to main
                    │                                            │
                    ▼                                            ▼
              Terraform apply                              aws s3 sync + invalidation
                    │                                            │
                    ▼                                            ▼
     S3 (state, native lockfile)  ◀── remote state ──▶   S3 (site content, private)
                    │                                            │
                    ▼                                            │
     CloudFront (OAC) ◀── acm_certificate_arn (var) ─────────────┘
                    │
                    ▼
          Namecheap DNS (CNAME/ALIAS) ──▶ End user (HTTPS)

  ACM certificate: created manually in the console, DNS-validated by hand
  in Namecheap, then referenced by ARN — not created or polled by Terraform.
```

Two pipelines exist because the two workloads have different risk profiles and change frequency: infrastructure changes are infrequent and reviewable; content changes are frequent and should ship without a human in the loop.

---

## Prerequisites

| Requirement | Reason |
|---|---|
| AWS account with an IAM user/role for Terraform, plus console access for yourself | Terraform provisions S3/CloudFront; ACM certificates are created by hand in the console (Phase 3, Step 3.1). |
| Domain registered on Namecheap | Used for DNS validation and the final CNAME/ALIAS records; this stack does not require migrating DNS to Route 53. |
| Jenkins server reachable from GitHub (webhook) and with outbound access to AWS | Runs both pipelines. |
| Terraform ≥ 1.10, AWS CLI v2 installed on the Jenkins agent (or wherever you run the bootstrap phase) | Version floor used by the `required_version` constraints in this repo — 1.10+ specifically because `terraform/environments/prod` uses native S3 state locking (`use_lockfile`), not a DynamoDB table. |
| GitHub repository created, empty | Destination for Phase 1. |

---

## Phase 1 — Source Control Foundation

**Exit condition:** repository exists on GitHub with the project structure pushed, branch protection in place.

### Step 1.1 — Initialize the repository locally

*Why:* A clean, structured repo from the first commit avoids retrofitting history later and gives Jenkins a stable path layout to reference (`terraform/environments/prod`, `public/`, `jenkins/`).

```bash
cd aws-static-site-deploy
git init
git add .
git commit -m "chore: initial project scaffold"
```

### Step 1.2 — Create the GitHub repository and push

*Why:* GitHub is the trigger source for both Jenkins pipelines and the single source of truth for both application code and infrastructure code (infrastructure-as-code lives next to the site it provisions, not in a separate undocumented location).

```bash
git remote add origin git@github.com:<org>/<repo>.git
git branch -M main
git push -u origin main
```

### Step 1.3 — Protect the main branch

*Why:* `main` drives production deploys automatically (Phase 5). Requiring pull requests and passing checks before merge prevents an untested change from reaching production content or, worse, production infrastructure.

In GitHub: **Settings → Branches → Branch protection rule** for `main` — require a pull request before merging, require status checks to pass (once Jenkins reports build status via webhook, Phase 5).

---

## Phase 2 — Terraform State Backend Bootstrap

**Exit condition:** an S3 bucket exists and is confirmed reachable; its name is recorded for Phase 3. (A DynamoDB lock table is also created here for historical/compatibility reasons — see the note in Step 2.3 — but Phase 3 does not use it.)

### Step 2.1 — Understand why this phase is separate

*Why:* Terraform's S3 backend needs the bucket to already exist before it can store state in it. You cannot create the state backend using the same state it will manage — this is a bootstrapping problem, solved by running one small stack with local state, once, to create the backend for every other stack.

Reference: `terraform/bootstrap/main.tf`

### Step 2.2 — Set bootstrap variables

*Why:* Bucket names are globally unique across all of AWS, so a project-specific name is required rather than a generic default.

```bash
cd terraform/bootstrap
cp terraform.tfvars.example terraform.tfvars
# set state_bucket_name to a globally-unique value
```

⚠️ **Write this name down somewhere you'll actually look at again.** Phase 3 will ask you for a *second*, *different* bucket name (`site_bucket_name`, for the site content). These two names must never be the same — if they are, Phase 3's `terraform apply` will fail with `BucketAlreadyOwnedByYou` on a bucket that already exists for a completely different purpose. This is an easy mistake to make when copy-pasting between `.tfvars` files, and it's confusing to debug after the fact because the error looks like a permissions problem, not a naming collision.

### Step 2.3 — Apply the bootstrap stack

*Why:* This creates the versioned, encrypted S3 bucket (`terraform/bootstrap/main.tf`) that will hold every future `terraform.tfstate`. It also creates a DynamoDB lock table — kept for compatibility with older Terraform versions, but `terraform/environments/prod` doesn't actually use it; it locks natively through the S3 backend itself instead (see Step 3.2).

```bash
terraform init
terraform apply
```

⚠️ **Keep `aws_region` consistent for the life of this bucket.** S3 bucket names are global, but each bucket physically lives in one region — if `aws_region` in `terraform.tfvars` ever differs from the region the bucket actually exists in (a different AWS CLI profile default, a typo, running from a different machine), reads against sub-resources like versioning or encryption config will fail with `PermanentRedirect` (`StatusCode: 301`) instead of a clear "wrong region" message. If you ever hit that error, check the bucket's real region with `aws s3api get-bucket-location --bucket <name>` and make sure `aws_region` matches it exactly before doing anything else.

### Step 2.4 — Record and secure the outputs

*Why:* Phase 3 needs the bucket name to configure its backend. The bootstrap stack's own local `terraform.tfstate` is now sensitive (it describes your state infrastructure) and should not be committed to Git — it already is excluded via `.gitignore`.

```bash
terraform output state_bucket_name
```

(`terraform output lock_table_name` still works if you want it, but Phase 3 no longer consumes it — see Step 3.2.)

---

## Phase 3 — Core Infrastructure Provisioning

**Exit condition:** `terraform apply` completes successfully in a single pass; S3 bucket and CloudFront distribution both exist and serve over HTTPS.

*A structural note before starting:* every Terraform-managed resource in this phase — the S3 bucket, CloudFront distribution, and the OAC/bucket-policy wiring between them — is defined directly in `terraform/environments/prod/main.tf`, not split into separate module files. For a single-environment project like this one, a module layer adds a level of indirection without adding reuse value, since there's only one place this configuration is ever called from. If a second environment is added later, that's the right moment to promote these into a shared module — not before.

### Step 3.1 — Create and validate your ACM certificate manually

*Why:* This certificate is deliberately **not** managed by Terraform. Earlier iterations of this stack had Terraform both request the certificate and poll ACM until it was issued (`aws_acm_certificate_validation`, waiting up to 45 minutes). In practice this meant every DNS-record mistake — a missing SAN record, a mistyped host, a stale record left from a prior certificate — surfaced only after a long silent wait inside a `terraform apply`, with no visibility into *why* it was still pending. The ACM console shows the same information (validation records, live status) immediately and updates itself the moment AWS sees your DNS record — no polling, no timeout, and its copy-icon buttons avoid the clipboard-corruption problem described at the top of this document. Terraform's only job becomes consuming a certificate that's already known-good.

1. AWS Console → search **Certificate Manager** → confirm the region dropdown (top-right) reads **US East (N. Virginia)** — required for CloudFront regardless of where your other resources live.
2. **Request a certificate** → **Request a public certificate** → **Next**.
3. **Fully qualified domain name** → your apex domain, e.g. `yourdomain.com`.
4. *(Optional, only if you're setting `subject_alternative_names` in Step 3.3)* **Add another name to this certificate** → `www.yourdomain.com`.
5. **Validation method** → **DNS validation** (should be pre-selected) → leave **Key algorithm** as the default → **Request**.
6. Click into the new certificate (status: **Pending validation**).
7. In the **Domains** section, each row has its own **CNAME name** and **CNAME value**, each with a copy icon.
8. For each row: copy **CNAME name**, paste into a plain text file first, and trim it to just the label before your domain (Namecheap auto-appends the domain, so only the leading random-looking segment goes in the **Host** field). Copy **CNAME value** directly into Namecheap's **Value** field.
9. In Namecheap: **Domain List → Manage → Advanced DNS → Add New Record → CNAME**, once per row from step 7.
10. Leave the certificate's console page open (or revisit it) — it re-checks and updates its own status automatically. Wait for it to show **Issued**. This typically takes a few minutes once the DNS records are visible; no terminal command needed.
11. Once **Issued**, copy the **ARN** from the top of the certificate detail page — you'll need it in Step 3.3.

⚠️ **If it's still `Pending validation` after 20+ minutes,** don't start troubleshooting Terraform or the network — the problem is almost always the DNS record itself. Go back to Namecheap's Advanced DNS panel and *read* the Host/Value fields directly off the screen (don't copy them out) — compare them by eye to what the ACM console showed you. A record with the wrong host (commonly: forgetting to strip the domain suffix, or a stray character from a corrupted paste) will sit there indefinitely without ever producing an error message, since from AWS's perspective the record you were supposed to publish simply doesn't exist yet.

### Step 3.2 — Point the main stack at the bootstrap backend

*Why:* This stack's state now lives remotely in S3, which is what makes it safe for multiple people or a CI system to run `terraform apply` against the same infrastructure. Locking uses Terraform's native S3 lockfile mechanism (`use_lockfile = true`, Terraform ≥ 1.10) — no DynamoDB table required. This is the current recommended approach, replacing the older pattern of a separate DynamoDB table for locking.

```bash
cd terraform/environments/prod
cp backend-prod.hcl.example backend-prod.hcl
# fill in bucket from Phase 2's state_bucket_name output
terraform init -backend-config=backend-prod.hcl
```

### Step 3.3 — Set environment variables

*Why:* `site_bucket_name` must be globally unique like the state bucket; `domain_name` and `subject_alternative_names` drive the CloudFront alias configuration; `acm_certificate_arn` is the certificate from Step 3.1, and must already cover every name you list here.

```bash
cp terraform.tfvars.example terraform.tfvars
# set site_bucket_name, domain_name, subject_alternative_names, acm_certificate_arn
```

⚠️ **`site_bucket_name` must be different from `state_bucket_name`** (Phase 2, Step 2.2) — see that step for what happens if it isn't.

⚠️ **Every entry in `subject_alternative_names` means one more DNS record to add manually in Step 3.1.** For a first deploy, leave it as `[]` (apex domain only) — one validation record instead of two halves the chance of a mistake. Add `["www.yourdomain.com"]` later (Phase 7, Step 7.5 covers this exact sequence), once the apex is live and stable.

⚠️ **`acm_certificate_arn` must point at a certificate whose status is already `ISSUED`,** covering `domain_name` and every entry in `subject_alternative_names` exactly. CloudFront will reject a pending or mismatched certificate at apply time with a clear error, rather than hanging — a small but real improvement over the old Terraform-managed flow.

### Step 3.4 — Review the plan before applying

*Why:* `terraform plan` is a dry run that shows exactly what will be created, changed, or destroyed. Reading it before `apply` is the primary defense against unintended changes — this habit is the same whether you're running Terraform by hand or through Jenkins (see Phase 5, Step 5.2).

```bash
terraform plan
```

Expect to see: one `aws_s3_bucket` (private), one `aws_cloudfront_distribution`, one `aws_cloudfront_origin_access_control`, one `aws_s3_bucket_policy`. No ACM resources — there aren't any, by design.

### Step 3.5 — Apply

*Why:* With an already-issued certificate ARN supplied, there's nothing left for Terraform to wait on — this should complete in a single pass, typically under a couple of minutes (CloudFront distribution propagation is the slowest part, not validation).

```bash
terraform apply
```

⚠️ **If `apply` fails with `failed to upload state` / a DNS lookup or network timeout while writing to S3**, Terraform saves what it has to a local file named `errored.tfstate` and tells you so in the error message. **Don't just re-run `apply`** — that risks forking your state into two disagreeing copies. First recover the saved state:
```bash
terraform state push errored.tfstate
```
Only do this once you've confirmed your network connection is actually stable again (`nslookup google.com` is a quick sanity check) — the push is the same kind of S3 write that just failed, so if the network is still bad it'll fail the same way.

### Step 3.6 — Understand the security model just provisioned

*Why (learning):* The S3 bucket has `block_public_acls`/`block_public_policy` all set to `true` — it is never reachable directly. Instead, a bucket policy (`terraform/environments/prod/main.tf`) grants read access only to the specific CloudFront distribution's ARN, via an Origin Access Control. This is the current AWS-recommended pattern, replacing the older Origin Access Identity (OAI) and replacing the older "public bucket + static website hosting" pattern entirely. The practical effect: even if someone finds your bucket name, they cannot read its contents directly.

---

## Phase 4 — DNS & Domain Integration

**Exit condition:** the domain resolves to the CloudFront distribution over HTTPS.

*Certificate validation already happened in Phase 3, Step 3.1 — this phase is purely about routing traffic, not proving domain ownership.*

### Step 4.1 — Point the domain at CloudFront

*Why:* CloudFront distributions get an auto-generated `*.cloudfront.net` domain; production traffic needs your real domain to resolve there instead.

```bash
terraform output cloudfront_domain_name
```

In Namecheap Advanced DNS:
- Apex/root domain (`<domain>`, no `www`) → Namecheap does not support CNAME at the root; use their **ALIAS** record type pointed at the CloudFront domain from above, or configure domain forwarding, depending on what your Namecheap plan supports. This is the only record you need if you left `subject_alternative_names = []` in Step 3.3.
- `www` → **CNAME** → the same CloudFront domain — only add this if `www.yourdomain.com` is actually in `subject_alternative_names` on the certificate. Pointing DNS at CloudFront for a name the certificate doesn't cover just produces a TLS error for that name, not a working site.

### Step 4.2 — Verify

*Why:* Confirms the full chain — DNS, TLS handshake, and CloudFront-to-S3 — works before wiring up automated deploys in Phase 5.

```bash
curl -I https://<domain>
```

Expect `HTTP/2 200` and a `server: CloudFront` header.

---

## Phase 5 — CI/CD Pipeline

**Exit condition:** a push to `main` results in an automatic, verified deployment within minutes; infra changes require explicit human approval before applying.

*Before you start:* confirm your Jenkins server has these plugins installed — **Manage Jenkins → Plugins → Installed**, search each name. If missing, **Manage Jenkins → Plugins → Available plugins**, search, check the box, **Install**: `Pipeline`, `Git`, `GitHub`, `AWS Credentials`, `Credentials Binding`. Most Jenkins installations have the first three by default; `AWS Credentials` specifically is the one people forget, and Step 5.1 won't work without it.

### Step 5.1 — Create scoped AWS credentials

*Why:* The infra pipeline and the deploy pipeline should not share one broad credential. The infra pipeline needs S3/CloudFront/IAM-policy permissions; the deploy pipeline only ever needs to write objects to one bucket and invalidate one distribution. Narrower scope limits the damage of a leaked credential or a compromised pipeline step. (No DynamoDB permission is needed for either — state locking is handled natively by the S3 backend, Phase 3, Step 3.2. No ACM permission is needed either — certificates are created by hand in the console, Phase 3, Step 3.1, not by anything Jenkins runs.)

**5.1a — Create the infra IAM policy and user**

1. AWS Console → search **IAM** → left sidebar **Policies** → **Create policy**.
2. Click the **JSON** tab, delete the placeholder, paste:
   ```json
   {
     "Version": "2012-10-17",
     "Statement": [
       {
         "Sid": "TerraformStateAccess",
         "Effect": "Allow",
         "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket"],
         "Resource": [
           "arn:aws:s3:::<state-bucket-name>",
           "arn:aws:s3:::<state-bucket-name>/*"
         ]
       },
       {
         "Sid": "SiteBucketManagement",
         "Effect": "Allow",
         "Action": ["s3:*"],
         "Resource": [
           "arn:aws:s3:::<site-bucket-name>",
           "arn:aws:s3:::<site-bucket-name>/*"
         ]
       },
       {
         "Sid": "CloudFrontManagement",
         "Effect": "Allow",
         "Action": ["cloudfront:*"],
         "Resource": "*"
       }
     ]
   }
   ```
   Replace `<state-bucket-name>` and `<site-bucket-name>` with your real bucket names from Phase 2/3. (CloudFront doesn't support per-resource ARNs for most create/list actions, which is why that statement stays `"Resource": "*"` — scoping is done through the S3 statements instead, which cover the resources that actually hold your data. There's no ACM statement at all — Terraform never calls the ACM API in this stack.)
3. **Next** → name it `jenkins-infra-policy` → **Create policy**.
4. Left sidebar **Users** → **Create user** → name `jenkins-infra` → **Next**.
5. **Attach policies directly** → search `jenkins-infra-policy` → check it → **Next** → **Create user**.
6. Click into the new user → tab **Security credentials** → scroll to **Access keys** → **Create access key**.
7. Choose **Application running outside AWS** → **Next** → **Create access key**.
8. **Copy both values now** (Access Key ID, Secret Access Key) — the secret is shown only once.

**5.1b — Create the deploy IAM policy and user**

Repeat the same five steps, but with:
```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "SiteBucketReadWrite",
      "Effect": "Allow",
      "Action": ["s3:PutObject", "s3:DeleteObject", "s3:ListBucket"],
      "Resource": [
        "arn:aws:s3:::<site-bucket-name>",
        "arn:aws:s3:::<site-bucket-name>/*"
      ]
    },
    {
      "Sid": "CloudFrontInvalidation",
      "Effect": "Allow",
      "Action": ["cloudfront:CreateInvalidation", "cloudfront:GetInvalidation", "cloudfront:ListInvalidations"],
      "Resource": "*"
    }
  ]
}
```
Policy name `jenkins-deploy-policy`, user name `jenkins-deploy`. Notice this one can't touch the state bucket, can't touch ACM (nothing can — see above), and can't do anything to CloudFront except invalidate — if this credential ever leaks, the blast radius is "someone can overwrite your site content," not "someone can tear down your infrastructure."

**5.1c — Add both credentials to Jenkins**

1. **Manage Jenkins → Credentials** → click the **(global)** store link (or whichever domain you use) → **Add Credentials**.
2. **Kind** dropdown → **AWS Credentials**.
3. **ID** field → type exactly `aws-infra-creds` (this must match the string in `Jenkinsfile.infra` — Jenkins credential IDs are how the pipeline finds the right one, not a display label you can improvise).
4. **Access Key ID** / **Secret Access Key** → paste the values from 5.1a step 8.
5. **Create**.
6. Repeat, this time **ID** = `aws-deploy-creds`, using the values from 5.1b.

*(If your Jenkins agent runs on an EC2 instance, skip all of this and attach an IAM role with the same two policies to the instance directly instead — then remove the `withCredentials` blocks from both Jenkinsfiles. No long-lived keys anywhere is strictly better; the steps above are for the common case where Jenkins runs somewhere that isn't AWS compute.)*

### Step 5.2 — Create the infra pipeline job

*Why:* This pipeline enforces the same discipline as Step 3.4 (plan before apply), but as a repeatable, auditable process with a mandatory approval gate — nobody, including the pipeline itself, applies infrastructure changes without a human reviewing the plan first.

1. Jenkins dashboard → **New Item**.
2. Name: `site-infra`. Select **Pipeline**. Click **OK**.
3. Scroll to the **Pipeline** section at the bottom.
4. **Definition** dropdown → **Pipeline script from SCM**.
5. **SCM** dropdown → **Git**.
6. **Repository URL** → your repo's clone URL (e.g. `https://github.com/<org>/<repo>.git`).
7. If your repo is private: **Credentials** → **Add** → **Jenkins** → Kind **Username with password** (GitHub username + a Personal Access Token as the password, not your GitHub account password) → **Add**, then select it.
8. **Branches to build** → `*/main`.
9. **Script Path** → `jenkins/Jenkinsfile.infra`.
10. **Save**.

Don't trigger this one yet — Phase 6 covers running it for the first time, since the approval-gate step needs explaining before you hit it live.

### Step 5.3 — Create the deploy pipeline job

*Why:* Content changes are low-risk and high-frequency; requiring manual approval for every copy edit would defeat the purpose of continuous delivery. This pipeline runs unattended, which is exactly why its credential (Step 5.1b) is deliberately the narrower of the two.

1. Jenkins dashboard → **New Item** → name `site-deploy` → **Pipeline** → **OK**.
2. Steps 4–9 identical to Step 5.2 above, except **Script Path** → `jenkins/Jenkinsfile.deploy`.
3. Before saving, check the box **This project is parameterized**.
4. Click **Add Parameter → String Parameter** three times, filling in:

   | Name | Default Value |
   |---|---|
   | `SITE_BUCKET` | your `terraform output site_bucket_name` value |
   | `CLOUDFRONT_DISTRIBUTION_ID` | your `terraform output cloudfront_distribution_id` value |
   | `SITE_DOMAIN` | your real domain, matching `domain_name` in `terraform.tfvars` |

   *Why default values specifically:* a webhook-triggered build has no human present to fill in a form — Jenkins uses each parameter's default value automatically in that case. This is what makes the pipeline actually unattended (see Appendix D for what these three values feed into).
5. **Save**.

### Step 5.4 — Connect the GitHub webhook

*Why:* Without a webhook, Jenkins only knows about new commits when someone manually triggers a build or a polling interval elapses — a webhook makes deploys near-instant and event-driven rather than polled.

**On the `site-deploy` job:**
1. Open the job → **Configure**.
2. **Build Triggers** section → check **GitHub hook trigger for GITScm polling**.
3. **Save**.

*(Leave this unchecked on `site-infra` — that one stays manually triggered on purpose, per Step 5.2's "why".)*

**On GitHub:**
1. Your repo → **Settings → Webhooks → Add webhook**.
2. **Payload URL** → `https://<your-jenkins-domain>/github-webhook/` (the trailing slash matters; this exact path is provided by the GitHub plugin, not something you choose).
3. **Content type** → `application/json`.
4. **Which events** → **Just the push event.**
5. Confirm **Active** is checked → **Add webhook**.

⚠️ This only works if GitHub can reach your Jenkins server over the internet. If Jenkins is running on your laptop or an internal-only network, the webhook will fail silently (GitHub will show a red X in the webhook's **Recent Deliveries** tab) — you'd need Jenkins on a publicly reachable host, or a tunnel like `ngrok`, for this specific step to function. Manual builds (`Build Now`) work regardless.

### Step 5.5 — Understand what each pipeline actually does

*Why (learning):* `Jenkinsfile.deploy` first renders `public/` into `build/`, substituting the real domain for the `__SITE_DOMAIN__` token (Appendix D), then runs `aws s3 sync build/ s3://<bucket> --delete`, which makes the bucket's contents exactly match that rendered output (including deleting files removed from the repo), then issues a CloudFront invalidation for `/*` so cached edge copies are refreshed. `Jenkinsfile.infra` runs `terraform plan`, saves the plan artifact, pauses on an `input` step, and only runs `terraform apply` against that exact saved plan if approved — this guarantees what gets approved is exactly what gets applied, with no drift in between.

---

## Phase 6 — Verification & Go-Live

**Exit condition:** confidence that the pipeline works end-to-end before relying on it for real changes.

### Step 6.1 — Run the infra pipeline for the first time, and understand the approval gate

*Why:* This is the first time you'll see `Jenkinsfile.infra`'s pause-for-approval behavior in action — worth doing deliberately once, watching what happens, rather than discovering it mid-emergency later.

1. Jenkins dashboard → `site-infra` → **Build with Parameters** (not "Build Now" — this job has a parameter, so Jenkins shows the parameterized form instead).
2. **ACTION** dropdown → choose `plan` for this first run. Click **Build**.
3. Click the build number that appears (e.g. `#1`) in the build history on the left → **Console Output** to watch it run.
4. It'll run `terraform init`, `fmt -check`, `validate`, and `plan`, then stop — the `apply`/`destroy` stages are skipped entirely when `ACTION=plan`, by design (see the `when` conditions in `Jenkinsfile.infra`).
5. Read the plan output in the console. If it matches what you'd expect (no changes, since you already applied by hand in Phase 3), you're ready to trust this pipeline for real changes later.

*If you ever do need to apply through Jenkins* (Phase 7, Step 7.2): choose `ACTION=apply` instead. The build will run `plan`, then reach an **Approval** stage and pause — the job's status shows as running, but nothing happens until a human acts. Open the build → you'll see a **Paused for Input** message with **Proceed** and **Abort** links (in older Jenkins UI themes this appears as a blue "Proceed" button on the build's page). Read the plan in the console output first, then click **Proceed** only if it's what you expect.

### Step 6.2 — Smoke test the deploy pipeline

*Why:* Validates the full chain (GitHub → webhook → Jenkins → S3 → CloudFront) with a low-risk change before trusting it for real content.

1. Edit `public/index.html` — a trivial, visible change (e.g. a sentence in the hero section).
2. ```bash
   git add public/index.html
   git commit -m "test: smoke test deploy pipeline"
   git push
   ```
3. Within a few seconds, Jenkins dashboard → `site-deploy` should show a new build starting on its own (if it doesn't, check GitHub's webhook **Recent Deliveries** tab for a red X, and re-check Step 5.4).
4. Click the running build → **Console Output** — watch it move through **Render Domain Placeholders**, **Sync to S3**, **Invalidate CloudFront Cache**.
5. Once it shows `Finished: SUCCESS`, load `https://<your-domain>` in a private/incognito browser window (to avoid your own browser cache masking the result) and confirm your edit is visible.

### Step 6.3 — Confirm cache invalidation behavior

*Why (learning):* CloudFront caches responses at edge locations; without invalidation, a deployed change can be invisible to users for the cache TTL (`max-age=300` in this setup, i.e. up to 5 minutes) even after the origin has the new file. The invalidation step in Step 5.5 exists specifically to bypass this — Step 6.2 just proved it works.

### Step 6.4 — Define a rollback strategy

*Why:* Deploys should be reversible without a Terraform run. Because S3 versioning is enabled (`terraform/environments/prod/main.tf`), reverting content is a Git revert followed by the normal deploy pipeline — not a manual S3 console operation.

```bash
git revert <bad-commit-sha>
git push
```
This triggers `site-deploy` exactly like any other push — no special "rollback mode" needed, because a revert commit is just another ordinary commit to the pipeline.

---

## Phase 7 — Operations & Maintenance

### Step 7.1 — Routine content changes

*Why:* This is the steady-state loop the whole pipeline was built for — no manual AWS interaction, no Jenkins UI clicking, required.

Edit `public/`, open a PR, merge to `main`, `site-deploy` runs automatically. Check Jenkins → `site-deploy` → build history if you want to confirm it ran, but you don't need to — that's the point.

### Step 7.2 — Infrastructure changes

*Why:* Same discipline as Step 3.4/6.1 — plan reviewed by a human, apply is explicit, never automatic.

1. Edit `terraform/**`, open a PR, merge to `main`.
2. Jenkins dashboard → `site-infra` → **Build with Parameters** → **ACTION** = `plan` first, always — even if you're confident, this costs nothing and catches mistakes before they're irreversible.
3. Read the console output plan.
4. If it's what you expect, run again with **ACTION** = `apply`, and click **Proceed** at the approval gate (Step 6.1) after re-reading the plan one more time in that run's own console output.

### Step 7.3 — Certificate renewal

*Why (learning):* ACM auto-renews certificates it manages, provided the DNS validation records from Phase 3, Step 3.1 remain in place — do not remove those CNAMEs after initial validation. This is true regardless of whether the certificate was Terraform-managed or console-created by hand, as this one is: renewal is an ACM behavior tied to the certificate itself, not to whoever requested it. There is no recurring manual step here as long as the records stay published.

### Step 7.4 — Adding another domain alias later

*Why:* This is the exact sequence for going from apex-only to apex+`www` (or adding any further alias) once your site is already live and stable — deliberately the same mechanism as Step 3.1, just at a calmer moment instead of blocking your first deploy.

1. In the ACM console, request a **new** certificate covering both the existing domain(s) and the new one — ACM certificates can't have names added after issuance, so this is a new certificate, not an edit to the old one.
2. Validate it via DNS exactly as in Step 3.1 — note that even the *existing* domain's validation record will be different for this new certificate; don't reuse the old CNAME.
3. Update `subject_alternative_names` and `acm_certificate_arn` in `terraform.tfvars` to the new list and new ARN.
4. `terraform plan` — expect `aws_cloudfront_distribution.site` to update in place (its `aliases` and `viewer_certificate` change), not be destroyed and recreated.
5. `terraform apply`.
6. Add the new alias's routing CNAME in Namecheap (Phase 4, Step 4.1 pattern) pointing at the same `cloudfront_domain_name` as before — it doesn't change.
7. Once everything is confirmed working, go back to the ACM console and delete the old, now-superseded certificate — it's no longer referenced by anything.

### Step 7.5 — Teardown

*Why:* Complete, ordered removal avoids leaving orphaned billable resources (CloudFront distributions in particular take time to disable before they can be deleted, and Terraform handles that ordering for you).

```bash
cd terraform/environments/prod
terraform destroy
# then, only if permanently decommissioning the project:
cd ../../bootstrap
terraform destroy
```

Also: delete the ACM certificate manually in the console (Terraform never created it, so `terraform destroy` won't touch it), remove the DNS records added in Phase 3/4 from Namecheap, and, if you're fully decommissioning: delete the `site-infra` and `site-deploy` Jenkins jobs (job page → **Delete Pipeline** in the left sidebar), remove the GitHub webhook (repo **Settings → Webhooks** → the webhook's **Delete** button), and deactivate the two IAM users from Step 5.1 (IAM console → **Users** → select each → **Delete**).

---

## Appendix A — Troubleshooting

| Symptom | Likely cause | Reference |
|---|---|---|
| ACM certificate stuck at `Pending validation` in the console for 20+ minutes | A DNS record is missing, mistyped, or belongs to a different (older) certificate | Phase 3, Step 3.1 |
| A pasted hostname/command contains `[`, `]`, or `(https://...)` that you didn't type | A clipboard tool or browser extension silently converted plain text to a markdown link on copy | Top of this document |
| `Error: creating S3 Bucket ... BucketAlreadyOwnedByYou` | `site_bucket_name` is the same as `state_bucket_name` | Phase 2, Step 2.2 / Phase 3, Step 3.3 |
| `PermanentRedirect`, `StatusCode: 301` reading a bucket's versioning/encryption/public-access-block | `aws_region` in `terraform.tfvars` doesn't match the region the bucket actually lives in | Phase 2, Step 2.3 |
| `Error: failed to upload state ... dial tcp ... i/o timeout`, followed by `the state has been written to the file "errored.tfstate"` | A network/DNS blip on your machine during `apply`, not an AWS-side problem | Phase 3, Step 3.5 |
| CloudFront rejects the certificate ARN at apply time | `acm_certificate_arn` doesn't match `domain_name`/`subject_alternative_names` exactly, or the cert isn't `ISSUED` yet | Phase 3, Step 3.3 |
| `403` from CloudFront | Bucket policy / OAC misconfigured, or object doesn't exist at that path | `terraform/environments/prod/main.tf` |
| Deployed content not visible | CloudFront cache not invalidated | Phase 6, Step 6.3 |
| `terraform init` backend error | `backend-prod.hcl` values don't match the bootstrap stack's outputs | Phase 3, Step 3.2 |
| Two `terraform apply` runs conflict | Working as intended — the S3 backend's native lockfile is blocking concurrent state writes; wait for the other run to finish | Phase 3, Step 3.2 |
| `Warning: Deprecated Parameter ... dynamodb_table` | Cosmetic only if your backend still uses `dynamodb_table` — migrate to `use_lockfile = true` when convenient, not urgent | Phase 3, Step 3.2 |

## Appendix B — Recovery Playbook

These are the specific recovery sequences for the failure modes above that need more than a one-line fix. Each is written as "if you're here, do this" rather than theory.

**ACM certificate stuck pending, and you suspect a bad DNS record:**
1. Go to the certificate's page in the ACM console — read the exact **CNAME name**/**CNAME value** it's expecting, don't rely on memory or an old copy of these values.
2. Go to Namecheap Advanced DNS — *read* (don't copy) the corresponding row's Host/Value directly off the screen.
3. Compare the two by eye, character by character, particularly checking for a missing trailing dot on the Value, an extra domain suffix on the Host, or stray bracket characters.
4. Fix the specific field that's wrong by clicking directly into Namecheap's form and retyping it there — don't paste from anywhere else.
5. Wait for the ACM console's own status to update — no `apply`, no `nslookup` needed for this check.

**State forked after a failed state upload (`errored.tfstate` exists):**
```bash
# 1. confirm network is actually stable again
nslookup google.com

# 2. push the recovered state back to the real backend
terraform state push errored.tfstate

# 3. confirm it landed cleanly
terraform plan
```
Do not run a second `apply` before step 2 — that's what actually forks the state into two disagreeing histories.

**Bucket name collision (`BucketAlreadyOwnedByYou`) after an otherwise-successful apply:**
```bash
# edit terraform.tfvars so site_bucket_name is unique and different
# from state_bucket_name, then:
terraform plan
```
The bucket resource under the wrong name never actually succeeded, so there's nothing to destroy — the plan should simply show the bucket being created under the corrected name.

**When state is confusing enough that you can't tell what's real — full reset:**

This is a legitimate strategy for `terraform/environments/prod` specifically (not the bootstrap stack, which holds your state backend itself) when you've hit multiple compounding errors and no longer trust what's in state:
```bash
cd terraform/environments/prod
terraform destroy
terraform apply
```
This is safe because everything Terraform manages in this stack is reproducible from code — nothing here holds data you'd lose (the site bucket has versioning on, but content is redeployed by Jenkins anyway). Your ACM certificate is unaffected either way, since Terraform never touches it — you don't need to redo Step 3.1 as part of this reset.

## Appendix C — Security Notes

- No long-lived AWS credentials are required if Jenkins runs on an EC2 instance profile — prefer this over static access keys.
- The S3 site bucket is never public; verify this by attempting a direct `https://<bucket>.s3.amazonaws.com/index.html` request — it should be denied.
- Terraform state contains resource metadata (ARNs, bucket names) but not application secrets in this stack — no additional state encryption beyond SSE-S3 (already configured) is required here.
- Because ACM certificates are created manually and referenced only by ARN, Terraform's own IAM credentials never need ACM permissions at all (Phase 5, Step 5.1a) — one fewer thing a leaked Terraform credential could do.

## Appendix D — Site Content (CloudPath Portfolio)

`public/` contains a complete static portfolio site — plain HTML/CSS/JS, no build tooling, no framework, no backend. It was supplied as a finished design and integrated into this repo as-is, with one change: every hardcoded reference to a domain (`<link rel="canonical">`, Open Graph/Twitter meta tags, JSON-LD, `robots.txt`, `sitemap.xml`) was replaced with the literal token `__SITE_DOMAIN__`.

*Why:* hardcoding a domain into the source would mean editing ~10 files by hand every time the site moves (staging vs. production, or a future domain change). Instead, the token is substituted automatically in the deploy pipeline's **Render Domain Placeholders** stage (Phase 5, Step 5.3), using the `SITE_DOMAIN` Jenkins environment variable. `public/` itself always stays domain-agnostic and portable; only the rendered `build/` output (gitignored, regenerated on every deploy) contains the real domain.

**Before your first deploy**, two things need your input — neither is infrastructure, both are content:

| Item | Where | Current placeholder |
|---|---|---|
| Contact email | `assets/js/main.js`, `assets/js/navigation.js` | `hello@cloudpath.dev` |
| Name / bio / resume | `index.html`, `about.html`, `resume.html`, `assets/resume.pdf` | sample content |

Projects, blog posts, and certifications are data-driven — edit the arrays at the top of `assets/js/projects.js` / `assets/js/blog.js`, and the cards in `certifications.html`. The `data/*.json` files are a portable mirror of the same content, not the live source — see **[PORTFOLIO_DESIGN_NOTES.md](PORTFOLIO_DESIGN_NOTES.md)** for the full content-editing guide and design tokens (fonts, colors, layout breakpoints).

One structural tradeoff worth knowing: `project-details.html` and `blog-post.html` render their content client-side from a `?id=`/`?slug=` query parameter, so each project/post doesn't have its own static HTML file or unique URL path. This keeps the file count small, but search engines that don't execute JavaScript won't index individual project/post content. If per-project SEO matters, the next step is pre-rendering one static file per item from the same data — out of scope for this infrastructure setup, but worth flagging since it affects the `sitemap.xml` entries already present for each `?id=`/`?slug=` value.

## Appendix E — Cost Considerations

- S3, CloudFront, and ACM are pay-as-you-go with no fixed minimum; a low-traffic static site typically costs low single-digit USD/month. ACM certificates themselves are free regardless of whether Terraform or the console requests them.
- DynamoDB (created in `terraform/bootstrap/main.tf`) is legacy/optional — `terraform/environments/prod` locks natively through S3 and doesn't use it. Left in place it's configured `PAY_PER_REQUEST` with no items, so it costs effectively nothing, but it's safe to remove for a new project built from this template.
- CloudFront `price_class` is set to `PriceClass_100` (`terraform/environments/prod/main.tf`), serving from US/Canada/Europe edge locations only — the cheapest tier; widen this if you have a global audience.
