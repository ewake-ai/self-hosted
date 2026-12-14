#!/bin/sh
# Upgrades this deployment to one Ewake release.
#
#   ./upgrade.sh ewake-v1.3.0
#
# Run it from your checkout of this repository, after you check out the version of the repository
# that the release notes name, with the AWS credentials you use for terraform apply. It:
#
#   1. checks the tools, the credentials and the version you ask for,
#   2. takes a snapshot of the database,
#   3. for each release on the way (STOPS below), then for the release you ask for: sets
#      app_image_tag in terraform.tfvars, runs terraform plan, stops if the plan destroys or
#      replaces the database, the Neo4j volume or the load balancer, asks you to confirm, and
#      applies. The apply migrates the database, starts the release, and runs each one-time
#      step, such as the conversion of the old flows,
#   4. prints the version of each runtime, and each setting that the conversion did not carry over.
#
# Options:
#   --var-file <file>  The variables file. Default: terraform.tfvars.
#   --yes              Apply without the question.
#   --no-snapshot      Skip the database snapshot.
#
# A run that fails can run again with the same command. It continues from the release that the
# dashboard runs. Contact Ewake with its output if it fails twice.
set -eu

# The releases that a deployment must run once on the way to a later release, oldest first. The
# start of each one converts data that later releases no longer convert:
#   ewake-v1.1.0  gives a title to the runs from before 1.0.0, and renames their old trace ids in
#                 the knowledge graph.
STOPS="ewake-v1.1.0"

usage() {
  sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
}

say() { printf '\n==> %s\n' "$*"; }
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
      var_file="$2"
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

# Sets app_image_tag in the variables file.
set_tag() {
  sed "s/^\([[:space:]]*app_image_tag[[:space:]]*=[[:space:]]*\)\"[^\"]*\"/\1\"$1\"/" "$var_file" >"$var_file.new"
  mv "$var_file.new" "$var_file"
}

# --- 1. Tools, credentials and versions -------------------------------------------------------

say "Checking the tools and the credentials"
command -v terraform >/dev/null 2>&1 || fail "terraform is not installed. Install Terraform 1.11 or later."
command -v aws >/dev/null 2>&1 || fail "the AWS CLI is not installed. Install version 2."
terraform_version=$(terraform version | sed -n '1s/^Terraform v\([0-9.]*\).*/\1/p')
printf '%s\n' "$terraform_version" | awk -F. '{ exit !($1 > 1 || ($1 == 1 && $2 >= 11)) }' ||
  fail "Terraform $terraform_version is too old. Install Terraform 1.11 or later."
account=$(aws sts get-caller-identity --query Account --output text) ||
  fail "the AWS CLI has no valid credentials. Use the credentials of your terraform apply."
echo "Terraform $terraform_version, AWS account $account"

[ -f "$var_file" ] || fail "$var_file does not exist. Run this script in your checkout, or pass --var-file."
tag_lines=$(grep -c '^[[:space:]]*app_image_tag[[:space:]]*=' "$var_file" || true)
[ "$tag_lines" = "1" ] || fail "$var_file must set app_image_tag on exactly one line. It has $tag_lines."
file_current=$(file_tag)
[ -n "$file_current" ] || fail "could not read app_image_tag in $var_file."
target_number=$(version_number "$target")
[ -n "$target_number" ] || fail "$target is not a release tag. Use the form ewake-v1.3.0."

# A copy of the file as this run found it. The run puts it back when it stops before its first
# apply.
backup="$var_file.before-$target"
cp "$var_file" "$backup"
applied=false
restore() {
  if [ "$applied" = false ]; then
    mv "$backup" "$var_file"
    echo "Put $var_file back as it was."
  fi
}

say "Running terraform init -upgrade"
terraform init -upgrade -input=false >/dev/null || {
  restore
  fail "terraform init failed. Run terraform init -upgrade to see the error."
}

# Values of this deployment, read through the configuration so that every default applies. The
# target is set first, because this version of the repository can refuse the tag that runs now.
set_tag "$target"
names=$(terraform console -var-file="$var_file" <<'EOF'
join(" ", [var.tenant_name, var.company.name, try(var.existing_database.identifier, var.tenant_name)])
EOF
) || {
  restore
  fail "the configuration does not accept $var_file. Read the error above, and UPGRADING.md."
}
# The three names have no spaces, so the split into words is safe.
# shellcheck disable=SC2046
set -- $(printf '%s\n' "$names" | tr -d '"')
tenant="$1"
company="$2"
database="$3"
cluster="$tenant"
service="$company"
log_group="/ewake/$tenant/$company/reactive"

# The image tag of the dashboard task that the service runs. Empty before the first install.
running_tag() {
  definition=$(aws ecs describe-services --cluster "$cluster" --services "$service" \
    --query 'services[0].taskDefinition' --output text 2>/dev/null) || return 0
  [ "$definition" != "None" ] || return 0
  aws ecs describe-task-definition --task-definition "$definition" \
    --query "taskDefinition.containerDefinitions[?name=='reactive'].image | [0]" --output text 2>/dev/null |
    sed 's/.*://' || true
}

