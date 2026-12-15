# Upgrading a running deployment

These procedures apply to an existing deployment. None are needed for a new
install — see [README.md](README.md).

Read the release notes for every tag between your current version and the one
you are moving to. Each states the minimum application version it needs.

Always run `terraform plan` first and read it. Anything that destroys or
replaces RDS, the Neo4j volume or the load balancer needs attention before you
continue. Contact Ewake if the plan does.

## Telemetry: nothing is sent unless you turn it on

Applies to every deployment. One apply, no manual step.

This release can send metrics about the deployment to Ewake. It is off by
default, and an upgrade does not turn it on.

What the plan shows:

- One new secret, `ewake/<tenant_name>/<company.name>/telemetry`. The install
  writes `{}` in it.
- The step of the install that fills the secrets runs again
  (`aws_lambda_invocation.secret_values`). It fills only the new secret and
  changes no other value.

The plan changes no task definition and no Lambda, so nothing starts again.
The default of `telemetry_destinations` names `https://telemetry.ewake.ai` with
an empty `metrics` list, and an entry with an empty list never reaches the
application.

What it sends: nothing. The application gets no telemetry setting, so it starts
no export and opens no connection to that address.

The plan adds the settings to the dashboard task and to the Lambdas only when
you put a group in `metrics`. That needs `app_image_tag` `ewake-v1.0.0` or
later: an older application ignores the settings.

To turn it on, you choose one or both of two groups:

- `system`: 13 metrics about the health of the processes, such as whether a
  process runs, HTTP status classes, queue wait, database reachability and
  memory.
- `usage`: 11 metrics about the agent's work, such as counts and durations of
  model calls, tool calls and runs, the count of alerts by verdict, and the
  count of votes on an answer.

Each metric is a number with labels from fixed lists. No log line, prompt,
alert, model text or name from your systems is sent. README → "Telemetry" lists
every metric with its labels and the values that each label can take, and has
the steps to turn it on.

### Upgrading with a group turned on

A later version of the application can add a metric to a group that you send.
The release notes of this repository name each new metric, and the table in
README → "Telemetry" changes in the same tag. Read the table of the tag you move
to before you apply. If you do not want the new metric, remove its group from
`metrics` before the upgrade.

## From a release before ewake-v1.0.0

This is the whole path from a release such as `ewake-v0.273.5` to `ewake-v1.6.0`.
`./upgrade.sh` does the applies. You do the checks before it and after it.

### Before the upgrade

1. **The database runs Postgres 18 or later.** The migrations of `ewake-v1.0.0` need
   it. The instance that this repository creates is on 18. If you set
   `existing_database`, upgrade your instance first. The script reads the version and
   stops on an older one.
2. **Each email domain that your people sign in with is in your `terraform.tfvars`.**
   From `ewake-v1.3.0`, only those domains can sign in with SSO. "One list of email
   domains" below has the command that lists the domains of your users. The script
   prints the list that it will apply before it asks you to confirm.
3. **The deployment has an admin.** The same section says how the rule for the first
   admin changes.
4. **You have the repository version that the release notes name**, and Terraform
   1.11 or later. If you come from a version of this repository before "One-time:
   secret values leave the Terraform state" below, the first apply does that change
   too. Read that section: you cannot go back to an earlier version of the repository
   after that apply.
5. **Choose a quiet time.** The migrations rename columns while the old dashboard
   still runs, so some of its requests fail until the new one takes over.
6. **No Kubernetes integration is left**, if you move to `ewake-v1.6.0` or later.
   "ewake-v1.6.0: a Kubernetes integration must move first" below says how to check.

### The upgrade

```sh
./upgrade.sh ewake-v1.6.0
```

The script takes a snapshot of the database, then applies `ewake-v1.1.0`, then
`ewake-v1.6.0`. It shows the summary of each plan and asks you to confirm each apply.
README → "Updating" has its options.

- The start of `ewake-v1.1.0` converts data that a later release no longer converts.
  It gives a title to each old run, and it renames the old run ids in the knowledge
  graph. The script reads the log of that start, and it does not go on to
  `ewake-v1.6.0` if a conversion failed.
