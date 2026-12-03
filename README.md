# EA Foods DevOps take-home

Two small services on AWS ECS Fargate behind an HTTPS load balancer, with a MySQL database, Terraform for everything, and a GitHub Actions pipeline that deploys to staging and then, after a manual approval, to production.

| Service | Stack | Endpoints |
|---|---|---|
| `orders-api` | Python 3.12, Django, gunicorn | `GET /health`, `GET /orders` (reads MySQL) |
| `notify-svc` | Node.js 22, pino | `GET /health`, `GET /notify` (logs one JSON line per request) |

Status, stated plainly:
- Terraform validates and plans cleanly for both environments (plan output in `docs/`), and every check in `.github/workflows/checks.yml` passes.
- The deploy, rollback, restore and teardown procedures in `RUNBOOK.md` match the code and scripts in this repository.
- Not covered: multi-AZ failover timing and restores of production-sized databases.

## Architecture

```
                        Internet
                           |
                  Route 53 alias record
                           |
              +------------v-------------+
              |  ALB (public subnets)    |  80 -> 301 to 443
              |  ACM certificate, TLS1.3 |  443: /orders*  /notify*  else 404here
              +------+-------------+-----+
                     |             |
        /orders*     |             |   /notify*
          +----------v--+       +--v-----------+
          | orders-api  |       | notify-svc   |      ECS Fargate tasks,
          | port 8000   |       | port 3000    |      private subnets, 2 AZs
          +------+------+       +--------------+
                 | 3306 (TLS)
          +------v------+
          | RDS MySQL   |   private subnets, not public, encrypted,
          | 8.4         |   automated backups + point-in-time restore
          +-------------+

  Private subnets reach ECR, Secrets Manager and CloudWatch through NAT
  gateways (S3 through a free gateway endpoint). Alarms -> SNS topic -> e-mail.
```

One VPC per environment (staging `10.10.0.0/16`, production `10.20.0.0/16`), two public and two private subnets across two AZs.

## Repository layout

```
apps/orders-api      Django service, Dockerfile, tests
apps/notify-svc      Node service, Dockerfile, tests
docker-compose.yml   Both services plus MySQL for local use
infra/               Terraform root (network, ALB, DNS, RDS, ECS, alarms)
infra/modules/ecs-service   One ECS service: IAM, SG, target group, task, alarms
infra/envs/          staging and production tfvars and backend config
infra/bootstrap/     One-time: state bucket, ECR, GitHub OIDC roles and the permissions boundary
scripts/             ops.sh (every operation), tf.sh, run-migrations.sh, smoke-test.sh, plan-offline.sh, estimate-cost.py (+ prices)
.github/workflows/   GitHub Actions: checks, pull-request, deploy, rollback, status page, security scan
RUNBOOK.md           Restore the database, roll back a release, credentials and rotation, teardown, looking at data
.pre-commit-config.yaml   Local hooks: formatting, linting, secret scan, no unicode dashes
incidents/           Incident process and templates (log, review, status updates)
status/              Status page incidents file (the page is built by scripts/status-check.py)
docs/plan-*.txt      Offline terraform plan output
```

## Run locally

Needs Docker. No AWS account.

```
make up      # creates .env with random passwords, builds, starts mysql + both services
make smoke   # curls all four endpoints
make test    # Django tests (against real MySQL) and Node tests
make lint    # ruff check and format check
make down    # stop and delete the local database volume
```

Defaults are ports 8000 and 3000. If those are busy, change `ORDERS_API_PORT` and `NOTIFY_SVC_PORT` in `.env`.

Optional git hooks that run the same fast checks before every commit (needs `pip install pre-commit` and Docker):

```
pre-commit install
pre-commit run --all-files
```

| Hook | Catches |
|---|---|
| trailing whitespace, end of file, YAML and JSON syntax, merge conflict markers, large files | broken or noisy files |
| detect-private-key, gitleaks | credentials committed by mistake |
| ruff check and ruff format | Python lint and formatting (same version as CI) |
| terraform fmt | unformatted Terraform |
| actionlint | workflow syntax and expression errors |
| hadolint | Dockerfile problems (DL3008, apt version pinning, is ignored: pinning Debian package versions breaks builds when the mirror moves on) |
| no en or em dashes | the repository's writing style |

