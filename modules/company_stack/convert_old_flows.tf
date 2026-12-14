# The one-time conversion of an install that ran a version before ewake-v1.0.0. It moves the old
# alert agents, routines and incident flows into the On-call setup, replaces the old routine
# schedules, and writes the old feedback clicks as votes. The scripts are in the image from
# ewake-v1.0.0 on. Each is safe to run again: a second run writes nothing new, and a new install
# has nothing to convert.
#
# It runs once for each deployment, after the dashboard serves the new version. The state of
# terraform_data.convert_old_flows is the record that it ran. A failure leaves it tainted, so the
# next apply runs it again.
#
# Keep this file while ewake-ai/back keeps the scripts. Remove the two resources in the release
# that follows their removal, with a `removed` block for each.

locals {
  # Each script runs, also when one before it fails, and the task then exits 1. The output of
  # each is in the log group of the dashboard, under the stream prefix one-time.
  convert_old_flows_command = join(" ", [
    "failed=0;",
    "for script in convert:old-flows replace:workflow-schedules backfill:feedback-votes; do",
    "npm run \"$script\" || failed=1;",
    "done;",
    "exit $failed",
  ])
}

resource "aws_ecs_task_definition" "convert_old_flows" {
  count = local.is_byoc && var.convert_old_flows ? 1 : 0

  family                   = "${local.arn_prefix}-convert-old-flows"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = 1024
  memory                   = 2048
  execution_role_arn       = aws_iam_role.task.arn
  # The task role of the dashboard: the scripts write EventBridge schedules.
  task_role_arn = aws_iam_role.task.arn

  # The dashboard container with its variables and secrets, without the sidecars.
  container_definitions = jsonencode([
    for container in jsondecode(aws_ecs_task_definition.reactive.container_definitions) :
    merge(container, {
      portMappings = []
      command      = ["sh", "-c", local.convert_old_flows_command]
      environment = concat(container.environment, [
        # ts-node type-checks each script before it runs it, which needs about 2 GB. The
        # scripts are checked when Ewake builds them, so the check is skipped here.
        { name = "TS_NODE_TRANSPILE_ONLY", value = "true" },
      ])
      logConfiguration = merge(container.logConfiguration, {
        options = merge(container.logConfiguration.options, { awslogs-stream-prefix = "one-time" })
      })
    }) if container.name == "reactive"
  ])

  tags = local.tags
}

resource "terraform_data" "convert_old_flows" {
  count = local.is_byoc && var.convert_old_flows ? 1 : 0

  # A constant, so that the conversion runs once for each deployment, and not again for each
  # new version.
  triggers_replace = ["old-flows"]

  provisioner "local-exec" {
    interpreter = ["/bin/sh", "-c"]
    environment = {
      CLUSTER         = var.ecs_cluster_arn
      TASK_DEF        = aws_ecs_task_definition.convert_old_flows[0].arn
      SUBNETS         = join(",", var.private_subnets)
      SECURITY_GROUPS = join(",", [var.ecs_task_sg_id, aws_security_group.internal.id])
      LOG_GROUP       = aws_cloudwatch_log_group.ecs_reactive.name
      AWS_REGION      = var.aws_region
    }
    command = <<-EOT
      set -eu
      started=$(aws ecs run-task \
        --cluster "$CLUSTER" \
        --task-definition "$TASK_DEF" \
        --launch-type FARGATE \
        --network-configuration "awsvpcConfiguration={subnets=[$SUBNETS],securityGroups=[$SECURITY_GROUPS],assignPublicIp=DISABLED}" \
        --query '{arn:tasks[0].taskArn,failure:failures[0].reason}' --output text)
      task_arn=$(echo "$started" | cut -f1)
      # RunTask reports capacity and subnet problems in failures[] with an HTTP 200.
      if [ "$task_arn" = "None" ]; then
        echo "The conversion of the old flows did not start: $(echo "$started" | cut -f2)" >&2
        exit 1
      fi
      echo "Converting the old flows in task $task_arn"
      aws ecs wait tasks-stopped --cluster "$CLUSTER" --tasks "$task_arn"
      # A pull failure or an out-of-memory stop leaves exitCode null, so compare against a literal 0.
      exit_code=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$task_arn" \
        --query 'tasks[0].containers[0].exitCode' --output text)
      if [ "$exit_code" != "0" ]; then
        aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$task_arn" \
          --query 'tasks[0].[stoppedReason,containers[0].reason]' --output text >&2
        echo "The conversion of the old flows exited $exit_code. Its log is in $LOG_GROUP, stream prefix one-time. The next apply runs it again." >&2
        exit 1
      fi
      echo "The old flows are converted. The log is in $LOG_GROUP, stream prefix one-time."
    EOT
  }

  # After the new dashboard serves: its start stores the workflow templates that the
  # conversion writes into, and a start at the same time as the conversion makes the conversion
  # fail on a duplicate name. reactive_deploy waits for services-stable, and with the default
  # minimum healthy percent of 100 the old task stops only after the new one passes the health
  # check of the load balancer, which /health answers only after the start.
  depends_on = [terraform_data.reactive_deploy]
}