- The first apply also runs the one-time steps (README → "One-time steps").
  `old-flows` converts your alert agents, routines and incident flows to the On-call
  setup. `feedback-votes` writes the old thumb clicks as votes.

The script uses the region of `aws_region` in your variables file for its own AWS
calls. It works on the Terraform workspace that is selected, and prints its name.

### After the upgrade

1. **Set again each setting that the script lists** under "Settings of your old flows
   that the On-call setup cannot hold", in the dashboard under On-call. A flow that
   lost a condition now starts an investigation for more alerts than before. A flow
   that lost its custom prompt runs without it. The upgrade does not change the rows of
   your old flows in the database, so a value can be read again later.
2. **Sign in with SSO**, with a person of each domain if you have more than one.
3. **Open On-call** and check your alert sources, your routines and their schedules,
   and the incident setup. Open one old investigation: it must have a title.
4. Keep the snapshot until these checks pass. Its name is in the output of the script.

The old thumb clicks can be missing as votes in the feedback pages after the upgrade.
The clicks stay in the database.

### If the script stops

The script says what stopped it. Fix the cause, then run the same command again with
`--no-snapshot`. It reads the release that the dashboard serves, and continues from
there. It never applies a plan that destroys or replaces the database, the Neo4j
volume or the load balancer.

| The script says                                       | What to do                                                                                           |
| ----------------------------------------------------- | ---------------------------------------------------------------------------------------------------- |
| `terraform plan failed`                               | Read the error, and the section of this file that names the variable or the check.                   |
| `The one-time step <name> exited 1`                   | Read its log, stream prefix `one-time`. Run the command again: only the step that failed runs again. |
| `The start of ewake-v1.1.0 logged the lines above`    | Restart the dashboard with the two commands that the script prints, then run the command again.      |
| `the apply ended, but the dashboard serves ...`       | The new tasks did not start. Read the events of the ECS service and the log of the dashboard.        |
| `these functions do not run ...`                      | Run `terraform plan`. It shows the functions that the apply did not update.                          |
| `An earlier run stopped with no time to put ... back` | Nothing. The script found the copy of your variables file from that run, and put it back.            |

A run that you stop with Ctrl-C leaves `terraform.tfvars` on the last release that the
run started to apply, or as the run found it. A plan log, `upgrade-<release>.tfplan.log`,
stays beside the script after a run that stopped. `.gitignore` names these files.

### From a pipeline

The script needs your variables file and your state on one machine. If a pipeline
runs your `terraform apply`, do the same steps as two applies of this version of the
repository. Run `terraform init -upgrade` before the first plan: this version needs
the AWS provider 5.95 or later.

1. Take a snapshot of the database.
2. Apply with `app_image_tag = "ewake-v1.1.0"`. Do not go directly to a later release.
   On `ewake-v0.273.5` the plan refuses the current tag, because that release has no
   sidecar images, so the first apply sets this version of the repository and
   `ewake-v1.1.0` together.
3. Check the start of the dashboard. This command must print nothing:

   ```sh
   aws logs filter-log-events \
     --log-group-name /ewake/<tenant_name>/<company.name>/reactive \
     --log-stream-name-prefix reactive/reactive \
     --filter-pattern '?"Failed to fill the run titles" ?"Failed to rewrite the claim evidence"' \
     --query 'events[].message' --output text
   ```

   If it prints a line, restart the dashboard service and check again. Do not go on
   while a line comes back: a later release cannot do these conversions.

4. Read the losses of the conversion, and set them again in the dashboard:

   ```sh
   aws logs filter-log-events \
     --log-group-name /ewake/<tenant_name>/<company.name>/reactive \
     --log-stream-name-prefix one-time \
     --filter-pattern '"not carried over"' --query 'events[].message' --output text
   ```

5. Apply with `app_image_tag = "ewake-v1.6.0"`.
6. Do the checks of "After the upgrade".

### If you converted the old flows by hand

The apply runs the conversion once for each deployment. If you ran
`npm run convert:old-flows` by hand before, and then changed or deleted a converted
alert trigger, a second run adds the first form of that trigger again. Set
`one_time_steps_done = ["old-flows"]` in your variables file, so that the apply does
not run the step.