Hooks can be skipped with `--no-verify`, so CI runs the same hooks plus a gitleaks scan of the full history (`checks.yml`, job `hooks`).

## Deploy

Optional. Reviewing this repository needs no accounts: Docker for "Run locally", and the offline plans in `docs/` (regenerate them with `scripts/plan-offline.sh staging`) for the infrastructure. These steps are for anyone who wants to run it in their own AWS account.

You need AWS admin credentials in the terminal, the GitHub CLI (`gh`) logged in, Terraform 1.11 or newer, `jq`, and a Route 53 hosted zone you control. The zone name is the only value you choose: staging is served at `staging.<zone>` and production at `api.<zone>`. Run everything from the repository root. `scripts/ops.sh help` lists every command. RUNBOOK sections 2 to 4 have the same steps as a checklist, plus releasing from a laptop when the pipeline is unavailable (`scripts/ops.sh push` and `release`).

```
gh repo create ea-foods-devops-assignment --public --source . --push
scripts/ops.sh bootstrap
scripts/ops.sh setup your-route53-zone-name
scripts/ops.sh deploy
scripts/ops.sh approve production
```

1. **Put the code on GitHub** (skip if it is already there). This first push runs the checks only, because the AWS variables are not set yet.
2. **`bootstrap`** applies `infra/bootstrap` once: the Terraform state bucket (`eafoods-tfstate-<account id>`), the two ECR repositories, and the GitHub OIDC trust for this repository:
   - the OIDC provider for `https://token.actions.githubusercontent.com` (audience `sts.amazonaws.com`);
   - `eafoods-ci-plan`: read only, trusted only for pull requests;
   - `eafoods-ci-deploy`: trusted only for `main` and the `staging` and `production` environments;
   - `eafoods-workload-boundary`: the permissions boundary every pipeline-created role must carry.

   Repositories created after 15 July 2026 send GitHub's immutable subject format, which includes the owner and repository ids (for example `repo:<owner>@<owner-id>/<repo>@<repo-id>:environment:production`). The trust policy accepts both formats.
3. **`setup`** configures the GitHub repository. Add an e-mail address as a third argument if you want alarm e-mails. It sets these Actions variables (none are secrets):

   | Variable | Value |
   |---|---|
   | `AWS_ACCOUNT_ID`, `AWS_REGION`, `TF_STATE_BUCKET` | from the AWS session and the bootstrap (region defaults to `eu-west-1`, see "Region choice") |
   | `AWS_ROLE_ARN_PLAN`, `AWS_ROLE_ARN_DEPLOY` | the two CI roles from the bootstrap |
   | `STAGING_DOMAIN_NAME`, `STAGING_ROUTE53_ZONE_ID` | `staging.<zone>` and the zone id |
   | `PRODUCTION_DOMAIN_NAME`, `PRODUCTION_ROUTE53_ZONE_ID` | `api.<zone>` and the zone id |
   | `STAGING_ALARM_EMAIL`, `PRODUCTION_ALARM_EMAIL` | the optional e-mail |
   | `STATUS_TARGETS` | the staging endpoints for the status page |

   It also creates the `staging` and `production` environments (deployments from `main` only, and you as **required reviewer** on production, which is the manual approval), sets the default branch to `main`, and turns on GitHub Pages with GitHub Actions as the source. On the free GitHub plan, required reviewers only work in public repositories. It is safe to run again.
4. **`deploy`** starts the pipeline on `main` and follows it until staging is deployed and production is waiting for approval (about 20 minutes, mostly the database).
5. **`approve production`** approves it and follows production to the end (about 25 minutes, multi-AZ database). You can also approve in the browser: Actions, the run, Review deployments.

After that, every merge to `main` deploys the same way. Day-to-day operations (rollback, restore, rotation, teardown) are one command each, described in `RUNBOOK.md`.

The workflows:

| Workflow | Trigger | What it does |
|---|---|---|
| `checks.yml` | Called by the others | Python lint and tests (MySQL service container), Node tests, `terraform fmt` and `validate`, Trivy |
| `pull-request.yml` | Pull request | Checks, image builds, `terraform plan` for both environments (skipped for pull requests from forks, which have no AWS access) |
| `deploy.yml` | Push to `main`, or run by hand | Checks, build and push images tagged with the first 12 characters of the commit SHA, `terraform apply` to staging, migration task, smoke test, then **manual approval**, then the same for production |
| `rollback.yml` | Run by hand | Inputs: environment and a previous image tag. Applies that tag and smoke tests |
| `status.yml` | Every 15 minutes | Builds the status page |
| `security-scan.yml` | Push to `main`, pull requests, or by hand | Runs Trivy (HIGH and CRITICAL) and Checkov, uploads both as SARIF to the repository's Security tab (Code scanning), and fails on any Checkov finding that is not skipped in code with a reason |

Deploys to one environment never run in parallel, because two applies on one state would collide. GitHub keeps at most one waiting run per concurrency group: a newer run replaces an older waiting one, so the latest commit is the one that deploys next. Third party actions are pinned by major version; pinning to a commit SHA is stricter and listed under more time. Without the AWS variables (before `setup`), the image push, deploy and plan jobs are skipped and only the checks run.

The logic lives in `scripts/`, not in the workflow files, so every step can also be run and tested from a laptop.

Terraform is the only thing that changes the running service. A deploy is an apply with a new image tag, so infrastructure and application stay in one reviewed history.

Rollback is described in `RUNBOOK.md`.

### Staging and production from one codebase

The same Terraform runs for both. `infra/envs/staging.tfvars` and `production.tfvars` set size and resilience, and each environment has its own state file.

| Setting | Staging | Production |
|---|---|---|
| NAT gateways | 1 | 2 (one per AZ) |
| Tasks per service | 1 | 2 |
| Task size | 0.25 vCPU / 512 MB | 0.5 vCPU / 1 GB |
| RDS | `db.t4g.micro`, single AZ, 20 GB | `db.t4g.small`, multi-AZ, 50 GB |
| Backup retention | 7 days | 14 days |
| Deletion protection, final snapshot | off | on |
| Log retention | 14 days | 90 days |

## Security choices

- Tasks run in private subnets with no public IP. Only the ALB is public.
- Security groups reference each other, not CIDR ranges: the ALB reaches each service port, only `orders-api` reaches MySQL on 3306, and nothing else is allowed in.
- `orders-api` connects to MySQL as a least-privilege user (`SELECT, INSERT, UPDATE, DELETE` on its own database, TLS required). The migration task creates that user (`manage.py ensure_app_user`) using the admin credentials.
- Secrets Manager rotates the app user's password every 30 days with the AWS multi-user rotation function, which runs in the private subnets. The admin password is managed and rotated by RDS and is not in Terraform state. Only the migration task can read it.
- All credentials are injected by ECS at task start. They are not in the task definition, the image, the repository or the plan output. The Django secret key is generated by Terraform and stored in Secrets Manager, so it is in the state file (encrypted, private bucket).
- The pipeline has no stored AWS keys. GitHub OIDC tokens are exchanged for one-hour credentials. The plan role is AWS `ReadOnlyAccess` plus reading this project's secrets, which Terraform needs to refresh secret versions. The deploy role is `PowerUserAccess`, which excludes IAM, plus a narrow IAM policy:
  - it can only create or change roles named for this project (`eafoods-staging-*`, `eafoods-production-*`, `serverlessrepo-eafoods-*`);
  - every such role must carry the `eafoods-workload-boundary` permissions boundary (`iam:PermissionsBoundary` condition), so a pipeline-created role can never exceed ECR pull, logs, secret read and rotation, KMS decrypt, Lambda networking and RDS describe;
  - it cannot touch the CI roles or the boundary policy, and cannot remove a boundary.
- Each service has its own execution role scoped to its own ECR repository, log group and secrets. The migration task has a separate role that can also read the admin secret. The task roles have no permissions because the apps call no AWS APIs.
- RDS is encrypted, not publicly accessible, and refuses non-TLS connections (`require_secure_transport`). The app connects with `ssl_mode=REQUIRED`.
- Containers run as a non-root user. `notify-svc` also has a read-only root filesystem.
- ALB: TLS 1.3 policy, HTTP redirects to HTTPS, invalid headers dropped.
- ECR tags are immutable and images are scanned on push. CI runs Trivy on the Terraform and fails on HIGH or CRITICAL findings, with three accepted exceptions (listed under "Accepted scan findings").
- CI uses OIDC, so there are no long-lived AWS keys.