# The release that runs now. The dashboard's tag is right also after a failed run, which leaves
# the file on a release that does not run yet. The file's tag when the dashboard runs no release.
current=$(running_tag)
[ -n "$(version_number "$current")" ] || current="$file_current"
current_number=$(version_number "$current")
if [ -n "$current_number" ] && [ "$target_number" -lt "$current_number" ]; then
  restore
  fail "$target is older than $current. A move back needs the snapshot of the database. Contact Ewake."
fi

# The releases to apply, in order: each stop between the release that runs and the target, then
# the target.
path=""
for stop in $STOPS; do
  stop_number=$(version_number "$stop")
  if [ -n "$current_number" ] && [ "$current_number" -lt "$stop_number" ] && [ "$stop_number" -lt "$target_number" ]; then
    path="$path$stop "
  fi
done
path="$path$target"
echo "The dashboard runs $current. This run applies: $path"

# --- 2. Snapshot -------------------------------------------------------------------------------

snapshot_id=""
if [ "$snapshot" = true ]; then
  snapshot_id="$database-before-$(printf '%s' "$target" | tr '.' '-')-$(date -u +%Y%m%d%H%M)"
  say "Taking the snapshot $snapshot_id of the database $database"
  aws rds create-db-snapshot --db-instance-identifier "$database" \
    --db-snapshot-identifier "$snapshot_id" >/dev/null || {
    restore
    fail "the snapshot failed. Fix the cause, or run again with --no-snapshot if you took one yourself."
  }
  aws rds wait db-snapshot-available --db-snapshot-identifier "$snapshot_id" || {
    restore
    fail "the snapshot $snapshot_id did not become available."
  }
  echo "The snapshot is available."
fi

# --- 3. Plan and apply each release ------------------------------------------------------------

# Plans one release, checks the plan, asks, and applies it.
apply_release() {
  release="$1"
  set_tag "$release"
  plan_file="upgrade-$release.tfplan"
  say "Running terraform plan for $release"
  terraform plan -no-color -input=false -var-file="$var_file" -out="$plan_file" >"$plan_file.log" 2>&1 || {
    cat "$plan_file.log" >&2
    restore
    fail "terraform plan failed. Read the error above, and UPGRADING.md."
  }

  # The resources that hold the data and the address of the deployment.
  kept=$(terraform show -no-color "$plan_file" |
    grep -E '^  # (module\.company\.)?(aws_db_instance|aws_ebs_volume|aws_lb)\.[^ ]* (will be destroyed|must be replaced)' || true)
  if [ -n "$kept" ]; then
    printf '%s\n' "$kept" >&2
    rm -f "$plan_file"
    restore
    fail "the plan destroys or replaces the resources above. Do not apply it. Contact Ewake with this output."
  fi
  grep -E '^(Plan:|No changes)' "$plan_file.log" || true
  echo "The whole plan is in $plan_file.log."

  if [ "$confirm" = true ]; then
    printf '\nApply this plan and upgrade to %s? Type yes: ' "$release"
    read -r answer || answer=""
    if [ "$answer" != "yes" ]; then
      rm -f "$plan_file"
      restore
      fail "stopped before the apply of $release."
    fi
  fi

  say "Applying $release. This migrates the database, starts $release, and runs its one-time steps."
  applied=true
  if ! terraform apply -input=false "$plan_file"; then
    rm -f "$plan_file"
    echo >&2
    echo "The apply of $release failed. $var_file keeps app_image_tag = \"$release\"." >&2
    [ -z "$snapshot_id" ] || echo "The snapshot of the database before the upgrade is $snapshot_id." >&2
    fail "fix the cause above, then run ./upgrade.sh $target again. It continues from the release that the dashboard runs."
  fi
  rm -f "$plan_file"
  echo "The dashboard runs $(running_tag)."
}

for release in $path; do
  apply_release "$release"
done
rm -f "$backup"

# --- 4. Report ---------------------------------------------------------------------------------

say "Versions after the upgrade"
echo "dashboard: $(running_tag)"
for function in "$tenant-$company-reactive" "$tenant-$company-scheduled" "$tenant-rds-bootstrap"; do
  echo "$function: $(aws lambda get-function --function-name "$function" \
    --query 'Code.ImageUri' --output text 2>/dev/null | sed 's/.*://')"
done

# The output of the one-time steps, when this run or an earlier one ran them.
streams=$(aws logs describe-log-streams --log-group-name "$log_group" \
  --log-stream-name-prefix one-time --query 'logStreams[].logStreamName' --output text 2>/dev/null || true)
if [ -n "$streams" ] && [ "$streams" != "None" ]; then
  say "Result of the conversion of the old flows"
  aws logs filter-log-events --log-group-name "$log_group" --log-stream-name-prefix one-time \
    --filter-pattern '?"Old flows converted" ?"not carried over" ?"Workflow schedules replaced" ?"Feedback votes" ?"Failed"' \
    --query 'events[].message' --output text 2>/dev/null | tr '\t' '\n' || true
  echo
  echo "Each \"Old flow setting not carried over\" line is a setting that the On-call setup cannot hold."
  echo "Set it again by hand in the dashboard, under On-call. The whole log: $log_group, streams one-time/*."
fi

say "Done. $target runs."
[ -z "$snapshot_id" ] || echo "Keep the snapshot $snapshot_id until you have checked the dashboard."
