# Static Site on AWS — S3 + CloudFront + ACM

Stack: Git · GitHub · Jenkins · Terraform · S3 · CloudFront · ACM.

Full deployment runbook, phase-by-phase, with the reasoning behind each step: **[docs/DEPLOYMENT_GUIDE.md](docs/DEPLOYMENT_GUIDE.md)**.

## Repo layout

```
.
├── public/                        # CloudPath portfolio site (HTML/CSS/JS, no build step)
│   ├── assets/{css,js,images}/
│   ├── data/                      # portable JSON mirror of projects/blog/certs
│   └── *.html                     # domain refs use __SITE_DOMAIN__ (rendered at deploy time)
├── terraform/
│   ├── bootstrap/                 # one-time: state bucket + lock table
│   └── environments/
│       └── prod/                  # all resources defined directly here (no module layer)
├── jenkins/
│   ├── Jenkinsfile.infra          # terraform plan → approve → apply
│   └── Jenkinsfile.deploy         # renders __SITE_DOMAIN__ → s3 sync → cloudfront invalidation
└── docs/
    ├── DEPLOYMENT_GUIDE.md        # full phased runbook
    └── PORTFOLIO_DESIGN_NOTES.md  # content-editing guide, design tokens
```

## Before you deploy

Two placeholders in `public/` need your real info — contact email (currently `hello@cloudpath.dev`, in `assets/js/main.js` and `assets/js/navigation.js`) and name/bio/resume content (`index.html`, `about.html`, `resume.html`, `assets/resume.pdf`). Everything else (domain in canonical/OG tags, `robots.txt`, `sitemap.xml`) is templated as `__SITE_DOMAIN__` and filled in automatically by the deploy pipeline — see `docs/DEPLOYMENT_GUIDE.md` Appendix D.

## Quickstart

```bash
# Phase 2 — bootstrap the Terraform backend (once)
cd terraform/bootstrap && terraform init && terraform apply

# Phase 3, Step 3.1 — create + DNS-validate your ACM certificate manually
# in the AWS console first (see docs/DEPLOYMENT_GUIDE.md) — Terraform
# doesn't create certificates in this project, it just references one by ARN

# Phase 3, Steps 3.2+ — provision core infra
cd terraform/environments/prod
terraform init -backend-config=backend-prod.hcl
# set acm_certificate_arn (and the rest) in terraform.tfvars first
terraform apply

# Phase 4 — point domain at CloudFront (manual, in Namecheap)
terraform output cloudfront_domain_name

# Phase 5 — wire up Jenkins (site-infra, site-deploy jobs)
```

See `docs/DEPLOYMENT_GUIDE.md` for the full explanation of each step, troubleshooting, security notes, and teardown.
