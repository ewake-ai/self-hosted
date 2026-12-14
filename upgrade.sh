#!/bin/sh
# Upgrades this deployment to one Ewake release, in one apply.
#
#   ./upgrade.sh ewake-v1.3.0
#
# Run it from your checkout of this repository, after you check out the version of the repository
# that the release notes name, with the AWS credentials you use for terraform apply. It:
#
#   1. checks the tools, the credentials and the version you ask for,
#   2. sets app_image_tag in terraform.tfvars, and keeps a copy of the file,
#   3. takes a snapshot of the database,
#   4. runs terraform init -upgrade and terraform plan, and stops if the plan destroys or
#      replaces the database, the Neo4j volume or the load balancer,
#   5. asks you to confirm, then applies. The apply migrates the database, starts the new
#      version, and runs each one-time step of the release, such as the conversion of the old
#      flows,
#   6. prints the version of each runtime, and each setting that the conversion did not carry over.
#
# Options:
#   --var-file <file>  The variables file. Default: terraform.tfvars.
#   --yes              Apply without the question.
#   --no-snapshot      Skip the database snapshot.
#
# A run that fails can run again with the same command. Contact Ewake with its output if it fails
# twice.
set -eu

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
current=$(sed -n 's/^[[:space:]]*app_image_tag[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$var_file")
[ -n "$current" ] || fail "could not read app_image_tag in $var_file."

target_number=$(version_number "$target")
[ -n "$target_number" ] || fail "$target is not a release tag. Use the form ewake-v1.3.0."
current_number=$(version_number "$current")
if [ -n "$current_number" ] && [ "$target_number" -lt "$current_number" ]; then
  fail "$target is older than $current. A move back needs the snapshot of the database. Contact Ewake."
fi
echo "From $current to $target"

# --- 2. The variables file ---------------------------------------------------------------------

backup="$var_file.before-$target"
if [ "$current" != "$target" ]; then
  cp "$var_file" "$backup"
  sed "s/^\([[:space:]]*app_image_tag[[:space:]]*=[[:space:]]*\)\"[^\"]*\"/\1\"$target\"/" "$backup" >"$var_file"
  echo "Set app_image_tag = \"$target\" in $var_file. The file before is $backup."
fi

# Puts the variables file back as it was, when the run stops before the apply.
restore() {
  if [ -f "$backup" ] && [ "$current" != "$target" ]; then
    mv "$backup" "$var_file"
    echo "Put $var_file back as it was."
  fi
}

say "Running terraform init -upgrade"
terraform init -upgrade -input=false >/dev/null || {
  restore
  fail "terraform init failed. Run terraform init -upgrade to see the error."
}

# Values of this deployment, read through the configuration so that every default applies.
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

# The images of the dashboard task that runs now, to show what changes.
running_image() {
  definition=$(aws ecs describe-services --cluster "$cluster" --services "$service" \
    --query 'services[0].taskDefinition' --output text 2>/dev/null) || return 0
  [ "$definition" != "None" ] || return 0
  aws ecs describe-task-definition --task-definition "$definition" \
    --query "taskDefinition.containerDefinitions[?name=='reactive'].image | [0]" --output text 2>/dev/null || true
}
echo "The dashboard runs $(running_image | sed 's/.*://')"

# --- 3. Snapshot -------------------------------------------------------------------------------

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

# --- 4. Plan -----------------------------------------------------------------------------------

plan_file="upgrade-$target.tfplan"
say "Running terraform plan"
terraform plan -input=false -var-file="$var_file" -out="$plan_file" >"$plan_file.log" 2>&1 || {
  cat "$plan_file.log" >&2
  restore
  fail "terraform plan failed. Read the error above, and UPGRADING.md."
}

# The resources that hold the data and the address of the deployment.
kept=$(terraform show -no-color "$plan_file" |
  grep -E '^  # (module\.company\.)?(aws_db_instance|aws_ebs_volume|aws_lb)\.[^ ]* (will be destroyed|must be replaced)' || true)
if [ -n "$kept" ]; then
  printf '%s\n' "$kept" >&2
  restore
  fail "the plan destroys or replaces the resources above. Do not apply it. Contact Ewake with this output."
fi
grep -E '^(Plan:|No changes)' "$plan_file.log" || true
echo "The whole plan is in $plan_file.log."

if [ "$confirm" = true ]; then
  printf '\nApply this plan and upgrade to %s? Type yes: ' "$target"
  read -r answer || answer=""
  if [ "$answer" != "yes" ]; then
    rm -f "$plan_file"
    restore
    fail "stopped before the apply. Nothing changed, except the snapshot."
  fi
fi

# --- 5. Apply ----------------------------------------------------------------------------------

say "Applying. This migrates the database, starts $target, and runs the one-time steps."
if ! terraform apply -input=false "$plan_file"; then
  rm -f "$plan_file"
  echo >&2
  echo "The apply failed. $var_file keeps app_image_tag = \"$target\"." >&2
  [ -z "$snapshot_id" ] || echo "The snapshot of the database before the upgrade is $snapshot_id." >&2
  fail "fix the cause above, then run ./upgrade.sh $target again. It applies only what is left."
fi
rm -f "$plan_file" "$backup"

# --- 6. Report ---------------------------------------------------------------------------------

say "Versions after the upgrade"
echo "dashboard: $(running_image | sed 's/.*://')"
for function in "$tenant-$company-reactive" "$tenant-$company-scheduled" "$tenant-rds-bootstrap"; do
  echo "$function: $(aws lambda get-function --function-name "$function" \
    --query 'Code.ImageUri' --output text 2>/dev/null | sed 's/.*://')"
done

# The output of the one-time steps, when this apply ran them.
streams=$(aws logs describe-log-streams --log-group-name "$log_group" \
  --log-stream-name-prefix one-time --query 'logStreams[].logStreamName' --output text 2>/dev/null || true)
if [ -n "$streams" ] && [ "$streams" != "None" ]; then
  say "Result of the conversion of the old flows"
  aws logs filter-log-events --log-group-name "$log_group" --log-stream-name-prefix one-time \
    --filter-pattern '?"Old flows converted" ?"not carried over" ?"Workflow schedules replaced" ?"Failed"' \
    --query 'events[].message' --output text 2>/dev/null | tr '\t' '\n' || true
  echo
  echo "Each \"Old flow setting not carried over\" line is a setting that the On-call setup cannot hold."
  echo "Set it again by hand in the dashboard, under On-call. The whole log: $log_group, streams one-time/*."
fi

say "Done. $target runs."
[ -z "$snapshot_id" ] || echo "Keep the snapshot $snapshot_id until you have checked the dashboard."