### Accepted scan findings

- `AWS-0104`, open egress on the task security groups: tasks need outbound HTTPS to ECR, Secrets Manager and CloudWatch through the NAT gateway, and AWS endpoint addresses are not stable. Interface VPC endpoints would remove the need, at extra cost.
- `AWS-0053`, public load balancer: it is the public entry point. Only ports 80 (redirect) and 443 are open.
- `AWS-0132`, state bucket encryption uses the AWS managed KMS key instead of a customer managed key.

## Monitoring and alerting

Both services log to CloudWatch (`/ecs/<env>-<service>`). The database exports its error and slow query logs to log groups that Terraform creates first, so retention applies from the first log line.

### Alarm severities

Alarm names carry their severity, and each severity has its own SNS topic (`eafoods-<env>-p1` to `p4`, encrypted with a customer managed key). Route topics to different places: page for P1 and P2, ticket for P3, chat for P4.

| Severity | Meaning | Response | Alarms |
|---|---|---|---|
| P1 | Customer impact | Page now | No healthy targets for a service (down). 5xx above 5% of requests for 10 minutes (ignored below 20 requests per 5 minutes) |
| P2 | Degraded | Within the hour | Any unhealthy target for 3 minutes. Database free storage under 2 GiB |
| P3 | Warning | Ticket, within a working day | Task CPU above 80% for 10 minutes despite autoscaling. p95 response time above 1 second. Database CPU above 80%. Database connections above 80 |
| P4 | Information | Read when convenient | ECS deployment started, completed or failed (EventBridge rule) |

Setting `alarm_email` subscribes one address to all four topics. In a real setup P1 and P2 would use a paging service subscribed over HTTPS. That integration is not built here, connect your own.

### Dashboard and saved queries

- One CloudWatch dashboard per environment (`eafoods-<env>`): alarm status, requests and errors, p95 latency per service, healthy and unhealthy targets, task CPU and memory, database CPU, connections, free storage, memory and latency, and a table of the latest errors.
- Saved CloudWatch Logs Insights queries, prefixed with the environment name: errors in both services, orders-api responses by status over time, orders-api 4xx and 5xx requests, Python tracebacks, notify-svc requests by path, latest notify-svc requests, container starts and shutdowns, database slow queries, database errors.
- `RUNBOOK.md` says which dashboard widget and which saved query to open for each alarm.

### Reliability and scaling

- Two AZs for everything. Production runs two tasks per service and a multi-AZ database. Staging runs one of each to save money.
- Rolling deploys keep 100% of capacity (min healthy 100%, max 200%). The deployment circuit breaker rolls a failing release back.
- Autoscaling on average CPU (target 60%): floor is `desired_count`, ceiling is `*_max_count` in the tfvars (production 6 per service, staging 2). Scale out waits 60 seconds, scale in waits 5 minutes.
- Slow requests, not only errors, raise an alarm (p95 latency).

### Backups and disaster recovery

| | Staging | Production |
|---|---|---|
| Recovery point objective | Up to the last 5 minutes (point-in-time restore) | Same |
| Retention | 7 days | 14 days |
| Single instance failure | Recreated, short outage | Multi-AZ failover, typically 1 to 2 minutes (AWS figure) |
| AZ failure | Outage until tasks and database are recreated | Second AZ keeps serving |
| Region failure | Rebuild from code, data is lost | Rebuild from code, data is lost |

A point-in-time restore of a 20 GB database takes about 7 minutes to reach the chosen second and about 11 minutes until it is usable, plus about 5 minutes for the cutover. Larger databases take longer. The multi-AZ failover time is AWS's published figure. Surviving a region failure needs a cross-region backup copy and a second stack, which is listed under more time.

### Why these backup retention periods

