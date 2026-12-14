#!/bin/sh
# Upgrades this deployment to one Ewake release.
#
#   ./upgrade.sh ewake-v1.3.0
#
# Run it from your checkout of this repository, after you check out the version of the repository
# that the release notes name, with the AWS credentials you use for terraform apply. It:
#
#   1. checks the tools, the credentials, the version of the database and the release you ask for,
#   2. takes a snapshot of the database,
#   3. for each release on the way (STOPS below), then for the release you ask for: sets
#      app_image_tag in the variables file, runs terraform plan, stops if the plan destroys or
#      replaces the database, the Neo4j volume or the load balancer, asks you to confirm, and
#      applies. The apply migrates the database, starts the release, and runs each one-time
#      step that is left, such as the conversion of the old flows (one_time_steps.tf),
#   4. checks that each runtime runs the release, and prints each setting that the conversion
#      did not carry over.
#
# Options:
#   --var-file <file>  The variables file. Default: terraform.tfvars beside this script.
#   --yes              Apply without the question.
#   --no-snapshot      Skip the database snapshot.
#
# A run that fails can run again with the same command. It continues from the release that the
# dashboard runs. Each run takes a new snapshot, so pass --no-snapshot to a second run. Contact
# Ewake with the output if it fails twice.
set -eu

# The releases that a deployment must run once on the way to a later release, oldest first. The
# start of each one converts data that later releases no longer convert:
#   ewake-v1.1.0  gives a title to the runs from before 1.0.0, and renames their old ids in the
#                 knowledge graph.
STOPS="ewake-v1.1.0"

# The filter for the lines that the start of a stop logs when one of its conversions failed.
# The start goes on after such a failure, and no later release can do the conversion.
stop_failures() {
  case "$1" in
    ewake-v1.1.0) echo '?"Failed to fill the run titles" ?"Failed to rewrite the claim evidence"' ;;
  esac
}

# The line that the dashboard logs when its start is done. It proves that the script read the
# log of the start, so that "no line of a failure" is not "no log".
STARTED="Server running on port"

usage() {
  sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
}

say() { printf '\n==> %s\n' "$*"; }
# A check that the script could not do. The run goes on, and the end of the run lists it again.
warnings=""
warn() {
  echo "WARNING: $*"
  warnings="$warnings
  - $*"
}
fail() {
  printf '\nupgrade.sh: %s\n' "$*" >&2
  exit 1
}

