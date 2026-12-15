# Ewake — self-hosted deployment

Terraform to deploy Ewake into your own AWS account: your VPC, your RDS, your
ECS cluster, your Neo4j volume.

The deployment pulls container images and frontend assets from Ewake's ECR and
S3. Ewake grants your account access before your first apply. Nothing else
leaves your account at runtime.

Application documentation is at [docs.ewake.ai](https://docs.ewake.ai/).
For upgrades of an existing deployment, see [UPGRADING.md](UPGRADING.md).

## Prerequisites

| # | What you need |
| - | ------------- |
| 1 | Terraform >= 1.11 and the AWS CLI, authenticated as the same principal |
| 2 | A dedicated AWS account in `eu-west-3` |
| 3 | A domain delegated to a Route53 hosted zone in that account |
| 4 | An OIDC identity provider |
| 5 | Bedrock model access in `eu-west-3` |
| 6 | A Lambda memory quota of 10240 MB |
| 7 | Network access to the deployment, if it is private |

**Region.** `eu-west-3` (Paris) is the only supported region. Terraform rejects
any other at `plan`. Contact Ewake if you need a different one.

**Domain.** For example `ewake.example.com`. The install creates an ACM
certificate and validates it against the zone. If you cannot delegate a public
zone to this account, contact Ewake.

**Identity provider.** Okta, Entra ID, Google Workspace, Auth0, or any
spec-compliant OIDC provider. You can also start without one: Ewake then serves
a username and password form, and the install generates an admin password into
Secrets Manager under `ewake/<tenant_name>/<company.name>/app`, key
`ADMIN_PASSWORD`.

**Bedrock.** Contact Ewake for the current list of models. Your AWS account
owner must accept the Marketplace agreement for each one, because that accepts
the vendor's licence terms for your account. Enable all of them.

**Lambda memory quota.** A new AWS account caps Lambda memory at 3008 MB. The
Lambda that runs investigations is sized at the 10240 MB maximum, because an
investigation can fan out to sub-agents and its peak demand is not knowable in
advance. On a capped account the apply fails with

```
ValidationException: 'MemorySize' value failed to satisfy constraint:
Member must have value less than or equal to 3008
```

Raise it before you apply — AWS Support, **Service limit increase → Lambda**,
asking for a function memory limit of 10240 MB in `eu-west-3`. It is usually
granted the same day.

AWS does not expose this limit through an API, so there is no command that
answers it directly. A useful hint is the account's concurrency, which AWS
restricts alongside memory on a new account:

```sh
aws lambda get-account-settings --query 'AccountLimit.ConcurrentExecutions'
```

`1000` is the unrestricted default. Anything lower means the account is still
capped, and its memory limit is almost certainly 3008 as well.

If you cannot raise it, set `reactive_lambda_memory_mb = 3008` and apply. The
deployment works, but a large investigation may still run out of memory. Raise
the quota and then the variable when you can.

**Network access.** Only if you set `alb_internal = true`. See
[Private deployments](#private-deployments).

## Setup

### State bucket

Terraform needs a versioned S3 bucket for state before `init`:

```sh
export AWS_REGION=eu-west-3
aws s3 mb "s3://your-company-ewake-state" --region "$AWS_REGION"
aws s3api put-bucket-versioning \
  --bucket "your-company-ewake-state" \
  --versioning-configuration Status=Enabled
```

The Terraform principal needs `s3:GetObject`, `s3:PutObject` and
`s3:DeleteObject` on this bucket.

The state holds no secret value: it holds the ARN of each secret, and never a
password, a key or an SSO client secret. See [Secrets](#secrets). It still
describes your whole deployment, so enable server-side encryption and restrict
access to the Terraform operator.

### Route53 hosted zone

Create the zone in this account, then delegate to it from your registrar or
parent zone:

```sh
ZONE_ID=$(aws route53 create-hosted-zone \
  --name "ewake.example.com" \
  --caller-reference "ewake-$(date +%s)" \
  --query 'HostedZone.Id' --output text | sed 's|/hostedzone/||')

aws route53 get-hosted-zone --id "$ZONE_ID" \
  --query 'DelegationSet.NameServers' --output text
```

Add those four NS records at your registrar. Confirm delegation resolves before
you apply — certificate validation waits for it:

```sh
dig +short NS ewake.example.com @8.8.8.8
```

### DLM role

`AWSDataLifecycleManagerDefaultRole` is an account-global name that AWS creates
itself the first time Data Lifecycle Manager is used. If this account already
has it, the first apply fails with `EntityAlreadyExists`.

```sh
aws iam get-role --role-name AWSDataLifecycleManagerDefaultRole
```

`NoSuchEntity` means there is nothing to do. Otherwise set:

```hcl
create_dlm_default_role = false
```

The Neo4j snapshot policy references the role by name either way. Importing it
instead also works, and leaves this deployment managing a role it shares with
the rest of the account:

```sh
terraform import 'aws_iam_role.dlm_default[0]' AWSDataLifecycleManagerDefaultRole
```

## Configuration

Copy `terraform.tfvars.example` to `terraform.tfvars`:

```hcl
aws_region  = "eu-west-3"
tenant_name = "yourcompany"

company = {
  name      = "yourcompany"
  public_id = "yourcompany"

  allowed_domains = ["yourcompany.com"]

  sso_connectors = ["google"]
}

app_image_tag  = "ewake-v1.0.0"
root_domain    = "ewake.example.com"
hosted_zone_id = "Z0123456789ABCDEFGHIJ"
azs            = ["eu-west-3a", "eu-west-3b"]
```

`tenant_name` and `company.name` are lowercase letters and digits only, starting
with a letter. Maximum 21 and 33 characters.

`app_image_tag` is required and must name a version. A moving tag such as
`stable` is rejected: only an apply from this repository migrates the database,
and the application refuses to serve an older schema. Each release of this
repository states the minimum version it needs.

Name a recent build rather than copying the line above unchanged. Ewake keeps a
limited number of them, so a version eventually stops being pullable and an
apply pinned to it fails — the release notes list what is current.

| Variable | Default | Notes |
| --- | --- | --- |
| `vpc_cidr` | `10.10.0.0/16` | Changing it later needs a rebuild, not an apply |
| `rds_instance_class` | `db.t4g.small` | Increase for larger teams |
| `rds_multi_az` | `true` | `false` costs less in non-production |
| `neo4j_instance_type` | `t4g.small` | Must be a Graviton (arm64) type |

## Cost options

Two settings exist only to let you trade cost against something you may not
need. Both are safe to leave alone.

`container_insights` sends the ECS Container Insights metrics, billed per metric
series. It is `false`, because nothing in this deployment reads them. Per-task
CPU and memory come from the free `AWS/ECS` namespace either way, so turning it
on buys the per-container breakdown in the ECS console and nothing else.

`vpc_interface_endpoints` carries this deployment's AWS API calls — SSM, Secrets
Manager, ECR and CloudWatch Logs — over PrivateLink endpoints inside the VPC.
Left unset it is on where this deployment creates the VPC, because that is the
only path that works when egress through the NAT gateway is filtered, and SSM is
how you reach a private deployment at all. It is off where `existing_network`
supplies the VPC, since a managed VPC usually has these endpoints already and
AWS rejects a second one for the same service with private DNS. Each endpoint
bills hourly in every availability zone you run.

Set it to `false` only when egress from the private subnets is unrestricted. The
same calls then go out through the NAT gateway, which charges for data processed
rather than by the hour, so image pulls move from free to metered. If you are
unsure whether your egress is filtered, leave it on: the failure mode is a
deployment that cannot pull an image or reach Secrets Manager, and you will meet
it on the next task replacement rather than at apply time.

## Private deployments

By default the load balancer is internet-facing. To keep the deployment private,
set both:

```hcl
alb_internal      = true
alb_ingress_cidrs = ["10.10.0.0/16"]   # your vpc_cidr, or a VPN range
```

`alb_internal` moves the load balancer to the private subnets.
`alb_ingress_cidrs` is what refuses a packet. Either one alone leaves a gap.

> **Choose `alb_internal` before your first apply.** A load balancer's scheme is
> immutable in AWS and cannot be changed on a running deployment. Contact Ewake
> if you need to change it. `alb_ingress_cidrs` can be edited at any time.

### Transit gateway

Use this when the deployment is private and users reach it from your corporate
network or VPN.

```hcl
transit_gateway_id     = "tgw-0123456789abcdef0"
transit_gateway_routes = ["10.38.0.0/23"]
alb_ingress_cidrs      = ["10.10.0.0/16", "10.38.0.0/23"]
```

This deployment creates the VPC attachment and adds a route per CIDR to every
private route table. The gateway owner provides the rest:

1. The transit gateway, shared with this account through AWS RAM.
2. Acceptance of the VPC attachment this deployment creates.
3. Association and propagation for the attachment in the gateway's route table.
4. A route back to `vpc_cidr` from your network.
5. The client CIDRs, for `transit_gateway_routes` and `alb_ingress_cidrs`.
6. DNS resolution for `company_host` to the load balancer's private addresses.

Items 3 and 4 are automatic if the gateway has default route table association
and propagation enabled. `terraform output vpc_id` and
`terraform output vpc_cidr` give the values the gateway owner needs.

### Deploying into a VPC you already have

Everything above assumes this deployment builds its own VPC. If your addressing
is planned centrally — a landing zone, a network account, ranges that must not
collide with production — supply a VPC instead and it will build none:

```hcl
existing_network = {
  vpc_id             = "vpc-0123456789abcdef0"
  private_subnet_ids = ["subnet-0aaa...", "subnet-0bbb..."]

  # Optional. Used for the S3 gateway endpoint and create_nat_gateway, both of
  # which are skipped without them rather than writing routes into tables you
  # did not name.
  private_route_table_ids = ["rtb-0aaa...", "rtb-0bbb..."]
}

alb_internal      = true
alb_ingress_cidrs = ["10.0.0.0/8"]   # the ranges your users reach it from
```

No VPC, subnets, internet gateway, NAT gateways, route tables or routes are
created, unless you ask for egress (below). `azs`, `vpc_cidr` and `transit_gateway_id` stop applying — the zones
come from the subnets you name, the addressing is yours, and attaching the VPC
to your network is something you have already done. Setting
`transit_gateway_id` in this mode is refused rather than ignored.

What the subnets have to provide, none of which this deployment can check for
you:

1. **Egress.** Private subnets with a route to the internet or to an approved
   proxy. Images are pulled from Ewake's registry, Bedrock is called for every
   agent run, and connected integrations are reached outbound. No NAT gateway is
   created unless you set `create_nat_gateway` (below). Without egress nothing
   starts, and the first symptom is an image pull timeout, or a task that cannot
   read its secrets, that reads like a permissions problem.
2. **Two availability zones.** At least one private subnet in each. The load
   balancer and the database both require it. Checked at plan.
3. **Free addresses.** Eight per subnet for the load balancer, plus one per ECS
   task and per Lambda ENI. A subnet with a handful left will fail at apply.
4. **A route in, and back out.** However users reach the dashboard — VPN,
   transit gateway, peering — the deployment's subnets have to be on it.

Interface endpoints are off by default in this mode: a VPC like this usually has
them already, and AWS refuses a second endpoint for the same service with
private DNS enabled. Set `vpc_interface_endpoints = true` if yours does not have
them and egress is filtered.

#### If the VPC has no way out

A VPC used only for private or VPN-reached workloads can have no internet route
at all. Interface endpoints get the install through — secrets, image pulls and
logs — but Bedrock, Slack and GitHub still need the internet. Ask for NAT
gateways instead:

```hcl
existing_network = {
  vpc_id                  = "vpc-0123456789abcdef0"
  private_subnet_ids      = ["subnet-0aaa...", "subnet-0bbb..."]
  private_route_table_ids = ["rtb-0aaa...", "rtb-0bbb..."]

  create_nat_gateway = true

  # Where the NAT gateways go. Either subnets you already route to an internet
  # gateway...
  # public_subnet_ids = ["subnet-0ccc...", "subnet-0ddd..."]
  #
  # ...or free ranges in the VPC that this deployment turns into public
  # subnets, one NAT gateway each. One is enough; add a second, in the other
  # zone, only if egress must survive losing a zone.
  public_subnet_cidrs = ["10.20.8.0/28"]

  # With public_subnet_cidrs, the VPC's internet gateway if it already has one.
  # Leave unset and one is created; a VPC takes only one, so naming the wrong
  # one or omitting an existing one fails at apply.
  # internet_gateway_id = "igw-0123456789abcdef0"
}
```

The deployment then adds a `0.0.0.0/0` route to each table in
`private_route_table_ids`, pointing at the NAT gateway in the same zone as the
subnets it serves. It never replaces a route of yours: a table that already has
a default route to anything other than a NAT gateway is refused at plan, because
that table already has a way out and every other workload on it would be moved
onto ours. List tables that serve only this deployment's subnets.

Each NAT gateway bills hourly plus per GB. This does not open anything inbound:
the dashboard stays wherever `alb_internal` and `alb_ingress_cidrs` put it.

Every CIDR on the VPC is admitted to the security groups, not just the primary,
so a secondary range works without further configuration.

> **This is a first-apply decision.** Moving a running deployment into a
> different VPC replaces its subnets, and with them the load balancer, the
> database and the graph store. It is a rebuild, not an apply. Contact Ewake
> before attempting it.

### Inbound webhooks

A private load balancer has no route from the internet, so Slack and Datadog
cannot deliver to it. The dashboard is unaffected.

If you already run a public entry point, point it at the load balancer and name
it:

```hcl
public_inbound_base_url = "https://ewake-inbound.example.com"
```

Otherwise set `public_inbound_gateway = true`. The deployment then creates an
API Gateway that routes only these paths. Anything else returns 404:

| Path | Called by |
| ---- | --------- |
| `POST /api/v1/slack/events` | Slack |
| `POST /api/v1/slack/interactive` | Slack buttons and modals |
| `POST /api/v1/alerts/{type}` | A hosted alerting vendor: Datadog, incident.io, FireHydrant, Sentry |
| `POST /api/v1/alerts/{type}/{sourceId}` | A webhook set up on one on-call flow |
| `POST /api/v1/github/events` | Your GitHub App, if it has a webhook |
| `GET /android-chrome-512x512.png` | Slack, rendering a message block |
| `POST /api/v1/events/deployment` | your CI |

Alertmanager and a Grafana you run yourself send from inside your network, so
the dashboard gives them the private address instead.

The dashboard, the API and SSO are not routed. Reach those over your own
network.

With `alb_internal = true` and neither of the two set, `terraform plan` prints
a warning: Slack and Datadog would be registered against the private host, and
nothing they send would arrive. Ignore it if you connect neither.

## Using a database you already have

By default this deployment creates its own RDS Postgres instance. If you
provision databases centrally — your own standards, your own backups, your own
sizing — hand one over instead:

```hcl
existing_database = {
  identifier        = "ewake-prod"
  master_secret_arn = "arn:aws:secretsmanager:eu-west-3:123456789012:secret:..."

  # Optional. Naming your instance's security group lets this deployment add the
  # two ingress rules it needs. Leave it out and add them yourself.
  security_group_id = "sg-0123456789abcdef0"
}
```

No instance, subnet group or database security group is created. The instance must be RDS Postgres, version 18 or later, in this
account and region.

### What this deployment still does to your instance

It creates its own database inside it, named after `company.public_id`, and two
roles named after `company.name` — one that owns the database, one read-only. The
same thing it does to an instance it creates itself, through the same Lambda,
which runs once at first apply.

It gives this deployment an instance to itself, in practice. It does not drop
anything, but it expects the database and role names to be free.

### What it needs from you

**The master credentials**, in a Secrets Manager secret shaped like:

```json
{ "username": "postgres", "password": "..." }
```

A secret that RDS manages for you works as-is. Read once, at first apply, to
create the database and the roles above — after that this deployment uses the
roles it made, not the master user.

> If that secret is encrypted with a customer-managed KMS key, the key policy
> must let this deployment's roles decrypt it. A denial here looks like a Lambda
> that times out rather than an error that names the key.

**Network reach.** The instance has to be reachable on its port from the private
subnets the tasks and the bootstrap Lambda run in. Give `security_group_id` and
the rules are added to your group for you — as individual rules, so nothing else
on that group is touched and nothing of yours is ever removed. Leave it out and
allow the deployment's task and bootstrap security groups yourself; both are
printed by `terraform output`.

### What stays yours

Backups, snapshots, retention, Multi-AZ, instance class, storage, maintenance
windows, parameter groups, deletion protection, and the master password. None of
them appear in this repository's variables, and `rds_instance_class`,
`rds_storage_gb`, `rds_multi_az` and `rds_snapshot_identifier` all stop applying.
Rotating the master password after the first apply is safe: it is not read again.

## First apply

```sh
terraform init \
  -backend-config="bucket=your-company-ewake-state" \
  -backend-config="key=ewake/terraform.tfstate" \
  -backend-config="region=eu-west-3"

terraform plan
terraform apply
```

The first apply takes about 15 to 20 minutes.

> **On a new install the first apply fails once**, on the `db-migrate` task,
> with an error about assuming a role. The role is correct; IAM has not finished
> propagating it. Run `terraform apply` again. If it fails a third time, contact
> Ewake.

When it completes, `terraform output dashboard_url` is your dashboard URL.

## Secrets

Every secret of the deployment is in Secrets Manager in your account, under
`ewake/<tenant_name>/`. Terraform creates each secret and holds its ARN. No
secret value is in the plan or in the state. To check it on your own
deployment:

```sh
password=$(aws secretsmanager get-secret-value \
  --secret-id "ewake/<tenant_name>/<company.name>/db" \
  --query SecretString --output text | jq -r .password)
terraform state pull | grep -cF "$password"   # prints 0
```

| Secret | Holds | Who writes the value |
|---|---|---|
| `ewake/<tenant_name>/rds/master` | The database master user and password | The install |
| `ewake/<tenant_name>/<company.name>/db` and `db-readonly` | The two database roles | The install |
| `…/neo4j-password` | The Neo4j password | The install |
| `…/app` | `ADMIN_PASSWORD`, `JWT_SECRET`, `DEX_CLIENT_SECRET`, `ORCHESTRATOR_SECRET` | The install |
| `…/sso/<connector-id>` | One SSO connector, with its client secret | You. See [Configure SSO](#configure-sso) |
| `…/github-app` | The GitHub App credentials | The dashboard, or Terraform. See [GitHub](#github) |
| `…/telemetry` | The HTTP headers of each telemetry destination. `{}` until you fill it | You. See [Telemetry](#telemetry) |
| `…/integrations/*` | The tokens of each integration | The dashboard |

"The install" is the bootstrap Lambda, `<tenant_name>-rds-bootstrap`, which runs
in your VPC. During `terraform apply` it generates each password with Python's
`secrets` module and writes it to its secret. It fills a secret only where a
value is missing, so a later apply changes no password.

Do not change a secret by hand while `terraform apply` runs. When the install
writes a secret, it writes the whole value from what it read a moment before,
so a change made in between is lost.

Each runtime reads its secrets itself. ECS injects them into the dashboard task
when the task starts. Each Lambda reads them from Secrets Manager at cold
start: its environment holds a `SECRET_ENV` variable with the ARNs, and no
value.

Two values pass through Terraform, and it stores neither. Both use a write-only
argument, which Terraform keeps out of the plan and the state:

- The database master password. Terraform reads it from its secret for the
  length of a plan or an apply, and hands it to RDS. So the Terraform principal
  needs `secretsmanager:GetSecretValue` on `ewake/<tenant_name>/rds/master`.
- The GitHub App private key and webhook secret, when you seed the App from
  Terraform. They come from your variables and go to the App's secret.

### Rotate a database password

Write the new password to the secret, have the bootstrap Lambda apply it to the
role, then restart what reads it:

```sh
aws secretsmanager put-secret-value \
  --secret-id "ewake/<tenant_name>/<company.name>/db" \
  --secret-string "$(aws secretsmanager get-secret-value \
      --secret-id "ewake/<tenant_name>/<company.name>/db" --query SecretString --output text \
    | jq -c --arg p "$(aws secretsmanager get-random-password --password-length 32 \
        --exclude-punctuation --query RandomPassword --output text)" '.password = $p')"

terraform apply -replace='module.company.aws_lambda_invocation.bootstrap_db'

aws ecs update-service \
  --cluster <tenant_name> --service <company.name> --force-new-deployment
```

Running Lambdas keep their open connections. Each one reads the new password at
its next cold start.

## Post-install

### Configure SSO

Login needs at least one SSO connector. This is one apply, one secret write and
one restart.

**1. Create the secret.** List the connector ID in `sso_connectors` and apply.
The apply creates the secret with a placeholder in it. The dashboard comes up,
but nobody can log in yet. This is expected.

```hcl
company = {
  # ...
  sso_connectors = ["google"]   # or "okta", "github"
}
```

**2. Register the application and write the secret.** In your identity provider,
register an OIDC application with this redirect URI:

```
https://<company.name>.<root_domain>/sso/callback
```

Then write the connector JSON to
`ewake/<tenant_name>/<company.name>/sso/<connector-id>`:

```sh
cat > connector.json << 'EOF'
{
  "type": "oidc",
  "id": "okta",
  "name": "Okta",
  "config": {
    "issuer": "https://yourcompany.okta.com",
    "clientID": "0oa...",
    "clientSecret": "...",
    "redirectURI": "https://yourcompany.ewake.example.com/sso/callback",
    "scopes": ["openid", "profile", "email"]
  }
}
EOF

aws secretsmanager put-secret-value \
  --secret-id "ewake/yourcompany/yourcompany/sso/okta" \
  --secret-string file://connector.json
```

Use `"type": "google"` or `"type": "github"` for those providers. For Microsoft
Entra, use `"issuer": "https://login.microsoftonline.com/<tenant-id>/v2.0"` with
a specific tenant ID, not `common`.

**3. Restart the dashboard service:**

```sh
aws ecs update-service \
  --cluster <tenant_name> --service <company.name> \
  --force-new-deployment
```

The service reads each connector from its secret when a task starts. Terraform
never reads it, so no second apply is needed, and the client secret is not in
the Terraform state or in the task definition. To rotate a client secret later,
write the secret again and restart the service the same way.

**Keeping the password login.** Once a connector is set, the login page shows
only the SSO buttons. To keep the username and password form next to them, for
the admin password in Secrets Manager:

```hcl
company = {
  # ...
  password_login = true
}
```

**Email domains.** SSO admits users of the domains in `company.allowed_domains`.
Put your own domain first, then any other domain, for example a subsidiary or a
contractor:

```hcl
company = {
  # ...
  allowed_domains = ["yourcompany.com", "example-subsidiary.com"]
}
```

The first person to sign in with SSO becomes the admin of the deployment, on any
domain of the list, when it has no other user yet. Each person after them signs in
as a member. So sign in yourself before you share the URL, and never list a public
domain such as `gmail.com`.

Before `ewake-v1.3.0`, only a person of the first domain can become the admin, and
the dashboard keeps the first domain of the install. So on an older version, do not
change the first entry of the list: add each new domain after it. On any version, a
change of the first entry also runs the seed again. The seed sets the
`ewake@ewake.ai` user back to active, to admin and to the password in the secret.

For a Google connector, also add each domain to `hostedDomains` in its
connector JSON, or Dex refuses them at sign-in.

More than one domain needs `app_image_tag` `ewake-v0.240.0` or later, and
`password_login` needs `ewake-v0.243.0` or later. An older version ignores them.
Apply, then redeploy as in step 3.

`company.domain` and `company.allowed_email_domains` are the older form of this
list. They still work, and a later major version removes them. See
[UPGRADING.md](UPGRADING.md).

### Connect integrations

Slack, Datadog, GitLab, Grafana, Prometheus, Loki, Jira, Linear and PagerDuty
are configured from the dashboard. See [docs.ewake.ai](https://docs.ewake.ai/).

Credentials are stored in Secrets Manager in your account.

Notion connects with a workspace access token pasted into the dashboard, the
same as the tools above.

GitHub SSO, Microsoft SSO and Google SSO are not available as *integrations* in
self-hosted deployments yet. They are unrelated to signing in, which uses your
own OIDC provider — see Prerequisites.

#### GitHub

GitHub is read through a GitHub App installed on your organisation. There is no
token form: reads use installation tokens, minted on demand and never stored.

There are two ways to get the App, and you do not have to choose before you
apply.

**Register it from the dashboard (no Terraform).** Go to **Integrations →
GitHub**, give it your organisation login, and the dashboard sends you to GitHub
with a prepared manifest. GitHub creates the App and hands the credentials back
to your deployment, which writes them to
`ewake/<tenant_name>/<company.name>/github-app` in your own account. No private
key ever passes through Terraform, your state file, or whoever runs the apply.
Registering an App this way needs no apply and no restart.

**Or seed it from Terraform**, if you already have an App you want to reuse:

```hcl
github_app_client_id = "Iv23li..."
github_app_slug      = "yourcompany-ewake"

github_app_private_key = <<-EOT
-----BEGIN RSA PRIVATE KEY-----
MIIEowIBAAKCAQEA...
-----END RSA PRIVATE KEY-----
EOT
```

A `.tfvars` file takes literal values only — `file()` and every other function
is rejected there with `Error: Function calls not allowed` — so paste the PEM as
a heredoc. To keep it in its own file, pass it through the environment instead:

```sh
export TF_VAR_github_app_private_key="$(cat yourcompany-ewake.private-key.pem)"
terraform apply
```

Set all three or none. One or two fails the plan rather than half-enabling the
feature.

If the App has a webhook, also set `github_app_webhook_secret` to the value of
its **Webhook secret** field, so the deployment can check each delivery. It is
optional, and the plan refuses it without the three variables above.

Terraform sends the private key and the webhook secret to Secrets Manager and
stores neither in the plan nor in the state. So it cannot see that one of them
changed. After you change any of the four `github_app_*` values, raise
`github_app_secret_version` by one, and the next apply writes the secret again:

```hcl
github_app_secret_version = 2
```

The key is still in your `terraform.tfvars` or your shell, which is the reason
to prefer registering from the dashboard.

Either way, once the App exists the GitHub card gains an **Install** action.
Install it on the organisation, not on your user account: the deployment reads
an organisation and refuses a personal installation.

Requires `app_image_tag` at `ewake-v0.182.0` or later.

#### CloudWatch

Reading CloudWatch logs and metrics needs a sidecar container. It is off by
default because it runs permanently alongside the dashboard.

The sidecar does not read CloudWatch with the task's own permissions. It asks
the dashboard which roles to assume, and the dashboard answers with the
CloudWatch integrations you have connected.

**Connect the integration first, then turn the sidecar on.** In that order:

1. Create the role described below.
2. In the dashboard, go to **Integrations → CloudWatch** and connect it with the
   role ARN, your external ID, and the region.
3. Then set the flag and apply:

   ```hcl
   company = {
     # ...
     features = {
       cloudwatchMcpSidecar = true
     }
   }
   ```

<!-- prettier-ignore -->
> **The order matters.** The sidecar asks the dashboard for its configuration on
> startup, and gives up if the answer is that no integration exists. Started
> first, it stops within a second and is not restarted — and connecting an
> integration afterwards does not bring it back. Nothing else breaks if you get
> this wrong: the container is not essential, so the dashboard is unaffected.
> Connect the integration, then force a new deployment of the reactive service:
>
> ```sh
> aws ecs update-service \
>   --cluster <tenant_name> --service <company.name> \
>   --force-new-deployment
> ```

The role is yours to create, in whichever account holds the logs you want read.
Two requirements:

- **Its name must start with `EwakeCloudWatchReadOnly`.** The task role is
  allowed to assume that prefix and nothing else.
- **Its trust policy must allow the deployment's task role**, which is
  `arn:aws:iam::<account>:role/<tenant_name>-<company.name>-task`, with a
  `sts:ExternalId` condition matching the external ID you enter in the
  dashboard. Generate that value yourself; it is a shared secret, not an
  identifier.

`CloudWatchReadOnlyAccess` and `CloudWatchLogsReadOnlyAccess` are enough to
attach to it.

### Agent traces in Braintrust

Ewake can send a trace of every agent run to a Braintrust project you own, with
your own API key. It is off by default. Without it, the deployment traces no
agent run.

1. Create an API key in Braintrust.
2. Store it in Secrets Manager in this account and in `aws_region`, as a plain
   string, not as JSON. The Lambdas read it in their own region only:

   ```sh
   aws secretsmanager create-secret \
     --name ewake/braintrust-api-key \
     --secret-string "$BRAINTRUST_API_KEY" \
     --query ARN --output text
   ```

3. Set the ARN it prints, and apply:

   ```hcl
   company = {
     # ...
     braintrust = {
       api_key_secret_arn = "arn:aws:secretsmanager:eu-west-3:123456789012:secret:ewake/braintrust-api-key-AbCdEf"
       project            = "ewake" # optional, default "ewake"
     }
   }
   ```

The plan changes the environment of the two Lambdas that run agents, and gives
the task role read access to that one secret. Terraform reads only the ARN. The
key is in no environment variable and not in the Terraform state: each Lambda
reads it from Secrets Manager before its first run.

`project` is the Braintrust project the traces go to. Braintrust creates it on
the first trace if it does not exist.

Leave `app_url` unset in the usual case. The deployment then signs in at
`https://www.braintrust.dev` and sends the traces to the data plane of your
Braintrust organization, whether Braintrust runs it or you do.

Set `app_url` only when you host the data plane and the deployment must reach
it alone, with no call to `www.braintrust.dev`. Use your data plane's API URL,
from **Settings → Data plane** in Braintrust:

```hcl
braintrust = {
  api_key_secret_arn = "arn:aws:secretsmanager:..."
  app_url            = "https://braintrust-api.example.com"
}
```

Your data plane must then answer the sign-in for Braintrust. Braintrust's
[networking guide](https://docs.braintrust.dev/admin/self-hosting/configure/networking)
covers this in "Constrain SDKs to the data plane". To check it, this request
must return your organization:

```sh
curl -X POST "https://braintrust-api.example.com/api/apikey/login" \
  -H "Authorization: Bearer $BRAINTRUST_API_KEY"
```

**What the traces carry.** One trace is one agent run. It holds every sub-agent
run, every model call with its full prompt and response, every tool call with
its input and output, the token counts, and the errors. Tool output is what the
agent read from your integrations: log lines, metrics, code, tickets and
messages. The deployment redacts nothing, so treat the Braintrust project as
holding the same data as those integrations. The deployment does not trace the
few model calls outside an agent run, such as the classification of a Slack
message.

**Requirements.**

- The Lambdas reach Braintrust from the private subnets. A VPC with no internet
  route needs NAT gateways (see [If the VPC has no way out](#if-the-vpc-has-no-way-out)),
  unless `app_url` points at a data plane that is reachable inside your network.
- A secret encrypted with the default `aws/secretsmanager` key needs nothing
  more. With a customer-managed KMS key, allow the task role,
  `arn:aws:iam::<account>:role/<tenant_name>-<company.name>-task`, to use
  `kms:Decrypt` on it.

When a Lambda cannot read the secret, the run completes without a trace in
Braintrust, and the Lambda logs `Failed to register a tracing exporter`.
The next run reads the secret again.

A Lambda reads the key once per container and keeps it. After you rotate the
key, a container that is already running uses the old key until AWS replaces
it. Keep the old key valid until then, or replace every container at once with
a configuration update of both functions:

```sh
for fn in reactive scheduled; do
  aws lambda update-function-configuration \
    --function-name "<tenant_name>-<company.name>-$fn" \
    --description "Braintrust key rotated"
done
```

The next `terraform plan` shows the description change and sets it back.

To turn it off, remove the `braintrust` block and apply.

### Telemetry

The deployment can send metrics about itself to Ewake. Ewake uses them to see
that your deployment is up and that its work succeeds, so it can act on a
failure before you report it. It is off by default: until you turn it on, the
deployment sends nothing and opens no connection to Ewake.

#### What is sent, and what is not

- **Only the metrics in the table below.** The list is closed. The application
  cannot send another metric, and Ewake's endpoint drops anything outside it.
- **Numbers with labels from fixed lists.** No label holds free text.
- **Nothing from your systems.** No log line, trace, prompt, alert or incident,
  and no text that the model wrote. No name of your services, users or hosts.
- **Verdicts as counts only.** The `usage` group counts how many alerts got each
  verdict, such as `noise` or `incident`. It never carries the alert, its cause
  or the answer.
- **No name of a tool you define.** A tool from your own MCP server or OpenAPI
  spec is counted as `mcp` or `openapi`.

The metrics come in two groups, and you choose each one:

| Group | What it says |
| --- | --- |
| `system` | Whether the processes of the deployment run and answer |
| `usage` | Whether the agent's work succeeds: its model calls, its tools and its runs, and how its alert investigations end |

#### Turn it on

It needs `app_image_tag` `ewake-v1.0.0` or later. An older application
ignores the setting.

1. Ask Ewake for the credentials of your deployment. Ewake sends you one JSON
   value, of the form `{"ewake": {"authorization": "Basic ..."}}`.
2. Allow outbound HTTPS (port 443) from the private subnets to
   `telemetry.ewake.ai`. It is the only Ewake address the deployment calls.
3. Put that value in the telemetry secret of the deployment. The secret exists
   after the first apply of this release, and holds `{}` until you fill it:

   ```sh
   aws secretsmanager put-secret-value \
     --secret-id "ewake/<tenant_name>/<company.name>/telemetry" \
     --secret-string '{"ewake": {"authorization": "Basic ..."}}'
   ```

4. In `terraform.tfvars`, put the groups that Ewake gets in `metrics`, and
   apply:

   ```hcl
   telemetry_destinations = [
     { name = "ewake", endpoint = "https://telemetry.ewake.ai", metrics = ["system", "usage"] },
   ]
   ```

   `metrics` takes `["system"]`, `["usage"]`, both, or `[]` for none.

Do step 3 before step 4. The apply of step 4 changes the environment of the
dashboard task and of the Lambdas, so each one starts again and reads the
secret then. Each process that sends logs one line at its start, which you find
in CloudWatch Logs:

```
Telemetry is on  {"destinations":[{"name":"ewake","endpoint":"https://telemetry.ewake.ai","metrics":["system","usage"]}]}
```

To stop, set `metrics = []` and apply. The apply removes the telemetry settings
from the dashboard task and from the Lambdas. An entry with an empty `metrics`
list never reaches the application.

When only the secret changes, for example when Ewake gives you new credentials,
no apply runs and nothing starts again. Write the new value as in step 3, then
start the dashboard task again:

```sh
aws ecs update-service \
  --cluster <tenant_name> --service <company.name> --force-new-deployment
```

Each Lambda reads the new value at its next cold start.

#### Read the same metrics yourself

Add an OTLP/HTTP endpoint of your own to the list. Each entry chooses its own
groups:

```hcl
telemetry_destinations = [
  { name = "ewake", endpoint = "https://telemetry.ewake.ai", metrics = ["system"] },
  { name = "ours", endpoint = "http://otel-collector.internal:4318", metrics = ["system", "usage"] },
]
```

If your endpoint needs headers, add them to the same secret under the name of
the entry: `{"ewake": {...}, "ours": {"authorization": "Bearer ..."}}`. A
destination with no entry in the secret gets no header.

#### How it is sent

- **Format:** OpenTelemetry metrics over HTTP (OTLP), to the `endpoint` of each
  entry.
- **When:** the dashboard task sends once a minute. A Lambda sends when it
  finishes its work.
- **If a send fails:** it has one second. After that the process drops the
  numbers and logs a warning. No request and no agent run fails because of it.
- **Where Ewake keeps it:** in Datadog, on its EU site.

Ewake's endpoint adds the name of your company and the fact that the deployment
is self-hosted. It reads both from your credentials, never from what the
deployment sends.

#### The metrics

Every send carries three facts about its process: `service.name` (`reactive` for
the dashboard task, `reactive-lambda` for the agent Lambda, `scheduled` for the
background jobs), `service.version` (the Ewake version that runs) and
`service.instance.id` (a random ID that the process creates at its start).

| Metric | Group | Type | Labels | What it measures |
| --- | --- | --- | --- | --- |
| `ewake.up` | system | gauge | | `1` while the process runs |
| `ewake.http.requests` | system | counter | `status_class` | HTTP requests that the dashboard task answered |
| `ewake.http.duration` | system | histogram | `status_class` | How long each request took, in seconds |
| `ewake.message.count` | system | counter | `status` | Pieces of agent work that a Lambda finished |
| `ewake.message.duration` | system | histogram | `status` | How long each one took, in seconds |
| `ewake.message.queue_age` | system | histogram | | How long each one waited in the queue, in seconds |
| `ewake.scheduled.count` | system | counter | `lambda`, `status` | Runs of the background jobs, such as discovery and indexing |
| `ewake.scheduled.duration` | system | histogram | `lambda`, `status` | How long each run took, in seconds |
| `ewake.db.up` | system | gauge | | `1` when the application database answers within half a second, else `0` |
| `ewake.db.pool.waiting` | system | gauge | | Queries that wait for a free database connection |
| `ewake.runtime.rss` | system | gauge | | Memory of the process, in bytes |
| `ewake.runtime.heap_used` | system | gauge | | Memory of the JavaScript heap, in bytes |
| `ewake.runtime.event_loop_lag` | system | gauge | | Delay of the event loop, in seconds |
| `ewake.llm.calls` | usage | counter | `model`, `status` | Calls to a language model |
| `ewake.llm.duration` | usage | histogram | `model`, `status` | How long each call took, in seconds |
| `ewake.llm.tokens` | usage | counter | `model`, `type` | Tokens of the calls. In the list, not sent yet |
| `ewake.tool.calls` | usage | counter | `tool`, `status` | Calls the agent made to a tool |
| `ewake.tool.duration` | usage | histogram | `source`, `status` | How long each call took, in seconds |
| `ewake.run.count` | usage | counter | `status` | Workflow runs that ended |
| `ewake.run.duration` | usage | histogram | `status` | Time from the start of a run to its end, in seconds |
| `ewake.delivery.count` | usage | counter | `status` | Replies that the agent delivered. In the list, not sent yet |
| `ewake.verdict.count` | usage | counter | `verdict`, `confidence` | Alert investigations that ended with a verdict |
| `ewake.dispute.count` | usage | counter | `verdict` | Verdicts that a reader marked as wrong. The label is the verdict that the reader refused |
| `ewake.feedback.count` | usage | counter | `polarity` | Thumbs-up and thumbs-down votes on an answer |

A gauge is the value at the moment of the reading. A counter is how many times
something happened since the last send. A histogram is a count, a sum, and a
count for each bucket of a fixed scale from 5 ms to 10 minutes.

| Label | Values |
| --- | --- |
| `status_class` | `2xx`, `3xx`, `4xx`, `5xx` |
| `status` of agent work and of a delivery | `ok`, `failed` |
| `status` of a background job | `ok`, `failed`, `skipped`, `continued` |
| `status` of a model call | `ok`, `throttled`, `failed` |
| `status` of a tool call | `success`, `no_result`, `invalid_input`, `not_found`, `external_service_error`, `unexpected_error` |
| `status` of a run | `completed`, `failed` |
| `lambda` | The name of one of Ewake's background jobs, such as `knowledge-graph` or `datadog-log-analysis` |
| `model` | The ID of one of the Bedrock models that Ewake supports |
| `type` | `input`, `output`, `cache_read`, `cache_write` |
| `tool` | The ID of a built-in Ewake tool, such as `datadog-search-events`, or `mcp` or `openapi` for a tool you define |
| `source` | `code` for a built-in tool, `mcp`, `openapi` |
| `verdict` | `incident`, `act`, `watch`, `self_resolved`, `broken_monitor`, `noise`, `unknown` |
| `confidence` | `high`, `medium`, `low`: how much the evidence supports the cause that the agent gave |
| `polarity` | `positive`, `negative` |

The labels `tool` and `lambda` show which integrations the deployment uses.

#### When a release adds a metric

A later version of the application can add a metric. It always goes into one of
the two groups, so an upgrade never starts to send a kind of data that you did
not accept. The release notes of this repository name each new metric, and the
table above changes in the same tag. So before you upgrade with a group turned
on, read the table of the tag you move to.

### Schedule the ambient agents

Ambient agents are deployed as Lambdas, but their schedules are created from the
dashboard, not by Terraform. A new install has no schedules. See
[docs.ewake.ai](https://docs.ewake.ai/).

## Updating

Read [UPGRADING.md](UPGRADING.md) for the release you move to. Then check out the
repository tag that the release notes name, and run the upgrade script with the
release you want, with the AWS credentials of your `terraform apply`:

```sh
./upgrade.sh ewake-v1.6.0
```

The script:

1. Checks Terraform, the AWS CLI, your credentials, the version of the database and
   the release you ask for. It reads the names and the region of the deployment from
   your `terraform.tfvars`.
2. Takes a snapshot of the database.
3. Applies each release that the path needs. From a release before `ewake-v1.0.0`,
   it applies `ewake-v1.1.0` first: the start of that release converts data that
   later releases no longer convert. For each release it sets `app_image_tag` in
   `terraform.tfvars`, runs `terraform plan`, stops if the plan destroys or replaces
   the database, the Neo4j volume or the load balancer, asks you to confirm, and
   applies. After each apply it checks that the dashboard runs the release.
4. Prints the result of each one-time step, and checks that each runtime runs the
   release.

Each apply runs the database migrations first, then rolls the service, then runs
the one-time steps that are left.

A run that fails can run again with the same command. It continues from the release
that the dashboard runs. Each run takes a new snapshot, so pass `--no-snapshot` to a
second run. When a run stops, `terraform.tfvars` names the last release that the run
started to apply, or it is as the run found it.

| Option              | What it does                                                      |
| ------------------- | ----------------------------------------------------------------- |
| `--var-file <file>` | Reads another variables file. Default: `terraform.tfvars`.        |
| `--yes`             | Applies without the question.                                     |
| `--no-snapshot`     | Skips the snapshot. Use it when you took one yourself.            |

The script works on the Terraform workspace and the backend of your checkout, and it
needs your variables file on the machine. It writes `app_image_tag` to that file, so
commit the file afterwards if you keep it in a repository. If you apply from a
pipeline, UPGRADING.md → "From a pipeline" has the same steps as applies.

`app_image_tag` pins the server, its migrations, every Lambda and the sidecars
(Dex, log clustering and the CloudWatch MCP server), so the deployment moves as
one version.

### One-time steps

A one-time step is a script of the release that converts data, such as the
conversion of the old alert flows, routines and incident flows to the On-call setup.
[one_time_steps.tf](one_time_steps.tf) lists them. The first apply on a release that
has the script runs each step in its own ECS task, after the dashboard runs the
release. A step runs once for each deployment. If a step fails, the apply fails, and
the next apply runs that step again. Its log is in the log group of the dashboard,
under the stream prefix `one-time`.

If you ran a step by hand before, name it so that the apply does not run it again:

```hcl
one_time_steps_done = ["old-flows"]
```

## Tearing down

1. Disable RDS deletion protection:

   ```sh
   aws rds modify-db-instance \
     --db-instance-identifier <tenant_name> \
     --no-deletion-protection --apply-immediately
   ```

2. Remove the `prevent_destroy` lifecycle blocks from the Neo4j EBS volume
   (`modules/company_stack/neo4j.tf`) and the DLM role (`dlm.tf`). Snapshot the
   volume first if the graph data matters.

3. Run `terraform destroy`. Allow about 45 minutes: AWS releases Lambda network
   interfaces slowly, and nothing in the VPC can be deleted until they are gone.
   Run it again if it times out waiting for VPC endpoints.

4. Delete manually, because they are not in Terraform state:

   - CloudWatch log groups recreated during the destroy
   - Secrets Manager entries, which keep a 30-day recovery window
   - The Route53 hosted zone
   - The state bucket

   Delete the integration secrets under
   `ewake/<tenant_name>/<company.name>/integrations/` if you intend to
   reinstall. They outlive the database and can block a later install.

## Support

Contact Ewake with your `tenant_name`, the repository tag, the `app_image_tag`
you are running, and the failing `terraform plan` or `apply` output.
