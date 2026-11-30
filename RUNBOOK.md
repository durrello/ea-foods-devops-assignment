# Runbook

Every operation is one command: `scripts/ops.sh <command> <environment>`. Run it from the repository root with AWS credentials in the terminal. It reads everything else (account, state bucket, domain, running image) from AWS and the Terraform state. The commands that drive GitHub (`bootstrap`, `setup`, `deploy`, `approve`, `rollback`, `retire`) also need the GitHub CLI (`gh`) logged in. `scripts/ops.sh help` lists all commands.

Sections 1 to 4 set up and release; sections 5 to 10 operate and fix. The examples use `production`; use `staging` the same way. Commands that change or delete something ask you to type the environment name first.

## 1. Run locally
Needs Docker only, no accounts.
```
make up      # creates .env with random passwords, builds the images, starts MySQL and both services
make smoke   # calls all four endpoints
make test    # Django tests against real MySQL, and the Node tests
make lint    # ruff check and format check
make down    # stops everything and deletes the local database volume
```
- Ports default to 8000 (orders-api) and 3000 (notify-svc). If they are busy, change `ORDERS_API_PORT` and `NOTIFY_SVC_PORT` in `.env` and run `make up` again.
- `make logs` follows the logs of all three containers. To look at the local data, see section 10.
- Check the infrastructure without AWS: `make tf-validate`, and `make plan-staging` or `make plan-production` for an offline plan (written to `docs/plan-<env>.txt`).
## 2. Stand up staging and production (first time)
Needs AWS admin credentials, the GitHub CLI (`gh`) logged in, Terraform 1.11 or newer, `jq`, and a Route 53 hosted zone you control. Staging is served at `staging.<zone>` and production at `api.<zone>`.
```
gh repo create ea-foods-devops-assignment --public --source . --push
scripts/ops.sh bootstrap
scripts/ops.sh setup your-route53-zone-name you@example.com
scripts/ops.sh deploy
scripts/ops.sh approve production
```
1. **`gh repo create`** puts the code on GitHub (skip it if the repository exists). This push runs the checks only, because no AWS variables are set yet.
2. **`bootstrap`** creates, once per account: the Terraform state bucket `eafoods-tfstate-<account id>`, the ECR repositories `eafoods/orders-api` and `eafoods/notify-svc`, the GitHub OIDC trust, the CI roles `eafoods-ci-plan` and `eafoods-ci-deploy`, and the permissions boundary `eafoods-workload-boundary`. It shows the plan and asks before applying.
3. **`setup`** sets the repository's Actions variables (account, region, state bucket, role ARNs, both domains and zone ids, the optional alarm e-mail, status page targets), creates the `staging` and `production` environments with you as required reviewer on production, sets the default branch to `main` and turns on GitHub Pages. The e-mail is optional; each alarm topic sends a confirmation mail that must be accepted. Safe to run again.
4. **`deploy`** runs the pipeline (section 3) and follows it until staging is up and production waits for approval. The first run takes about 20 minutes, mostly creating the database.
5. **`approve production`** approves and follows production to the end, about 25 minutes the first time (multi-AZ database).
Both environments come from the same Terraform in `infra/`. `infra/envs/<env>.tfvars` sets the size and resilience (README, "Staging and production from one codebase") and `infra/envs/<env>.backend.hcl` gives each its own state file. Check either one at any time with `scripts/ops.sh status <env>` and `scripts/ops.sh smoke <env>`.
## 3. Release a change
```
git switch -c my-change
git commit -am "Describe the change"
git push -u origin my-change
gh pr create --fill
```
1. **Pull request.** The `pull request` workflow runs the checks (lint, tests, pre-commit hooks, Terraform format and validate, Trivy), builds both images without pushing, and runs `terraform plan` for staging and production. Read the plan in the job log (Actions, the run, terraform plan) before merging; a plan that replaces the database is a stop.
2. **Merge to `main`.** The `deploy` workflow then:
   1. runs the checks again;
   2. builds both images for `linux/amd64` and pushes them to ECR tagged with the first 12 characters of the commit SHA (tags are immutable, so an existing tag is skipped);
   3. staging: `scripts/tf.sh staging apply <tag>` checks both tags exist in ECR, then Terraform registers new task definitions and ECS replaces the tasks one by one (rolling, 100% capacity kept, circuit breaker on) and waits until they are healthy; then `scripts/run-migrations.sh staging` runs the migration task and `scripts/smoke-test.sh` calls the public URL;
   4. waits for approval on production;
   5. production: the same three steps.