target=""
var_file="terraform.tfvars"
confirm=true
snapshot=true
while [ $# -gt 0 ]; do
  case "$1" in
    --var-file)
      [ $# -ge 2 ] || usage
      # A path that you give counts from your folder, not from the folder of this script.
      case "$2" in
        /*) var_file="$2" ;;
        *) var_file="$PWD/$2" ;;
      esac
      shift 2
      ;;
    --yes) confirm=false; shift ;;
    --no-snapshot) snapshot=false; shift ;;
    -h | --help) usage ;;
    -*) fail "unknown option $1" ;;
    *)
      [ -z "$target" ] || usage
      target="$1"
      shift
      ;;
  esac
done
[ -n "$target" ] || usage

cd "$(dirname "$0")"

# The version as one number, major * 1000000 + minor * 1000 + patch, as the checks of
# app_image_tag in variables.tf compute it. Empty for a tag that is not a release.
version_number() {
  printf '%s\n' "$1" | sed -n 's/^ewake-v\([0-9]\{1,\}\)\.\([0-9]\{1,\}\)\.\([0-9]\{1,\}\)$/\1 \2 \3/p' |
    awk '{ print $1 * 1000000 + $2 * 1000 + $3 }'
}

# The app_image_tag of the variables file.
file_tag() {
  sed -n 's/^[[:space:]]*app_image_tag[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$var_file"
}

# Sets app_image_tag in the variables file. It writes into the file, so the file keeps its mode,
# and a link stays a link.
set_tag() {
  sed "s/^\([[:space:]]*app_image_tag[[:space:]]*=[[:space:]]*\)\"[^\"]*\"/\1\"$1\"/" "$var_file" >"$var_file.new"
  cat "$var_file.new" >"$var_file"
  rm -f "$var_file.new"
}

# --- 1. Tools, the variables file and the release ----------------------------------------------

say "Checking the tools and the credentials"
command -v terraform >/dev/null 2>&1 || fail "terraform is not installed. Install Terraform 1.11 or later."
command -v aws >/dev/null 2>&1 || fail "the AWS CLI is not installed. Install version 2."
terraform_version=$(terraform version | sed -n '1s/^Terraform v\([0-9.]*\).*/\1/p')
printf '%s\n' "$terraform_version" | awk -F. '{ exit !($1 > 1 || ($1 == 1 && $2 >= 11)) }' ||
  fail "Terraform $terraform_version is too old. Install Terraform 1.11 or later."

target_number=$(version_number "$target")
[ -n "$target_number" ] || fail "$target is not a release tag. Use the form ewake-v1.3.0."
[ -f "$var_file" ] || fail "$var_file does not exist. Run this script in your checkout, or pass --var-file."

# The copy of the variables file as this run found it.
backup="$var_file.before-$target"
if [ -f "$backup" ]; then
  echo "An earlier run stopped with no time to put $var_file back. Putting it back from $backup."
  cat "$backup" >"$var_file"
  rm -f "$backup"
fi
tag_lines=$(grep -c '^[[:space:]]*app_image_tag[[:space:]]*=' "$var_file" || true)
[ "$tag_lines" = "1" ] || fail "$var_file must set app_image_tag on exactly one line. It has $tag_lines."
file_current=$(file_tag)
[ -n "$file_current" ] || fail "could not read app_image_tag in $var_file."

# When the run ends, for any reason, the file holds the last release that the run started to
# apply. With no apply, the file is as the run found it.
keep_tag=""
plan_file=""
finish() {
  status=$?
  trap - EXIT
  if [ -f "$backup" ]; then
    if [ -z "$keep_tag" ]; then
      cat "$backup" >"$var_file"
      [ "$status" -eq 0 ] || echo "Put $var_file back as it was." >&2
    elif [ "$(file_tag)" != "$keep_tag" ]; then
      set_tag "$keep_tag"
      echo "Set app_image_tag back to \"$keep_tag\", the last release that this run applied." >&2
    fi
    rm -f "$backup" "$var_file.new"
  fi
  [ -z "$plan_file" ] || rm -f "$plan_file"
  # The plan logs stay after a run that stopped, for the person who reads why.
  [ "$status" -ne 0 ] || rm -f upgrade-ewake-v*.tfplan.log
  exit "$status"
}
trap finish EXIT
trap 'exit 130' INT TERM HUP
cp -p "$var_file" "$backup"

say "Running terraform init -upgrade"
terraform init -upgrade -input=false >/dev/null ||
  fail "terraform init failed. Run terraform init -upgrade to see the error."

# Values of this deployment, read through the configuration so that every default applies. The
# target is set first, because this version of the repository can refuse the tag that runs now.
# The word UPGRADE marks the line: Terraform can print warnings around it.
set_tag "$target"
console=$(
  terraform console -var-file="$var_file" <<'EOF'
"UPGRADE ${var.tenant_name} ${var.company.name} ${try(var.existing_database.identifier, var.tenant_name)} ${var.aws_region} ${join(",", local.allowed_domains)}"
EOF
) || fail "the configuration does not accept $var_file. Read the error above, and UPGRADING.md."
names=$(printf '%s\n' "$console" | sed -n 's/^"UPGRADE \(.*\)"$/\1/p')
# The five values have no spaces, so the split into words is safe.
# shellcheck disable=SC2086
set -- $names
[ $# -eq 5 ] || fail "could not read the names of the deployment from the configuration. Terraform printed: $console"
tenant="$1"
company="$2"
database="$3"
region="$4"
domains="$5"
cluster="$tenant"
service="$company"

# The AWS CLI calls of this script go to the region of the deployment, as Terraform does.
export AWS_REGION="$region"
export AWS_DEFAULT_REGION="$region"
account=$(aws sts get-caller-identity --query Account --output text) ||
  fail "the AWS CLI has no valid credentials. Use the credentials of your terraform apply."
echo "Terraform $terraform_version, workspace $(terraform workspace show), AWS account $account, region $region"

# Sets running to the release that serves now, and running_definition to its task definition.
# While a rollout runs, and after one that failed, the service names the new task definition,
# but the tasks of the old one still serve. So this is the oldest release among the deployments
# of the service. Both are empty when the service does not exist.
read_running() {
  running=""
  running_definition=""
  running_number=""
  definitions=$(aws ecs describe-services --cluster "$cluster" --services "$service" \
    --query 'services[0].[taskDefinition, deployments[].taskDefinition][]' --output text) ||
    fail "could not read the dashboard service $service of the cluster $cluster in $region. Check the credentials."
  for definition in $definitions; do
    [ "$definition" != "None" ] || continue
    image=$(aws ecs describe-task-definition --task-definition "$definition" \
      --query "taskDefinition.containerDefinitions[?name=='reactive'].image | [0]" --output text) ||
      fail "could not read the task definition $definition."
    tag="${image##*:}"
    number=$(version_number "$tag")
    if [ -z "$running" ] || { [ -n "$number" ] && [ -n "$running_number" ] && [ "$number" -lt "$running_number" ]; }; then
      running="$tag"
      running_definition="$definition"
      running_number="$number"
    fi
  done
}

# Sets log_group and log_prefix to the log group and the stream prefix of the dashboard.
read_log() {
  log=$(aws ecs describe-task-definition --task-definition "$running_definition" \
    --query "taskDefinition.containerDefinitions[?name=='reactive'] | [0].logConfiguration.options.[\"awslogs-group\", \"awslogs-stream-prefix\"]" \
    --output text 2>/dev/null) || log=""
  # shellcheck disable=SC2086
  set -- $log
  log_group="${1:-}"
  log_prefix="${2:-}"
}

read_running
current="$running"
if [ -z "$current" ]; then
  current="$file_current"
  echo "The cluster $cluster has no dashboard service $service yet. $var_file names $current."
else
  echo "The dashboard runs $current."
fi
current_number=$(version_number "$current")
if [ -n "$current_number" ] && [ "$target_number" -lt "$current_number" ]; then
  fail "$target is older than $current. A move back needs the snapshot of the database. Contact Ewake."
fi

# The releases to apply, in order: each stop from the release that serves up to the target, then
# the target. A stop that serves already is in the path, because a one-time step of it can be
# left from a run that failed.
path=""
for stop in $STOPS; do
  stop_number=$(version_number "$stop")
  if [ -n "$current_number" ] && [ "$current_number" -le "$stop_number" ] && [ "$stop_number" -lt "$target_number" ]; then
    path="$path$stop "
  fi
done
path="$path$target"
echo "This run applies, in order: $path"

# The migrations of ewake-v1.0.0 and later need Postgres 18.
if [ "$target_number" -ge 1000000 ]; then
  engine=$(aws rds describe-db-instances --db-instance-identifier "$database" \
    --query 'DBInstances[0].EngineVersion' --output text 2>/dev/null) || engine=""
  case "${engine%%.*}" in
    '' | *[!0-9]*) warn "could not read the Postgres version of the database $database. It must be 18 or later." ;;
    *)
      [ "${engine%%.*}" -ge 18 ] ||
        fail "the database $database runs Postgres $engine. $target needs Postgres 18 or later. Upgrade the database first."
      echo "The database $database runs Postgres $engine."
      ;;
  esac