## ewake-v1.6.0: a Kubernetes integration must move first

Applies only to a deployment that connected a Kubernetes cluster under Integrations.
No change in this repository.

From `ewake-v1.6.0`, a cluster connects as a Custom MCP server, and the application
has no Kubernetes integration type. A migration of that release stops when a
Kubernetes integration is left. The apply then stops at the database migration,
before the dashboard changes release. The log of the migrate task has the line
`Kubernetes integration rows were not moved`.

Before you move to `ewake-v1.6.0` or later, open Integrations in the dashboard. If it
shows a Kubernetes cluster, contact Ewake before the upgrade: `ewake-v1.5.0` has the
script that moves it. If it shows none, there is nothing to do.

## One list of email domains: allowed_domains

**Move to this version before you set `app_image_tag` to `ewake-v1.3.0` or
later.** From that version the dashboard reads the new variable `ALLOWED_DOMAINS`
and does not start without it. An earlier version of this repository does not set
it.

**From an application version before `ewake-v1.0.0`, follow "From a release before
ewake-v1.0.0" above.** It has the order of the steps, and this section has the detail
of the domains.

**Before you move to `ewake-v1.3.0`, check the list of domains.** From that version,
only a person on a domain of your `terraform.tfvars` can sign in with SSO. Earlier
versions read your first domain from the database, where the first install wrote it.
If someone changed `company.domain` after the install, the two can differ. Open a
shell in the dashboard container. It needs the Session Manager plugin of the AWS CLI:

```sh
TASK=$(aws ecs list-tasks --cluster <tenant_name> --service-name <company.name> \
  --desired-status RUNNING --query 'taskArns[0]' --output text)
aws ecs execute-command --cluster <tenant_name> --task "$TASK" \
  --container reactive --interactive --command "sh"
```

Then list the domain that the install wrote, and the domains of your users:

```sh
cd /app && node -e '
const { Client } = require("pg")
const { POSTGRES_HOST: host, POSTGRES_PORT: port, POSTGRES_DB: database, POSTGRES_USER: user, POSTGRES_PASSWORD: password } = process.env
const client = new Client({ host, port, database, user, password, ssl: { rejectUnauthorized: false } })
client.connect()
  .then(() => client.query("SELECT domain AS install_domain FROM auth.companies"))
  .then(({ rows }) => console.table(rows))
  .then(() => client.query("SELECT split_part(email, chr(64), 2) AS user_domain, count(*) AS users FROM auth.users GROUP BY 1"))
  .then(({ rows }) => console.table(rows))
  .finally(() => client.end())
'
```

Each domain that your people sign in with must be in the list. `ewake.ai` is always
allowed, so do not add it.

You do not have to change the form of the setting for this upgrade. `company.domain`
and `company.allowed_email_domains` still work. A later major version removes them, so
replace them when you can:

```hcl
company = {
  # Before:
  #   domain                = "yourcompany.com"
  #   allowed_email_domains = ["example-subsidiary.com"]
  allowed_domains = ["yourcompany.com", "example-subsidiary.com"]
}
```

Put the value of `domain` first, in lowercase. Then this change alone gives an empty
plan, unless `domain` had a capital letter. Set one form and not both: the plan
refuses both.

The plan of the upgrade shows three changes of variables. `ALLOWED_DOMAINS` is added
to the dashboard task definition and to the agent Lambda. `ALLOWED_EMAIL_DOMAINS` of
the dashboard now holds the whole list. `COMPANY_DOMAIN` is removed from the agent
Lambda, which does not read it. The apply restarts the dashboard once.

**Moving back.** The dashboard still gets the variables that an older version reads,
with every domain of the list, so people can still sign in after a move from
`ewake-v1.3.0` to `ewake-v1.1.0`. The database stops a longer move. Do not move
from a 1.x version back to a version before `ewake-v1.0.0`: the older version starts,
but it fails on the columns that the migrations renamed. Take a snapshot of the
database before the upgrade, and contact Ewake if you need to go back.