3. **Approve.** `scripts/ops.sh approve production`, or in the browser: Actions, the run, Review deployments.
4. **Check.** `scripts/ops.sh status production` shows the running tag, which should be the new commit.
Only one deploy per environment runs at a time. If a newer merge arrives while one waits for approval, the newer one replaces it. If staging fails, production is not touched. In either environment a failed rollout leaves the previous release serving; see section 6 to roll back and section 8 for failures. To run the pipeline again without a new commit: `scripts/ops.sh deploy`.
## 4. Release without the pipeline
Use this when GitHub Actions is down or you need to ship from a laptop. It runs the same scripts as the pipeline, with your AWS credentials instead of the CI role, and needs Docker. Commit first: the image tag is the commit.
```
scripts/ops.sh push
scripts/ops.sh release staging
scripts/ops.sh release production
```
- **`push`** logs in to ECR, builds both images at the current commit and pushes them. It refuses if there are uncommitted changes, and skips an image whose tag is already in ECR.
- **`release <env>`** asks you to type the environment, then runs `tf.sh <env> apply <tag>` (ECS rolling deploy), the migration task and the smoke test. Add a tag to release an image other than the current commit, for example `scripts/ops.sh release production 3f2a9c1b7d4e`.
- The Terraform state lock stops a laptop release and a pipeline deploy from applying at the same time. Push the commit to `main` afterwards so the next pipeline run deploys the same code.
## Alarms: what to look at first

Alarms arrive on four SNS topics, one per severity (`eafoods-<env>-p1` to `p4`), and the alarm name starts with its severity. Start with:

```
scripts/ops.sh status production
scripts/ops.sh logs production
```

`status` shows the services, the running image, and which alarms are firing. Then open the CloudWatch dashboard `eafoods-production` and the saved Logs Insights query named below (Logs Insights, Queries, folder `eafoods-production`).

| Severity | Response | Alarm | First look |
|---|---|---|---|
| P1 | Page, act now | `<service>-P1-no-healthy-targets` | Dashboard "Healthy and unhealthy targets", query "container starts and shutdowns". If it started after a deploy, roll back (section 6). |
| P1 | Page, act now | `<service>-P1-5xx-rate` | Query "orders-api 4xx and 5xx requests" or "errors in both services". If a deploy just finished, roll back (section 6). If the database is down, see the database alarms. |
| P2 | Within the hour | `<service>-P2-unhealthy-targets` | Same as above. One task is failing health checks, the other is still serving. |
| P2 | Within the hour | `db-P2-storage-low` | Storage autoscaling goes up to twice the allocated size; after that raise `db_allocated_storage`. |
| P3 | Ticket | `<service>-P3-cpu-high` | Dashboard "ECS CPU and memory". Autoscaling is already adding tasks up to the ceiling; raise `*_max_count` or `task_cpu` if the load is real. |
| P3 | Ticket | `<service>-P3-latency-p95-high` | Dashboard "Response time p95", query "database slow queries". |
| P3 | Ticket | `db-P3-cpu-high`, `db-P3-connections-high` | Dashboard database widgets, query "database slow queries". |
| P4 | Read later | ECS deployment events | What was deployed and when. A "failed" event means the circuit breaker rolled the release back. |

During an incident, follow [incidents/README.md](incidents/README.md) for roles, status page updates and the review.

## 5. Restore the database to a point in time

Use this for data loss or corruption (a bad migration, a bad delete). The time is in UTC, just before the damage, inside the backup window (14 days in production, 7 in staging).

```
scripts/ops.sh restore production 2026-12-01T09:15:00Z
scripts/ops.sh cutover production
scripts/ops.sh reconcile production
```