fi

if [ "$target_number" -ge 1003000 ]; then
  echo "From ewake-v1.3.0, only people on these email domains can sign in with SSO: $domains"
  echo "Check that each domain that your people sign in with is in the list. UPGRADING.md has the command."
fi

# --- 2. Snapshot -------------------------------------------------------------------------------

snapshot_id=""
if [ "$snapshot" = true ]; then
  snapshot_id="$database-before-$(printf '%s' "$target" | tr '.' '-')-$(date -u +%Y%m%d%H%M%S)"
  say "Taking the snapshot $snapshot_id of the database $database"
  aws rds create-db-snapshot --db-instance-identifier "$database" \
    --db-snapshot-identifier "$snapshot_id" >/dev/null ||
    fail "the snapshot failed. Fix the cause, or run again with --no-snapshot if you took one yourself."
  aws rds wait db-snapshot-available --db-snapshot-identifier "$snapshot_id" ||
    fail "the snapshot $snapshot_id did not become available."
  echo "The snapshot is available."
fi

# --- 3. Plan and apply each release ------------------------------------------------------------

# Prints what the one-time steps logged: each setting that the conversion did not carry over,
# then the summary line of each script.
report_steps() {
  read_log
  say "Result of the one-time steps"
  lines=""
  if [ -n "$log_group" ]; then
    lines=$(aws logs filter-log-events --log-group-name "$log_group" --log-stream-name-prefix one-time \
      --filter-pattern '?"Old flows converted" ?"not carried over" ?"Workflow schedules replaced" ?"Feedback votes" ?"skipped" ?"Failed" ?"failed"' \
      --query 'events[].message' --output text 2>/dev/null | tr '\t' '\n') || lines=""
  fi
  if [ -z "$lines" ] || [ "$lines" = "None" ]; then
    warn "could not read the log of the one-time steps. Read it in the log group ${log_group:-of the dashboard}, streams one-time/*, for each line \"Old flow setting not carried over\"."
    return 0
  fi
  lost=$(printf '%s\n' "$lines" |
    sed -n 's/.*"message":"Old flow setting not carried over".*"flowName":"\([^"]*\)","setting":"\([^"]*\)","detail":"\(.*\)"}$/  - \1: \2 = \3/p' | sort -u)
  if [ -n "$lost" ]; then
    echo "Settings of your old flows that the On-call setup cannot hold:"
    printf '%s\n' "$lost"
    echo "Set each one again by hand in the dashboard, under On-call. A flow that lost a condition now"
    echo "starts for more alerts than before, so do it soon."
    echo
  fi
  printf '%s\n' "$lines" | grep -v '"Old flow setting not carried over"' || true
  echo "The whole log: $log_group, streams one-time/*."
}