**The rule for the first admin changes with `ewake-v1.3.0`.** The first person who
signs in with SSO becomes the admin, on any domain of the list, when the deployment
has no user yet. Users of Ewake do not count. Before, the first person of
`company.domain` became the admin, also when people of another domain had signed in
already. Existing users keep their roles. If your deployment has users and no admin,
make someone admin before the upgrade. If it has no users, check that you trust each
domain of the list.

## The CloudWatch MCP sidecar reads its config from /api/v1

This applies only to a deployment with `features.cloudwatchMcpSidecar` on. With
the sidecar off, the plan does not check the version and shows no change for it.

With the sidecar on, set `app_image_tag = "ewake-v1.0.0"` or later before you run
`terraform plan`. The plan refuses an older release tag.

The CloudWatch MCP sidecar reads its config from the dashboard. From
`ewake-v1.0.0`, the dashboard serves it at
`/api/v1/integrations/cloudwatch/mcp-config`, and the sidecar now reads that
path. An older dashboard refuses the request, so the sidecar would exit.

The plan shows one change in the dashboard task definition:
`REACTIVE_CONFIG_URL` of the `cloudwatch-mcp` container. The apply creates a new
task definition, so the dashboard service restarts once, also when you keep the
same `app_image_tag`.

A later release removes the old path, `/internal/cloudwatch-mcp-config`. Apply
this change before you move to that release, or the sidecar stops.

## The sidecars now follow app_image_tag

Set `app_image_tag = "ewake-v0.273.0"` or later before you run `terraform plan`.
The plan refuses an older release tag, because older releases did not tag the
sidecar images. A deployment that is already on `ewake-v0.273.0` or later needs no
other action, except on `ewake-v0.273.5`. That release has no sidecar images, so the
plan refuses it: set `ewake-v1.1.0` in the same apply.

A tag that is not a release tag (not `ewake-vX.Y.Z`) skips this check. Such a tag
must exist in the Dex, log-clustering and CloudWatch MCP repositories, as well as
in the application repositories. If the Dex image is missing, the dashboard stays
up, but Dex does not start and new SSO logins fail.

The Dex, log-clustering and CloudWatch MCP sidecars used to run Ewake's `:latest`
tag. That tag moves with Ewake's own builds before they are released, so a
restart of the dashboard could pick up a sidecar that no release contains. They
now run the build of the release that `app_image_tag` names.

The plan shows the sidecar images in the dashboard task definition change from
`:latest` to your `app_image_tag`. The apply replaces that task definition for
the new version anyway, so this adds no restart.

Moving `app_image_tag` back to an older release now moves Dex back too. Dex runs
its storage migrations at boot and they have no down path, so read the release
notes before you move back.

## One-time: secret values leave the Terraform state

Applies to any deployment first applied before this release. One apply, no
manual steps. It needs `app_image_tag = "ewake-v0.270.0"` or later, Terraform
1.11 or later, and `terraform init -upgrade`, because the AWS provider floor
moved to 5.95. The plan refuses an older `app_image_tag`.

Before this release, Terraform generated every password and wrote it to Secrets
Manager, so the state held each value in clear. Terraform now creates each
secret and holds only its ARN. README → "Secrets" says who writes each value.

**No password, key or connector of your deployment changes.** The plan shows:

- Every `aws_secretsmanager_secret_version` destroyed, except the GitHub App
  one. Destroying a version removes it from the state. It does not remove the
  value: Secrets Manager never lets the current version of a secret be deleted,
  so each secret keeps what it holds.
- Every `random_password` destroyed. Destroying one deletes nothing in AWS.
- Two `aws_lambda_invocation` resources created. They ask the bootstrap Lambda
  to fill each secret that has no value. On your deployment every secret has
  one, so it writes nothing.
- One in-place update of `aws_db_instance`: the master password moves to a
  write-only argument. Terraform sends RDS the password that is already in
  `ewake/<tenant_name>/rds/master`, so it does not change.
- `ewake/<tenant_name>/<company.name>/neo4j` destroyed. It held a second copy of
  the Neo4j password. `…/neo4j-password` is now the only copy.
