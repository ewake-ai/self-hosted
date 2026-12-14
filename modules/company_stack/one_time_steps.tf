# Runs each one-time step of an upgrade once, in a one-off ECS task. The root one_time_steps.tf
# has the list of steps and says how to add, repeat or remove one.
#
# A step runs after the dashboard serves the new version. terraform_data.one_time_step is the
# record that it ran. A failure leaves it tainted, so the next apply runs the step again.

locals {
  # Runs each script of the step, also when one before it fails, and then exits 1. A script that
  # the image does not hold is skipped: a later image can drop a script that has no data left
  # to convert. Any other error of the check fails the step.
  one_time_command = <<-EOT
    cd /app || exit 1
    failed=0
    for script in $ONE_TIME_SCRIPTS; do
      found=0
      node -e 'process.exit(require("/app/package.json").scripts[process.argv[1]] ? 0 : 3)' "$script" || found=$?
      if [ "$found" -eq 0 ]; then
        npm run "$script" || failed=1
      elif [ "$found" -eq 3 ]; then
        echo "One-time script skipped: $script is not in this image."
      else
        failed=1
      fi
    done
    exit $failed
  EOT
}

resource "aws_ecs_task_definition" "one_time_step" {
  for_each = local.is_byoc ? var.one_time_steps : {}

  family                   = "${local.arn_prefix}-one-time-${each.key}"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = 1024
  memory                   = 2048
  execution_role_arn       = aws_iam_role.task.arn
  # The task role of the dashboard: the scripts write EventBridge schedules.
  task_role_arn = aws_iam_role.task.arn

  # The dashboard container with its variables and secrets, without the sidecars. It comes
  # from the local, not from aws_ecs_task_definition.reactive: see local.reactive_container.
  container_definitions = jsonencode([
    merge(local.reactive_container, {
      portMappings = []
      command      = ["sh", "-c", local.one_time_command]
      environment = concat(local.reactive_container.environment, [
        { name = "ONE_TIME_SCRIPTS", value = join(" ", each.value) },
        # ts-node type-checks each script before it runs it, which needs about 2 GB. The
        # scripts are checked when Ewake builds them, so the check is skipped here.
        { name = "TS_NODE_TRANSPILE_ONLY", value = "true" },
      ])
      # The log group of the dashboard, under its own stream prefix.
      logConfiguration = merge(local.reactive_container.logConfiguration, {
        options = merge(local.reactive_container.logConfiguration.options, { awslogs-stream-prefix = "one-time" })
      })
    })
  ])

  tags = local.tags
}

resource "terraform_data" "one_time_step" {
  for_each = local.is_byoc ? var.one_time_steps : {}

  # No triggers_replace: the step runs when this resource is created, and never again.

  provisioner "local-exec" {
    interpreter = ["/bin/sh", "-c"]
    environment = {
      STEP            = each.key
      CLUSTER         = var.ecs_cluster_arn
      TASK_DEF        = aws_ecs_task_definition.one_time_step[each.key].arn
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
        echo "The one-time step $STEP did not start: $(echo "$started" | cut -f2)" >&2
        exit 1
      fi
      echo "One-time step $STEP runs in task $task_arn"
      # One wait ends after 10 minutes. A large database can need more, and a second task
      # beside a running one must not start, so wait for up to one hour.
      waits=0
      until aws ecs wait tasks-stopped --cluster "$CLUSTER" --tasks "$task_arn"; do
        waits=$((waits + 1))
        if [ "$waits" -ge 6 ]; then
          echo "The one-time step $STEP still runs in task $task_arn. Wait until it stops, then apply again." >&2
          exit 1
        fi
      done
      # A pull failure or an out-of-memory stop leaves exitCode null, so compare against a literal 0.
      exit_code=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$task_arn" \
        --query 'tasks[0].containers[0].exitCode' --output text)
      if [ "$exit_code" != "0" ]; then
        aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$task_arn" \
          --query 'tasks[0].[stoppedReason,containers[0].reason]' --output text >&2
        echo "The one-time step $STEP exited $exit_code. Its log is in $LOG_GROUP, stream prefix one-time. The next apply runs it again." >&2
        exit 1
      fi
      echo "The one-time step $STEP is done. Its log is in $LOG_GROUP, stream prefix one-time."
    EOT
  }

  # After the new dashboard serves: its start stores the workflow templates that the old-flows
  # step writes into, and a start at the same time as that step makes the step fail on a
  # duplicate name. reactive_deploy waits for services-stable, and with the default minimum
  # healthy percent of 100 the old task stops only after the new one passes the health check of
  # the load balancer, which /health answers only after the start.
  depends_on = [terraform_data.reactive_deploy]
}