1. **`restore`** creates a new instance, `eafoods-production-restore`, at that time. The live database is not touched. It passes the subnet group, security group, parameter group and the `Project` and `Environment` tags (a restored instance inherits none of them), waits until it is available, then prints the order count in the restored copy and in the live database so you can check you picked the right time. For 20 GB expect about 10 minutes.
2. **`cutover`** renames the live database to `eafoods-production-old` and the restored copy to `eafoods-production`, so the services and Terraform keep the same name. It waits for each rename before the next (starting the second rename early leaves no database with the name), restarts orders-api and runs the smoke test. Expect about 5 minutes of errors on `/orders`.
3. **`reconcile`** makes Terraform own the restored database. A restored instance has no RDS managed admin password, so it turns that on and points the app secret's rotation at the new admin secret. Then it removes the old database from the Terraform state, imports the new one, applies the running image (which puts back what the restore lost: log exports, storage autoscaling, tag copying, multi-AZ) and checks that a second plan shows no changes.

A few days later, once you are sure the chosen time was right, delete the old database (a final snapshot `eafoods-production-old-final` is kept):

```
scripts/ops.sh drop-old production
```

RDS cannot restore a single table. If only one table is damaged, run `restore`, copy that table's rows from `eafoods-production-restore` with `mysqldump` and `mysql` from a task in the VPC, and delete the restored instance instead of cutting over.

## 6. Roll back a bad release

A release is an image tag (the first 12 characters of the commit SHA) applied by Terraform. Rolling back means applying an earlier tag. The database is not rolled back: releases use additive migrations, so the previous code still works with the newer schema. If a migration was destructive, use section 5.

| Path | Command | Typical time | User impact |
|---|---|---|---|
| Automatic | none: the ECS circuit breaker | about 7 minutes with one task (it needs 3 failed tasks) | none, the old tasks keep serving |
| Normal | `scripts/ops.sh rollback production` | about 3 minutes after approval | none, rolling replacement |
| Emergency | `scripts/ops.sh rollback-now production` | about 3 minutes | none, rolling replacement |

**Automatic.** If new tasks never pass health checks, the circuit breaker stops the deployment and restores the previous task definition. The pipeline goes red with "circuit breaker threshold was exceeded" and users keep being served by the old tasks.

**Normal.** This runs the `rollback` workflow with the newest image other than the one running now. To pick a different image, add its tag (list them with `aws ecr describe-images --repository-name eafoods/orders-api --query 'sort_by(imageDetails,&imagePushedAt)[-5:].[imageTags[0],imagePushedAt]' --output text`). Production waits for approval:

```
scripts/ops.sh rollback production
scripts/ops.sh approve production
```

`tf.sh` checks the tag exists in ECR before it changes anything. ECR keeps the last 30 images. Afterwards, fix forward in a pull request; the next merge to `main` deploys the new commit again.

**Emergency** (GitHub Actions or Terraform unavailable). This points both services at their previous task definition revision directly, waits until they are stable and runs the smoke test. Old revisions stay usable because the task definitions use `skip_destroy`; without it Terraform deregisters them and ECS refuses them with "TaskDefinition is inactive". The next deploy or rollback through the pipeline puts Terraform back in charge.

```
scripts/ops.sh rollback-now production
```

## 7. Database credentials and rotation

- orders-api connects as a least-privilege user (`SELECT, INSERT, UPDATE, DELETE` on the `orders` database only, TLS required). Its secret is `eafoods-<env>/orders-api/db-app`.
- Secrets Manager rotates it every 30 days with the AWS multi-user rotation function, alternating between `orders_app` and `orders_app_clone`, so the credentials running tasks hold stay valid until the rotation after next. Tasks read the secret only when they start.
- The admin password is managed and rotated by RDS (secret named `rds!db-...`). Only the migration task uses it.
- Restart orders-api within 30 days of a rotation so it picks up the new user; the weekly deploy does this. To rotate now and restart:

```
scripts/ops.sh rotate production
```

It prints the database user the secret now holds and waits for the restart (a rolling deploy of about 3 minutes, no failed requests). If rotation fails, `aws logs tail /aws/lambda/eafoods-production-db-rotation --since 1h` shows why; the current credentials keep working meanwhile.

## 8. Other things that go wrong