- The dashboard task definition replaced and both Lambdas updated in place. The
  dashboard restarts once.
- `aws_secretsmanager_secret_version.github_app` replaced, if you seed a GitHub
  App from Terraform. It writes the same values again through a write-only
  argument.

```sh
terraform init -upgrade
terraform apply
```

After the apply, the state holds no secret value. README → "Secrets" has a
command to check it.

**The old values are still in the old versions of the state file.** Your state
bucket is versioned, so each earlier version holds the passwords of that time,
and those passwords are still the current ones. To close that:

1. Delete the noncurrent versions of the state object, or let a lifecycle rule
   expire them.
2. Or rotate the values. README → "Rotate a database password" covers the
   database roles. For `JWT_SECRET`, `DEX_CLIENT_SECRET` and
   `ORCHESTRATOR_SECRET`, delete the key from the `…/app` secret, run
   `terraform apply -replace='module.company.aws_lambda_invocation.secret_values'`
   so the bootstrap Lambda generates it again, then restart the dashboard
   service. A new `JWT_SECRET` signs every user out.

Do not go back to an earlier release of this repository after this apply. It
would generate new passwords and write them over the current ones.

The Terraform principal now needs `secretsmanager:GetSecretValue` on
`ewake/<tenant_name>/rds/master`, at every plan and apply. A principal that
created the deployment has it unless a policy of yours removes it.

SSO connectors: Terraform no longer reads them, so a connector change needs no
apply. Write the secret, then restart the dashboard service. README → "Configure
SSO" has the commands.

If you seed a GitHub App from Terraform: `github_app_private_key` and
`github_app_webhook_secret` are no longer stored. Raise
`github_app_secret_version` by one each time you change a `github_app_*` value.

## Nothing to do: agent traces in Braintrust

A new opt-in feature. It stays off unless you set `company.braintrust`, and an
existing deployment plans and applies with no change. README → "Agent traces in
Braintrust" covers what it does and what it needs.

## Container Insights is now off unless you ask for it

Applies to any deployment first applied before this release. One apply, no manual
steps, nothing to do beforehand.

The ECS cluster sent Container Insights metrics. It no longer does, because the
metrics are billed per series and nothing in the deployment reads them. The plan
shows one in-place update to `aws_ecs_cluster`, and CloudWatch stops receiving
the `ECS/ContainerInsights` namespace for this cluster.

Per-task CPU and memory are unaffected: those come from the `AWS/ECS` namespace,
which is free and always on. Nothing in the deployment queries either one.

Set `container_insights = true` in `terraform.tfvars` to keep the old behaviour.

## One-time: log clustering moves off its Lambda

Applies to any deployment first applied before this release. One apply, no manual
steps.

Log clustering ran as a Lambda beside the deployment and is now a container
alongside the dashboard, which every deployment runs. The plan destroys
`<tenant_name>-log-clustering` **and its log group**, and removes the
`features.logClusteringSidecar` flag — the sidecar is no longer optional, so if
your `terraform.tfvars` sets that flag, delete the line before applying.
Terraform refuses an undeclared variable.

```sh
terraform apply
```

The dashboard service is replaced during the apply, so log clustering is
unavailable for the length of one rolling deployment. Nothing else is affected,
and there is nothing to migrate: the clusterer keeps no state between runs that
outlives the process.

If you run the dashboard with `desired_count` above 1, the plan now fails rather
than warns. The clusterer keeps its miner in process memory, so a second task
would answer the same query differently depending on which one took it.

## Nothing to do: the GitHub App and the CloudWatch sidecar

Both are new opt-in features, and both stay off unless you turn them on. An
existing deployment plans and applies with no change, and neither adds a
required variable. README → "Connect integrations" covers what each one does.

One variable was removed rather than renamed: `github_app_secret_arn`. It was
always null here, so no `terraform.tfvars` should name it. If yours does, delete
the line before applying — Terraform refuses an undeclared variable.

## One-time: the scheduled Lambdas become one function

Applies to any deployment first applied before this release. One apply, no manual
steps. It needs `app_image_tag = "ewake-v0.176.0"` or later.