RDS automated backups also give point-in-time restore anywhere in the window. Production keeps 14 days: long enough to notice slow problems such as a bad migration or a data bug that nobody saw over a weekend or a holiday, and the cost is small because RDS includes backup storage up to the size of the provisioned database. Staging keeps 7 days because its data can be recreated. RDS allows up to 35 days; I would raise production if the business needs a longer recovery window.

## Auditing without deploying

| Question | How, with no AWS account | Result in this repo |
|---|---|---|
| What would be created? | `make plan-staging plan-production` (offline plan) | 113 resources in staging, 115 in production, saved in `docs/` |
| What would it cost? | `make cost`, which reads `infra/envs/*.tfvars` and `scripts/prices.eu-west-1.json` (prices read from the AWS Pricing API). `--peak` assumes autoscaling at its ceiling | See the table below |
| Is the Terraform secure? | `make audit` runs Trivy and Checkov in containers | Trivy: no HIGH or CRITICAL findings except three accepted. Checkov: 351 passed, 0 failed, 30 skipped, each with its reason in the code, triaged below |
| Are the images safe? | Hadolint on the Dockerfiles, `docker scout` or Trivy image scan in CI | Hadolint reports only unpinned apt packages |
| Does the config match the code? | `terraform validate`, `terraform fmt -check` | Pass |

Industry tools that do the same: Infracost for cost from a plan (needs a free API key, not used here), Checkov and tfsec for policy, Open Policy Agent for custom rules on `terraform show -json`. After deployment: AWS Config, Security Hub, Trusted Advisor, Cost Explorer budgets, and a scheduled `terraform plan -detailed-exitcode` to detect drift.

### Why not an AWS emulator