- **A deploy hangs in `terraform apply`.** `wait_for_steady_state` waits for tasks to become healthy. Look at `scripts/ops.sh status production` and `scripts/ops.sh logs production`. Apply fails once the circuit breaker triggers.
- **State lock error.** A previous run was cancelled. Make sure no deploy is running, then `scripts/ops.sh unlock production` (it warns if a workflow is still in progress).
- **Apply cut off by a network failure**, for example DNS failing while RDS is being created. Terraform could not upload state, so it wrote `infra/errored.tfstate` and left the lock. Run `scripts/ops.sh recover-state production`: it removes the lock, pushes the saved state and shows the plan. If it reports a healthy resource as tainted (the database is healthy when `status` shows the services serving), clear the mark with `scripts/ops.sh tf production untaint aws_db_instance.main` and deploy again. Never let a plan replace `aws_db_instance.main`.
- **Migration task fails.** `run-migrations.sh` prints the exit code; `scripts/ops.sh logs production` includes the task's output. Old tasks keep serving. Fix and deploy again, or roll back. To run the migrations again by hand: `scripts/ops.sh migrate production`.
- **Old tasks fail on insert right after a migration** (`Field '<name>' doesn't have a default value`). The new column has a Python-only `default`, and strict mode rejects inserts from old code that does not know the column. The rollout finishes in a few minutes; or roll back and reverse the migration while it is still additive. Prevent it with `db_default` or `null=True` on new columns.
- **Rotation stops at `setSecret` with AccessDenied.** The rotation function's role is capped by the `eafoods-workload-boundary` permissions boundary (`infra/bootstrap/ci.tf`); it needs `rds:DescribeDBInstances`. Add the missing action to the boundary and run `scripts/ops.sh bootstrap`; Secrets Manager retries by itself and the current password keeps working.
- **A pull request plan shows surprising numbers.** If a deploy was running at the same time, the plan read state that was being written. Run the plan again afterwards (`scripts/ops.sh plan production`).
- **`/orders` fails right after the very first deploy.** The first migration task creates the app user: `scripts/ops.sh migrate production`.
- **Secret deleted by mistake.** Production secrets have a 30 day recovery window: `aws secretsmanager restore-secret --secret-id eafoods-production/orders-api/db-app`. Staging secrets are deleted immediately.

## 9. Tear down

```
scripts/ops.sh destroy production
scripts/ops.sh destroy staging
scripts/ops.sh retire
```

- **`destroy`** turns off deletion protection first (production), runs `terraform destroy` (5 to 30 minutes; the rotation function's network interfaces can be slow to release), then removes what Terraform leaves behind: the task definition revisions kept by `skip_destroy` and the rotation function's log group. It ends with the leftovers check. Production keeps a final database snapshot, `eafoods-production-final`, and its secrets go into a 30 day recovery window.
- **`retire`** retires the whole project once both environments are gone (it refuses otherwise): it deletes the ECR repositories with `--force` (deleting images one by one leaves untagged manifests and the repository delete fails), empties the versioned state bucket including every old version, and destroys the bootstrap, which removes the CI roles, the GitHub OIDC trust and the permissions boundary.
- **`scripts/ops.sh leftovers`** lists anything of the project still in the account. It checks AWS directly; the tagging API lags by hours after a delete. KMS keys stay `PendingDeletion` for 7 to 30 days and are not billed.

The Route 53 hosted zone was created by hand, outside Terraform. Delete it separately if you no longer need it, and remove its NS records at the parent domain.

## 10. Look at the data

The database is in private subnets and has no public endpoint, so nobody connects to it from a laptop.

**Locally** (docker compose):

```
docker compose exec mysql sh -c 'mysql -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" orders'
```

**In AWS**, run a read-only query:

```
scripts/ops.sh query production "SELECT COUNT(*) AS orders FROM orders_order"
scripts/ops.sh query staging "SELECT id, item, quantity FROM orders_order ORDER BY id DESC LIMIT 10"
```

- It runs as a one-off task from the current orders-api task definition, so it connects as the least-privilege app user over TLS, in the same subnets and security group as the service. No new network path is opened.
- Only `SELECT`, `SHOW`, `DESCRIBE` and `EXPLAIN` are accepted, and the query runs inside `START TRANSACTION READ ONLY`, so a hidden write fails with MySQL error 1792. At most 100 rows come back.
- The result goes through the task's log stream, so it stays in CloudWatch Logs for the log retention period (14 days in staging, 90 in production). Use counts, ids and short lists, not bulk exports of customer data.
- For regular analyst access, the better design is a read-only database user and an SSM Session Manager port forward through a small instance in a private subnet. That needs no public IP or SSH key and is audited in CloudTrail. It is not built here.