The twelve scheduled Lambdas are now one `<tenant_name>-<company.name>-scheduled`
function; which agent runs is named in the schedule's payload rather than by the
function it targets. Your schedules were created from the dashboard, so Terraform
does not own them and does not repoint them — the dashboard service does, when it
restarts during this apply. It reads each schedule's payload, so it can repoint a
schedule whether or not the function it used to point at still exists.

```sh
terraform apply
```

**Two things to know before you run it.**

The plan destroys twelve functions **and their twelve log groups**. The ambient
agents' log history goes with them. Export anything you still need first — this is
the only irreversible part of the upgrade.

Ambient agents may miss one run. Between the old functions being destroyed and the
dashboard service finishing its restart, a schedule that fires has nowhere to go.
The agents are cron-driven, so this costs at most a run or two, and the following
one lands normally.

Afterwards, confirm the schedules moved:

```sh
aws scheduler get-schedule --group-name "<tenant_name>-<company.name>" \
  --name lambda-knowledge-graph-default \
  --query 'Target.Arn' --output text
```

The ARN must end in `-scheduled`. If it still names a per-agent function, contact
Ewake with that output.

A schedule whose payload does not name a known agent is left alone, by design.
Those are hand-made and have to be recreated on the dashboard.

## The bootstrap and log-clustering Lambdas now follow app_image_tag

No action, but expect two extra function updates in the plan.

Both used to track a floating `:latest` tag with the image ignored in their
lifecycle, which meant neither ever moved: a container image tag resolves to a
digest once, when the function is created, so an install kept its original copy no
matter how many releases went by. They are now pinned to `app_image_tag` like every
other runtime, and the apply updates them.

This is what makes the seeding change below safe. From `ewake-v0.168.0` the company
row and the `ewake@ewake.ai` user are written by the RDS bootstrap Lambda rather
than by the migrate task — so a deployment still carrying a pre-v0.168.0 copy of
that function would have failed the apply that first called it.

## Seeding moved out of the migrate task

No action, but worth knowing why the plan changes. On an existing deployment both
rows are already there and the invocation is create-only, so nothing re-runs.

The coupling is strict in the other direction: **this repository at this tag cannot
run an image older than `ewake-v0.168.0`**. The migrate task no longer receives
`COMPANY_DOMAIN` or `ADMIN_PASSWORD`, which an older image's seed step requires, so
it would fail before the first migration chain.

## Changing the hostname

Use two applies. The first adds the new name, the second removes the old one.

**1. Serve both names.** Leave `root_domain`, `hosted_zone_id` and
`company_host` as they are, and add:

```hcl
extra_certificate_arns = ["arn:...:certificate/<cert for the new name>"]
alb_extra_host_headers = ["new.example.com"]
```

Both are needed. The certificate makes the TLS handshake succeed; the host
header makes the request route.

**2. Remove the old name.** Once the new hostname works, set `company_host` to
it and empty both variables above.

## Moving a running deployment into a different VPC

There is no apply that does this. Changing the subnets under a running
deployment asks RDS to move a live instance between VPCs, which it refuses, and
asks for a load balancer whose name is already taken. Editing `existing_network`
or `vpc_cidr` on a deployment that is already up will not work.

Build the new one beside the old one instead, move the data across, and switch
over when it answers. The old deployment keeps running the whole time and stays
as the way back.

**1. Snapshot the database.**

```sh
aws rds create-db-snapshot \
  --db-instance-identifier <tenant_name> \
  --db-snapshot-identifier <tenant_name>-move-$(date +%Y%m%d)
```

Wait for `Status: available` before going on — the restore in step 3 reads it.

**2. Give the new deployment its own state.** Same repository, a separate state
key, so the two never share a plan:

```sh
terraform init -reconfigure \
  -backend-config=bucket=<your state bucket> \
  -backend-config=key=byoc-new/terraform.tfstate \
  -backend-config=region=<region>
```

**3. Write its tfvars.** Copy the old ones and change four things:

```hcl
tenant_name = "<something else>"        # resource names must not collide

company = {
  public_id = "<UNCHANGED>"             # see the warning below
  # ...everything else as before
}

existing_network        = { vpc_id = "...", private_subnet_ids = [...] }
rds_snapshot_identifier = "<the snapshot from step 1>"
create_dlm_default_role = false         # the old deployment owns that role
```

> **`company.public_id` must not change.** It is the name of the database inside
> the instance. Restore a snapshot under a different `public_id` and the
> deployment creates a second, empty database alongside your real one, comes up
> perfectly healthy, and shows nothing. `tenant_name` is free to change; this is
> not.

Then `terraform apply`. Expect it to take about twenty minutes.

**4. Check it before you switch anything.** The new deployment is private and
nothing points at it yet, so reach it by its own load balancer name from inside
your network. It should serve the dashboard and show your existing data — if the
company looks new and empty, stop and re-read the warning above.

**5. Switch the hostname over.** Repoint your DNS record at the new load
balancer. `terraform output dns_wiring` prints what it needs.

**6. Destroy the old deployment** once you are satisfied, from its own state
directory. See the teardown section of the README: the database has deletion
protection on and that is deliberate, so removing it is a deliberate act.

Two things do not come across, both on purpose. The knowledge graph starts empty
and fills itself again from your integrations over the following day. Any
integration you connected is re-read from its secret, which is per deployment, so
plan to reconnect them.

## The plan wants to replace the RDS subnet group

A deployment first applied before this repository moved to generated names has a
subnet group named exactly `<tenant_name>`, and the plan wants to replace it.
RDS refuses to move a live Multi-AZ instance.

Keep the existing name:

```sh
terraform state show aws_db_subnet_group.this | grep '^\s*name '
```

```hcl
rds_subnet_group_name = "<that name>"
```

The replacement disappears and the database is untouched. Leave the variable
unset on newer deployments.

## One-time: deployments first applied before v1.0.0

Only if the last apply predates the v1.0.0 tag. Check with
`terraform state list | grep aws_route.` — if that prints nothing, this applies
to you.

v1.0.0 moved the default routes into standalone `aws_route` resources, so the
apply fails with `RouteAlreadyExists`.

**Do the two state moves first.** Terraform migrates `this` to `this[0]` during
plan and apply, but not during import:

```sh
terraform state mv 'aws_acm_certificate.this'            'aws_acm_certificate.this[0]'
terraform state mv 'aws_acm_certificate_validation.this' 'aws_acm_certificate_validation.this[0]'
```

Then read your route table IDs from state and import the default route from
each:

```sh
terraform state show aws_route_table.public       | grep -m1 '^    id'
terraform state show 'aws_route_table.private[0]' | grep -m1 '^    id'
terraform state show 'aws_route_table.private[1]' | grep -m1 '^    id'

terraform import 'aws_route.public_default'     '<public-rtb-id>_0.0.0.0/0'
terraform import 'aws_route.private_default[0]' '<private-rtb-id-0>_0.0.0.0/0'
terraform import 'aws_route.private_default[1]' '<private-rtb-id-1>_0.0.0.0/0'
```

`private_default[N]` matches `aws_route_table.private[N]`, which follows the
order of `azs`. Read the IDs from state, not from the console.

`terraform plan` should then show no route creations. The ALB security group is
replaced during this upgrade, which takes seconds.

## One-time: deployments first applied before application version v0.150.0

Only if this deployment was first applied before v0.150.0. A new deployment
already uses the bundled image.

The nine scheduled Lambdas each used their own ECR repository. They now share
one image. The old repositories have been deleted, so any apply touching these
functions fails until they are replaced.

```sh
terraform apply $(for l in \
  datadog-log-analysis loki-log-analysis datadog-metric-analysis \
  datadog-span-analysis knowledge-graph incident-indexing \
  release-watch custom-mcp-discovery kubernetes-discovery; do
    printf ' -replace=module.company.module.scheduled_lambdas.aws_lambda_function.%s' "${l//-/_}"
  done)
```

The plan should show nine functions replaced and nothing else. Each is recreated
under the same name and schedule. Expect a cold start on the next scheduled run.