# Stops when the start of a stop logged that one of its conversions failed.
check_stop() {
  pattern=$(stop_failures "$1")
  [ -n "$pattern" ] || return 0
  read_log
  tasks=$(aws ecs list-tasks --cluster "$cluster" --service-name "$service" --desired-status RUNNING \
    --query 'taskArns' --output text 2>/dev/null) || tasks=""
  task=""
  if [ -n "$tasks" ] && [ "$tasks" != "None" ]; then
    # shellcheck disable=SC2086
    task=$(aws ecs describe-tasks --cluster "$cluster" --tasks $tasks \
      --query "tasks[?taskDefinitionArn=='$running_definition'].taskArn | [0]" --output text 2>/dev/null) || task=""
  fi
  if [ -z "$log_group" ] || [ -z "$task" ] || [ "$task" = "None" ]; then
    warn "could not find the log of the dashboard. Check that the start of $1 logged no line of: $pattern"
    return 0
  fi
  stream="$log_prefix/reactive/${task##*/}"
  lines=$(aws logs filter-log-events --log-group-name "$log_group" --log-stream-names "$stream" \
    --filter-pattern "$pattern ?\"$STARTED\"" --query 'events[].message' --output text 2>/dev/null |
    tr '\t' '\n') || lines=""
  failed=$(printf '%s\n' "$lines" | grep -v "$STARTED" || true)
  if [ -n "$failed" ]; then
    printf '%s\n' "$failed" >&2
    echo >&2
    echo "The start of $1 logged the lines above: one of its conversions failed, and a later release" >&2
    echo "cannot do it. The start tries again each time. Restart the dashboard:" >&2
    echo "  aws ecs update-service --cluster $cluster --service $service --force-new-deployment" >&2
    echo "  aws ecs wait services-stable --cluster $cluster --services $service" >&2
    fail "then run ./upgrade.sh $target again. Contact Ewake if the lines come back."
  fi
  if [ -z "$lines" ]; then
    warn "could not read the start of $1 in the log stream $stream of $log_group. Check that it has no line of: $pattern"
    return 0
  fi
  echo "The start of $1 logged no conversion that failed."
}

