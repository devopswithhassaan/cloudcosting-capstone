# CloudCost Analyzer — DevOps Capstone

An open-source, multi-tenant **AWS cost-optimization** web app used as the
capstone project for a DevOps cohort. A user creates a narrowly scoped
**read-only IAM role** in their AWS account, the backend assumes it with a
user-specific External ID, inventories resources and 30-day spend, runs
deterministic FinOps rules, and (optionally) asks an LLM via OpenRouter to
write an executive report.


<img src="docs/images/architecture.png" alt="Architecture diagram" width="800">


> **Educational use only.** This repository contains no production
> credentials, domains, or billing integration. You deploy and pay for your own
> AWS resources. Never commit `.env`, AWS keys, database passwords, JWT
> secrets, or OpenRouter keys — if one leaks, rotate it immediately.


## Contents

1. [Tech stack](#tech-stack)
2. [Architecture](#architecture)
3. [Repository layout](#repository-layout)
4. [Quick start (local)](#quick-start-local)
5. [Amazon RDS for PostgreSQL](#amazon-rds-for-postgresql)
6. [Environment variables](#environment-variables)
7. [HTTP and WebSocket API](#http-and-websocket-api)
8. [Trust and credential model](#trust-and-credential-model)
9. [AWS bootstrap](#aws-bootstrap)
10. [Customer connection procedure](#customer-connection-procedure)
11. [Verification and troubleshooting](#verification-and-troubleshooting)
12. [Security checklist](#security-checklist)
13. [Known limitations](#known-limitations)
14. [Capstone tasks](#capstone-tasks)



## Tech stack

| Layer | Technology |
|---|---|
| Frontend | React 19 + TypeScript + Vite + Tailwind, served by Nginx |
| Landing page | Separate Vite app in `frontend/product`, served at `/` |
| Backend | Python FastAPI, asyncpg, boto3, WebSockets |
| Auth | Email/password, scrypt hashes, HS256 JWT (self-hosted, no third party) |
| Database | **Amazon RDS for PostgreSQL 16** (local Postgres container for dev) |
| AWS access | STS role chaining + per-user External ID, CloudFormation quick-create |
| AI (optional) | OpenRouter; falls back to rule-based findings if unavailable |
| Containers | Docker, Docker Compose |
| CI | GitHub Actions (`.github/workflows/cicd.yml`: tests, builds, images) |

## Architecture

```text
Browser
  |  JWT over HTTPS + authenticated WebSocket
  v
Nginx (frontend container) ── serves SPA + landing page
  |  /api and /ws reverse proxy
  v
FastAPI (backend container)
  |-- /api/auth/signup, /api/auth/login  (scrypt + JWT)
  |-- AWS connection lifecycle + STS role chaining
  |-- boto3 scanner, Cost Explorer, CloudWatch, Compute Optimizer
  |-- deterministic FinOps rules + optional OpenRouter analysis
  `-- asyncpg ──TLS──> Amazon RDS for PostgreSQL
```

See [Architecture.MD](Architecture.MD) and [RequestFlow.MD](RequestFlow.MD) for
details.

## Repository layout

```text
backend/
  main.py            FastAPI routes (auth, AWS connections, analysis, history)
  auth.py            password hashing + JWT issue/verify
  db.py              asyncpg pool, RDS TLS settings, schema, queries
  aws_session.py     STS role chaining (bootstrap -> backend role -> customer role)
  aws_scanner.py     per-service inventory and metrics
  cost_detector.py   deterministic FinOps rules
  ai_analyzer.py     OpenRouter prompt + response validation
  cloudformation/    customer read-only role templates (v1–v4)
  tests/             unittest suite
frontend/
  src/               authenticated SPA (React)
  product/           public landing page (separate Vite build)
  nginx.conf         SPA + reverse proxy + security headers
docker-compose.yml   backend + frontend (+ optional local Postgres profile)
docs/                AWS account migration runbook
```

## Quick start (local)

Prerequisites: Docker with Compose v2.20+, an AWS account, optionally an
OpenRouter API key.

```bash
cp .env.example .env
# edit .env: set JWT_SECRET, AWS values; see below for the DB
python -c "import secrets; print(secrets.token_urlsafe(48))"   # -> JWT_SECRET
```

**Fully local database** (no RDS yet):

```bash
DB_HOST=postgres DB_USER=postgres DB_PASSWORD=postgres DB_SSLMODE=disable \
  docker compose --profile local-db up -d --build
```

**Against RDS** (after setting the `DB_*` values in `.env`):

```bash
docker compose up -d --build
```

- App: <http://localhost:5173> (landing page at `/`, sign up at `/signup`)
- API: <http://localhost:8000> · Swagger UI: <http://localhost:8000/docs> (when `APP_ENV` is not `production`)

Without Docker:

```bash
# backend
cd backend && python -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt
cp .env.example .env            # point DATABASE_URL at any Postgres
uvicorn main:app --reload --port 8000
python -m unittest discover -s tests -t tests

# frontend (second terminal)
cd frontend && npm ci && npm run dev:app        # http://localhost:5173/workspace
cd frontend/product && npm ci && npm run build  # landing page build
```

The schema is created automatically on backend startup (`db.create_tables`).

## Amazon RDS for PostgreSQL

1. Create a **DB subnet group** with private subnets in at least two AZs.
2. Create an **RDS for PostgreSQL 16** instance (e.g. `db.t4g.micro` for the
   capstone), *Publicly accessible = No*, storage encryption on, automated
   backups on.
3. Security group: inbound **TCP 5432** only from the backend's security group
   (EC2 instance SG, or EKS node/pod SG). No `0.0.0.0/0`.
4. Create the database and an application user:

   ```sql
   CREATE DATABASE cost_analyzer;
   CREATE USER appuser WITH PASSWORD '...';
   GRANT ALL PRIVILEGES ON DATABASE cost_analyzer TO appuser;
   \c cost_analyzer
   GRANT ALL ON SCHEMA public TO appuser;
   ```

5. Configure the backend:

   ```env
   DB_HOST=<rds-endpoint>.rds.amazonaws.com
   DB_PORT=5432
   DB_NAME=cost_analyzer
   DB_USER=appuser
   DB_PASSWORD=<from Secrets Manager>
   DB_SSLMODE=require          # or verify-full + DB_SSLROOTCERT=/path/global-bundle.pem
   ```

   Alternatively set a single `DATABASE_URL=postgresql://user:pass@host:5432/db`.
   For `verify-full`, download the RDS CA bundle (`global-bundle.pem`) from the
   AWS documentation and mount it into the backend container.

6. Start the backend and check `GET /api/health`; a startup failure in the
   logs usually means a security-group, subnet, or TLS problem.

## Environment variables

All variables are documented inline in [.env.example](.env.example). The most
important ones:

| Variable | Purpose |
|---|---|
| `JWT_SECRET` | HS256 signing key, **≥ 32 random chars**, required |
| `JWT_EXPIRES_MINUTES` | Token lifetime (default 720) |
| `DATABASE_URL` *or* `DB_HOST`/`DB_PORT`/`DB_NAME`/`DB_USER`/`DB_PASSWORD` | PostgreSQL / RDS connection |
| `DB_SSLMODE` | `disable` (local), `require` (RDS), `verify-full` |
| `DB_SSLROOTCERT` | CA bundle path for `verify-full` |
| `CLOUDCOST_BACKEND_ROLE_ARN` | IAM role the backend runs as (your account) |
| `AWS_CLOUDFORMATION_TEMPLATE_V4_URL` (+ V1–V3) | HTTPS S3 URLs of the templates in **your** bucket |
| `OPENROUTER_API_KEY` | Optional LLM report writing |
| `ALLOWED_HOSTS`, `FRONTEND_URL` | Trusted Host + CORS allow-list |
| `APP_ENV` | `production` hides `/docs` and enables HSTS |

## HTTP and WebSocket API

| Method | Path | Auth | Description |
|---|---|---|---|
| GET | `/api/health` | – | Liveness |
| POST | `/api/auth/signup` | – | `{email, password}` → `{access_token, user}` |
| POST | `/api/auth/login` | – | `{email, password}` → `{access_token, user}` |
| GET | `/api/me` | Bearer | Current user + completed scan count |
| GET/POST | `/api/aws-connections` | Bearer | Get quick-create link / verify a role ARN |
| POST | `/api/aws-connections/verify-upgrade` | Bearer | Re-probe permissions after template update |
| GET | `/api/aws-connections/template/v1..v4` | – | Download CloudFormation templates |
| GET | `/api/regions` | Bearer | Enabled regions in the connected account |
| POST | `/api/analysis-jobs` | Bearer | Reserve an analysis (one active per user) |
| POST | `/api/analyze` | Bearer | Run the reserved analysis |
| GET | `/api/history` | Bearer | Past analyses |
| GET/POST | `/api/feedback` | Bearer | Feedback |
| GET | `/api/platform-stats` | Bearer | Aggregate counts |
| WS | `/ws/progress/{analysis_id}` | subprotocol `bearer, <token>` | Live progress |

## Trust and credential model

There are three different identities. Do not conflate them.

### 1. Local bootstrap identity

Used only when running the backend outside AWS, such as Docker on a developer
laptop. In the current local setup this can be an IAM user credential injected
into the backend container.

It must only be able to assume `CloudCostBackendRole`. It should not have
administrator permissions or customer inventory permissions.

```text
Local bootstrap identity
  -> sts:AssumeRole
CloudCostBackendRole
```

Long-term keys are a development compromise. Prefer IAM Identity Center, short
term credentials, or IAM Roles Anywhere when practical. Production must use a
workload role instead of static keys.

### 2. CloudCost backend role

`CLOUDCOST_BACKEND_ROLE_ARN` identifies CloudCost's own workload role, for
example:

```text
arn:aws:iam::111122223333:role/CloudCostBackendRole
```

In production this should be attached to the ECS task, EC2 instance, or EKS
service account running the backend. It needs only `sts:AssumeRole` against the
known customer role name:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AssumeCustomerCloudCostRoles",
      "Effect": "Allow",
      "Action": "sts:AssumeRole",
      "Resource": "arn:aws:iam::*:role/CloudCostReadOnlyRole"
    }
  ]
}
```

Do not attach `AdministratorAccess` or AWS-managed `ReadOnlyAccess` to this
role.

### 3. Customer read-only role

Each customer deploys `CloudCostReadOnlyRole` in their own AWS account. Its
trust policy allows only CloudCost's backend role and requires the exact
customer External ID:

```json
{
  "Effect": "Allow",
  "Principal": {
    "AWS": "arn:aws:iam::111122223333:role/CloudCostBackendRole"
  },
  "Action": "sts:AssumeRole",
  "Condition": {
    "StringEquals": {
      "sts:ExternalId": "cloudcost-customer-specific-uuid"
    }
  }
}
```

The External ID prevents confused-deputy attacks. It is generated server-side,
stored in PostgreSQL, embedded into the Quick Create URL, and never typed by the
customer.

### Complete production chain

```text
ECS/EC2/EKS workload
  runs as CloudCostBackendRole
        |
        | sts:AssumeRole(role_arn, external_id)
        v
Customer CloudCostReadOnlyRole
        |
        | temporary one-hour STS credentials
        v
Customer inventory read APIs
```

### Complete local chain

```text
Local operator IAM identity
        |
        | sts:AssumeRole
        v
CloudCostBackendRole
        |
        | sts:AssumeRole + customer External ID
        v
Customer CloudCostReadOnlyRole
```

`backend/aws_session.py` automatically detects whether the starting session is
already the backend role. If not, it performs the local bootstrap hop first.

## AWS bootstrap

### Create the backend role

For local development, its trust policy may name the dedicated local bootstrap
user. Production should instead trust the workload service/identity used by the
deployment platform.

Local example:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "AWS": "arn:aws:iam::111122223333:user/CloudCostLocalDeveloper"
      },
      "Action": "sts:AssumeRole"
    }
  ]
}
```

The local user also requires an identity policy allowing only
`sts:AssumeRole` on this backend role.

Attach the earlier `AssumeCustomerCloudCostRoles` inline policy to the backend
role. Do not attach `AdministratorAccess`.

### Host the customer template

Upload the immutable templates (from `backend/cloudformation/`) to a dedicated S3 bucket:

```bash
aws s3 cp backend/cloudformation/cloudcost-template-readonly-policy-v1.yaml \
  s3://YOUR-TEMPLATE-BUCKET/cloudcost-template-readonly-policy-v1.yaml
aws s3 cp backend/cloudformation/cloudcost-template-readonly-policy-v2.yaml \
  s3://YOUR-TEMPLATE-BUCKET/cloudcost-template-readonly-policy-v2.yaml
aws s3 cp backend/cloudformation/cloudcost-template-readonly-policy-v3.yaml \
  s3://YOUR-TEMPLATE-BUCKET/cloudcost-template-readonly-policy-v3.yaml
aws s3 cp backend/cloudformation/cloudcost-template-readonly-policy-v4.yaml \
  s3://YOUR-TEMPLATE-BUCKET/cloudcost-template-readonly-policy-v4.yaml
```

For the current Quick Create approach, grant public read only to that exact
object, not the entire bucket:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "PublicReadCloudCostTemplates",
      "Effect": "Allow",
      "Principal": "*",
      "Action": "s3:GetObject",
      "Resource": [
        "arn:aws:s3:::YOUR-TEMPLATE-BUCKET/cloudcost-template-readonly-policy-v1.yaml",
        "arn:aws:s3:::YOUR-TEMPLATE-BUCKET/cloudcost-template-readonly-policy-v2.yaml",
        "arn:aws:s3:::YOUR-TEMPLATE-BUCKET/cloudcost-template-readonly-policy-v3.yaml",
        "arn:aws:s3:::YOUR-TEMPLATE-BUCKET/cloudcost-template-readonly-policy-v4.yaml"
      ]
    }
  ]
}
```

Use the standard S3 HTTPS object URL, not an S3 website URL or GitHub raw URL:

```text
https://YOUR-TEMPLATE-BUCKET.s3.amazonaws.com/cloudcost-template-readonly-policy-v1.yaml
https://YOUR-TEMPLATE-BUCKET.s3.amazonaws.com/cloudcost-template-readonly-policy-v2.yaml
https://YOUR-TEMPLATE-BUCKET.s3.amazonaws.com/cloudcost-template-readonly-policy-v3.yaml
https://YOUR-TEMPLATE-BUCKET.s3.amazonaws.com/cloudcost-template-readonly-policy-v4.yaml
```

### Template parameters

The backend URL-encodes and embeds:

- `templateURL`: `AWS_CLOUDFORMATION_TEMPLATE_V4_URL` for new connections
- `stackName`: `CloudCostReadOnlyRole`
- `param_ExternalId`: stored customer External ID
- `param_CloudCostBackendRoleArn`: `CLOUDCOST_BACKEND_ROLE_ARN`

The customer never types these values.

Creating the stack requires acknowledgement of named IAM resources because the
template sets `RoleName: CloudCostReadOnlyRole`.

### Permission template upgrades

- Existing v1 stacks continue to scan and are never modified automatically.
- v2 adds only `pricing:GetProducts`, used for public regional rate lookup.
- v3 adds EKS, MSK, and Transfer Family inventory; EKS lifecycle;
  `ce:GetSavingsPlansPurchaseRecommendation`; and
  `ce:GetReservationPurchaseRecommendation`; plus read-only AWS Compute
  Optimizer recommendation APIs.
- v4 adds EKS node groups, EBS snapshots, S3 lifecycle/version/multipart
  evidence, Lambda provisioned concurrency, CloudWatch Logs, ECR inventory,
  EKS Container Insights reads, MSK broker metrics, S3 storage-class metrics,
  and selected-region cross-AZ charge analysis.

Telemetry remains opt-in and read-only. Enable Container Insights in the
customer account to assess EKS pod CPU/memory requests. Tag a development
instance with `cloudcost:business-hours-utc=08-18` (UTC) to assess its
off-hours activity, or tag an owner-approved interruption-tolerant workload
with `cloudcost:spot-compatible=true` to surface a Spot candidate. The analyzer
does not infer either business schedules or interruption tolerance.

Cost Explorer can confirm aggregate cross-AZ charges. Resource-level attribution
still requires customer-managed CUR/Data Exports or VPC Flow Logs. S3 archive
candidates use storage-class size and lifecycle configuration; exact transition
savings require customer-managed object-age/access evidence such as S3 Storage
Lens, Inventory, or Storage Class Analysis.

Some checks remain telemetry-dependent by design. EC2 memory rightsizing needs
the CloudWatch Agent or Compute Optimizer enhanced metrics. Pod/node-level EKS
recommendations need Container Insights or Kubernetes metrics. Exact internet
egress and VPC endpoint attribution needs CUR/Data Exports or flow-level data.
The analyzer marks these checks inconclusive when the evidence is absent rather
than estimating savings from configuration alone.
- The dashboard shows a non-blocking update notice for a connected v1 role.
- `/connect-aws?upgrade=1` guides the owner to update the existing stack with
  the immutable recommended-version S3 URL. It explicitly does not create a second stack.
- `POST /api/aws-connections/verify-upgrade` re-assumes the stored role,
  confirms the AWS account, and runs isolated read-only capability probes.
- Cost Explorer is not probed during verification because its API request is
  billable; it remains checked only during a customer-started analysis.
- The backend observes harmless capability probes through the assumed customer
  role. Browser-provided version claims are never trusted.
- A failed optional capability never disconnects or blocks an otherwise valid
  v1 connection.

`aws_connections` stores `template_version`, `permissions_version`,
`capabilities`, `last_permission_check_at`, and `upgrade_available`. Existing
rows retain their observed version; new rows default to v4.

## Customer connection procedure

1. Customer signs up or logs in.
2. Dashboard redirects an unconnected customer to `/connect-aws`.
3. Customer clicks **Connect AWS Account**.
4. AWS Quick Create opens in a new tab with all technical parameters filled.
5. Customer signs in to the intended AWS account, reviews the template, checks
   the IAM acknowledgement, and creates the stack.
6. Customer waits for stack status `CREATE_COMPLETE`.
7. Customer opens the stack **Outputs** tab.
8. Customer copies the `RoleArn` output.
9. Customer pastes it into CloudCost and clicks **Verify & Connect**.
10. CloudCost verifies STS identity and redirects to the first audit view.

No customer access key, secret key, root credential, or AWS password is ever
requested.

## Customer connection procedure

1. User signs up or logs in.
2. The workspace redirects an unconnected user to `/connect-aws`.
3. User clicks **Open AWS setup**.
4. AWS Quick Create opens in a new tab with all technical parameters filled.
5. User signs in to the intended AWS account, reviews the template, checks
   the IAM acknowledgement, and creates the stack.
6. User waits for stack status `CREATE_COMPLETE`.
7. User opens the stack **Outputs** tab and copies the `RoleArn` output.
8. User pastes it into the app and clicks **Verify & Connect**.
9. The backend verifies STS identity and redirects to the workspace.

No access key, secret key, root credential, or AWS password is ever requested.

## Verification and troubleshooting

### `AWS connection setup is temporarily unavailable`

The backend could not generate a Quick Create URL. Confirm both variables are
present in the running backend:

```bash
docker compose exec -T backend sh -c \
'test -n "$CLOUDCOST_BACKEND_ROLE_ARN" && echo role-ok; test -n "$AWS_CLOUDFORMATION_TEMPLATE_V4_URL" && echo template-ok'
```

The template URL must start with `https://` and have a valid host.

### `ProfileNotFound`

An old container may still contain `AWS_PROFILE`. The current environment-key
Compose flow does not set it. Recreate the backend:

```bash
docker compose rm -sf backend
docker compose up -d --build backend
```

### Backend reports 502 during verification

Follow backend logs, retry once, and locate one of the safe internal log lines:

```bash
docker compose logs -f backend
```

```text
AWS backend-role bootstrap failed: code=...
AWS customer-role assumption failed: code=...
```

Interpretation:

- Backend bootstrap `AccessDenied`: local identity policy or backend role trust
  policy does not allow the first role hop.
- Customer role `AccessDenied`: backend role permission, customer trust
  principal, or customer External ID is wrong.
- `InvalidClientTokenId`/signature failure: local credentials are invalid,
  disabled, malformed, or missing a required session token.
- Role not found: stack has not completed or the wrong output was pasted.

### Template does not load in AWS

- Confirm the URL is a standard S3 HTTPS object URL.
- Confirm anonymous `s3:GetObject` works for the exact object in the current MVP
  hosting model.
- Confirm the uploaded object contains YAML, not an HTML error page.
- Confirm parameter names exactly match the template.

### Frontend is unhealthy

```bash
docker compose logs --tail=100 frontend
docker compose exec -T frontend wget -qO- http://localhost/
```

Nginx health is separate from backend AWS verification. A frontend log showing
`POST /api/aws-connections 502` only proves the proxy received the backend 502;
the AWS cause is in backend logs.


## Security checklist

- [ ] `.env` is ignored and absent from commits/build artifacts.
- [ ] Any credential exposed in chat/logs/tickets has been deactivated and
      replaced.
- [ ] No root-user access keys exist.
- [ ] Local bootstrap user can only assume `CloudCostBackendRole`.
- [ ] `CloudCostBackendRole` has no `AdministratorAccess`.
- [ ] `CloudCostBackendRole` can only assume the expected customer role name.
- [ ] Customer role has explicit read actions, never managed `ReadOnlyAccess`.
- [ ] Customer role trust names the exact backend role and requires External ID.
- [ ] One random External ID exists per customer connection.
- [ ] S3 public policy covers only the versioned template object.
- [ ] Database password is long, unique, and environment-specific.
- [ ] `JWT_SECRET` is long, random, and different per environment.
- [ ] RDS is in private subnets, not publicly accessible, and its security
      group allows 5432 only from the backend (EC2 SG / EKS node or pod SG).
- [ ] RDS connections use TLS (`DB_SSLMODE=require` or `verify-full`).
- [ ] RDS credentials come from Secrets Manager / a Kubernetes Secret, not git.
- [ ] Production uses workload credentials, not local static access keys.
- [ ] AI-generated commands are presented for review and never auto-executed.
- [ ] Cost Explorer remains one request per manual audit; no background polling.


## Known limitations

- The JWT is stored in `localStorage` and there is no refresh token or
  server-side revocation. XSS prevention and the Content Security Policy remain
  critical. There is no email verification or password reset flow.
- Database schema creation is embedded in startup rather than migrations.
- WebSocket progress is in-memory and not shared between backend replicas.
- Analysis execution is synchronous within the API worker. A production system
  should use a durable job queue for long scans.
- No rate limiting or account-level audit quota is implemented.
- Cost Explorer results are cached only in memory for the current request and
  are not reused between audits.
- The customer role template includes permissions for near-term scanners that
  are not all consumed by the current implementation.

## Moving the backend role to another AWS account

Moving the vendor/backend AWS account changes the trusted principal ARN in every
customer stack. It is not only an `.env` change.

Follow [AWS Account Migration Runbook](docs/AWS_ACCOUNT_MIGRATION.md) for the
complete preparation, customer update, validation, rollback, and cleanup
procedure.

## Capstone tasks

Suggested milestones — each maps to a cohort module:

1. **Linux & networking** – provision a VPC with public/private subnets, NAT,
   and security groups; RDS in private subnets only.
2. **Git** – trunk-based flow with protected `main`, PR reviews, conventional commits.
3. **Docker** – multi-stage images, non-root users, image scanning, smaller base images.
4. **CI/CD** – extend `cicd.yml`: push images to ECR on tags, deploy to EC2 or
   EKS with environment approvals; never store long-lived AWS keys (use GitHub OIDC).
5. **AWS** – RDS (Multi-AZ optional), Secrets Manager for DB credentials, the
   backend IAM role, S3 bucket for the CloudFormation templates, ALB + ACM TLS.
6. **Kubernetes** – Deployments, Services, Ingress (ALB controller), IRSA or
   Pod Identity for `CloudCostBackendRole`, External Secrets for RDS, HPA,
   readiness probes on `/api/health`.
7. **Observability** – structured logs, Prometheus metrics, Grafana dashboards,
   CloudWatch alarms on RDS CPU/connections, alerting on 5xx rates.
8. **Security** – TLS everywhere, RDS `verify-full`, least-privilege IAM,
   container/image scanning, rate limiting, secrets rotation.