Since March 2026 LocalStack needs an account and auth token. Its free plan is for non-commercial use and has no ECS, RDS, load balancer, Application Auto Scaling or IAM enforcement; the Serverless Application Repository is only in the most expensive plan (https://docs.localstack.cloud/aws/licensing/). moto is free but only mocks the APIs and does not validate request bodies such as a CloudWatch dashboard definition. The failure modes that matter most here (CloudWatch validating the dashboard, ECS refusing inactive task definitions, restore behaviour, permissions boundaries, secret rotation, deploy timings and cost) only show up in real AWS. The useful offline addition is `terraform test` with assertions, for example that every dashboard metric row is a list. The approach is offline checks on every change and a short real deploy, destroyed afterwards, when infrastructure changes.

### Checkov findings, triaged
Each accepted finding is skipped next to its resource with `#checkov:skip=<id>:<reason>`, so `make audit` and CI pass, the reason lives with the code, and any new finding fails the build. On GitHub the skips appear under Security, Code scanning as dismissed alerts with the same reason.

- Accepted by design: the permissions boundary uses `*` resources (CKV_AWS_108, 111, 356) because a boundary is a ceiling on actions; the role policies under it scope the resources. HTTP between the ALB and tasks (TLS ends at the ALB), port 80 open only to redirect, no deletion protection on the staging ALB and database, KMS key policy using `*` (standard for key policies).
- Cost trade-offs, not enabled: Container Insights, enhanced monitoring, Performance Insights, VPC flow logs, ALB access logs, WAF, customer managed keys for logs, ECR and Secrets Manager.
- Left for later: IAM database authentication, state bucket access logging, replication and event notifications.
- Not applicable: rotation of the Django secret key (the app has no sessions or signed data), and the rotation function's security group (attached through the CloudFormation stack, which Checkov cannot see).

All of these are on the "more time" list.

## Estimated monthly cost

Produced by `make cost`. List prices for `eu-west-1`, on demand, read from the AWS Pricing API in November 2026, 730 hours a month. Traffic assumptions are guesses for a small internal system, not measurements. CloudWatch alarm cost counts the metric-math alarm as three alarm metrics, a conservative upper bound.

| Item | Staging | Production |
|---|---|---|
| Fargate tasks at baseline | $18.02 (2 x 0.25 vCPU / 0.5 GB) | $72.08 (4 x 0.5 vCPU / 1 GB) |
| NAT gateways and data | $35.52 (1 NAT, 10 GB) | $72.48 (2 NAT, 50 GB) |
| Load balancer | $24.24 (about 1 LCU) | $30.08 (about 2 LCU) |
| RDS instance | $12.41 (`db.t4g.micro`) | $50.37 (`db.t4g.small`, multi-AZ) |
| RDS storage | $2.54 (20 GB) | $12.70 (50 GB, multi-AZ) |
| Secrets Manager (3 secrets) | $1.20 | $1.20 |
| CloudWatch alarms | $1.70 | $1.70 |
| Logs | $0.58 | $3.30 |
| ECR | $0.20 | counted in staging |
| **Total at baseline** | **about $96** | **about $244** |
| Total with every service at its autoscaling ceiling | about $114 | about $387 |

Not included: public IPv4 address charges (NAT and ALB addresses), KMS key fees, CloudWatch dashboards beyond the free allowance, data transfer out to the internet, Route 53, and RDS backup storage above the free allowance. Fixed costs dominate: NAT gateways and the load balancer are about 60% of the staging bill.

Ways to cut cost, in order of effect:
- Destroy staging when it is not needed, or scale it to zero outside working hours (about 60% saving on staging compute and nothing on NAT, so destroy is better for long gaps).
- Replace NAT gateways with VPC endpoints for ECR, Secrets Manager and CloudWatch Logs when traffic is high. Interface endpoints cost money too, so compare with the NAT data charge first.
- Use Fargate on Arm (Graviton) for lower compute prices. Needs `arm64` images.
- Use Fargate Spot for staging, and Savings Plans or reserved instances for steady production load.
- Set an AWS Budget with an alert before deploying anything.

## Status page and incidents

- `scripts/status-check.py` probes the public endpoints and builds a static page with current status and 24 hour and 7 day uptime. The `status page` workflow runs it every 15 minutes on GitHub Actions and publishes to GitHub Pages, so the page stays up when AWS is down. Set the repository variable `STATUS_TARGETS` (for example `orders-api=https://<host>/orders,notify-svc=https://<host>/notify`) and enable Pages with GitHub Actions as the source. With no targets it says nothing is deployed.
- To look at data in a deployed database, use `scripts/ops.sh query <env> "SELECT ..."` (RUNBOOK section 10).
- Incidents are posted by adding an entry to `status/incidents.json` in a pull request, so every public message is reviewed and kept in history.
- `incidents/README.md` covers declaring an incident, roles, update cadence per severity and closing. `incidents/templates/` holds the incident log, the post-incident review and status update wording. There is also a GitHub issue template for declaring an incident.
- GitHub may delay scheduled runs under load, and in public repositories it disables schedules after 60 days without repository activity.

## Region choice

EA Foods is based in Dar es Salaam, Tanzania (company sources: https://agfundernews.com/ea-foods-on-leveraging-tech-to-connect-africas-smallholder-farmers-to-fairer-markets-and-incomes and https://www.fmo.nl/project-detail/63970). Comparison:

| Region | Staging, month | Production, month | Network round trip from Dar es Salaam | Notes |
|---|---|---|---|---|
| eu-west-1 Ireland | $92.73 | $237.71 | not measured, likely about 150 ms (via Marseille and London) | cheapest here, every service used is available |
| eu-central-1 Frankfurt | $101.36 | $260.53 | about 126 ms | closer to the Marseille cable landings |
| me-central-1 UAE / me-south-1 Bahrain | about $106 | about $276 | not measured | opt-in regions |
| af-south-1 Cape Town | $113.67 | $294.04 | about 69 ms | opt-in, about 23% dearer, and the Serverless Application Repository (used for the rotation function) is not available there |

Prices are the same profiles as the cost table, from the AWS Pricing API, without secrets, logs or egress. Round trips are carrier backbone figures (SEACOM's live latency matrix, https://latency.seacom.com/), not measurements to AWS endpoints.

What this means:
- **Users.** Staff and field apps calling an API feel 70 ms versus 130 to 150 ms only for chatty clients. For static content, CloudFront has an edge location in Nairobi, and AWS Direct Connect is available in Nairobi since September 2025.
- **Law.** Tanzania's Personal Data Protection Act 2022 (sections 31 and 32, regulation 20) requires a permit from the Personal Data Protection Commission to transfer personal data abroad. There is no AWS region in Tanzania, so every option above needs that permit or another legal basis. Kenya (Data Protection Act 2019, section 50) requires local processing only for listed strategic state data. Rwanda requires in-country storage unless authorised. Confirm with EA Foods' legal team before choosing.
- **Recommendation.** Keep `eu-west-1` for this take-home (lowest cost, every service used is available). For production, look at `eu-central-1` (about 25 ms closer for about 10% more) or `af-south-1` if latency matters more than cost; the latter needs the rotation function packaged without the Serverless Application Repository.
- **Changing it.** The region is one GitHub variable, `AWS_REGION`, which the workflows pass to `scripts/tf.sh`. The availability zones follow the region unless `azs` is set. Bootstrap (state bucket, ECR) must be created in the same region.

## Decisions and trade-offs

- **ECS Fargate instead of EKS.** Two small stateless services do not justify running Kubernetes. No servers to patch, fast to reason about.
- **Terraform applies the release.** Simple and auditable, but every deploy runs a full plan and apply, which is slower than `aws ecs update-service`. A common alternative is Terraform for infrastructure and the pipeline updating the task definition, which is faster but splits the source of truth.
- **Migrations run as a one-off ECS task after `apply`.** New tasks start before the migration finishes, so releases must use expand-then-contract migrations: add columns and tables first, remove old ones in a later release. New columns need a database-level default (`db_default`) or must be nullable: a Python-only `default` makes the old tasks fail on insert while the rollout is in progress. A release that needs a column before it exists will fail on `/orders` until the migration task finishes. With more time I would run the migration before the service update.
- **RDS manages the admin password, Secrets Manager rotates the app password.** Nothing that can log in to the database is in Terraform state. The cost is a harder restore: a restored instance has no managed secret, so the RUNBOOK has two extra steps.
- **`/health` does not check the database.** A database blip should not make the load balancer kill every task. It means `/health` can be green while `/orders` fails, which is why the 5xx alarm exists.
- **Multi-user rotation instead of single-user.** Running tasks keep a valid login for a full rotation period, so rotation needs no restart at the moment it happens. The cost is two database users per app and a restart within 30 days.
- **Hosts.** Django `ALLOWED_HOSTS` is set to the environment's domain. `/health` is answered before host checking because the ALB sends the task IP as the host header.

## What I would do with more time

**Documentation.** Architecture decision records for the big choices (ECS over EKS, Terraform-driven deploys, secret handling), a dependency diagram generated from the plan, and a one-page on-call guide.

**Audit and verification.**
- Measure multi-AZ failover time, production-sized restore time, and a week of real cost in Cost Explorer compared with `make cost`.
- Run a game day: kill a task, fail over the database, break a release on purpose, restore to a point in time.
- Infracost on pull requests, and a scheduled drift check (Checkov runs in the security scan workflow, Hadolint in the pre-commit hooks).
- Terraform tests (`terraform test` or Terratest) and an ephemeral environment per pull request.

**Security.**
- IAM database authentication, and an automatic restart of `orders-api` after each rotation (EventBridge on `RotationSucceeded`).
- `ssl_mode=VERIFY_IDENTITY` with the RDS CA bundle in the image, and TLS between the ALB and the tasks.
- WAF on the ALB, VPC flow logs, ALB access logs, GuardDuty, and customer managed KMS keys for logs, ECR, Secrets Manager and the state bucket.
- A separate AWS account per environment, pinned base image digests, automated dependency updates.

**Availability and scaling.**
- Interface VPC endpoints so tasks need no route to the internet.
- Load test to set autoscaling targets from data instead of a default 60% CPU, plus scaling on request count per target.
- Canary or blue/green releases with CodeDeploy, and run migrations before the service update.

**Disaster recovery.**
- Cross-region copy of automated backups, a documented and rehearsed region failover, and AWS Backup for retention rules and legal holds.
- Measure recovery time and recovery point instead of estimating them.

**Operations.**
- A custom domain and a paging integration for the status page, and incident drills against the templates.
- Request ids across both services, service level objectives with burn rate alerts, and a paging service on P1 and P2.
- Dashboards as code reviewed with the service, and cost allocation tags with a budget per environment.