# Plans one release, checks the plan, asks, applies it, and checks what runs.
apply_release() {
  release="$1"
  set_tag "$release"
  plan_file="upgrade-$release.tfplan"
  say "Running terraform plan for $release"
  terraform plan -no-color -input=false -var-file="$var_file" -out="$plan_file" >"$plan_file.log" 2>&1 || {
    cat "$plan_file.log" >&2
    fail "terraform plan failed. Read the error above, and UPGRADING.md."
  }

  # The resources that hold the data and the address of the deployment. Each form of a
  # destroy or a replace counts: tainted, asked for, or an old copy that is left.
  kept=$(grep -E '^  # ([^ ]*\.)?(aws_db_instance|aws_ebs_volume|aws_lb)\.[^ ]* .*(destroyed|replaced)' "$plan_file.log" || true)
  if [ -n "$kept" ]; then
    printf '%s\n' "$kept" >&2
    fail "the plan destroys or replaces the resources above. Do not apply it. Contact Ewake with this output."
  fi
  steps=$(grep -cE '^  # [^ ]*terraform_data\.one_time_step\[.*(created|replaced)' "$plan_file.log" || true)

  # A stop that serves already needs an apply only for a one-time step that is left.
  if [ "$release" = "$current" ] && [ "$release" != "$target" ] && [ "$steps" = "0" ]; then
    rm -f "$plan_file"
    plan_file=""
    echo "$release runs already, and its one-time steps are done."
    check_stop "$release"
    return 0
  fi
  grep -E '^(Plan:|No changes)' "$plan_file.log" || true
  echo "The whole plan is in $plan_file.log."

  if [ "$confirm" = true ]; then
    printf '\nApply this plan and upgrade to %s? Type yes: ' "$release"
    read -r answer || answer=""
    [ "$answer" = "yes" ] || fail "stopped before the apply of $release."
  fi

  say "Applying $release. This migrates the database, starts $release, and runs its one-time steps."
  keep_tag="$release"
  if ! terraform apply -input=false "$plan_file"; then
    echo >&2
    echo "The apply of $release failed. $var_file keeps app_image_tag = \"$release\"." >&2
    [ -z "$snapshot_id" ] || echo "The snapshot of the database before the upgrade is $snapshot_id." >&2
    fail "fix the cause above, then run ./upgrade.sh $target --no-snapshot again. It continues from the release that the dashboard runs."
  fi
  rm -f "$plan_file"
  plan_file=""

  read_running
  [ "$running" = "$release" ] ||
    fail "the apply ended, but the dashboard serves ${running:-nothing}, not $release. Read the events of the service $service, then run ./upgrade.sh $target --no-snapshot again."
  echo "The dashboard runs $release."
  [ "$steps" = "0" ] || report_steps
  check_stop "$release"
}

for release in $path; do
  apply_release "$release"
done

# --- 4. Report ---------------------------------------------------------------------------------

say "Versions after the upgrade"
echo "dashboard: $running"
behind=""
for function in "$tenant-$company-reactive" "$tenant-$company-scheduled" "$tenant-rds-bootstrap"; do
  image=$(aws lambda get-function --function-name "$function" --query 'Code.ImageUri' --output text 2>/dev/null) || image=""
  echo "$function: ${image##*:}"
  [ -z "$image" ] || [ "${image##*:}" = "$target" ] || behind="$behind $function"
done
[ -z "$behind" ] || fail "these functions do not run $target:$behind. Run terraform plan to see why."

say "Done. $target runs."
if [ -n "$warnings" ]; then
  echo "The script could not do these checks. Do them by hand:$warnings"
fi
[ -z "$snapshot_id" ] || echo "Keep the snapshot $snapshot_id until you have checked the dashboard."
