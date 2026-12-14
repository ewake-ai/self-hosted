# Run from this folder: terraform init -backend=false && terraform test
# The root one_time_steps.tf decides which steps run. This file covers the task of a step.

mock_provider "aws" {
  # The defaults below are known in the plan, so that a run can read the container definitions.
  override_during = plan

  mock_resource "aws_secretsmanager_secret" {
    defaults = { arn = "arn:aws:secretsmanager:eu-west-3:123456789012:secret:acme-AbCdEf" }
  }
  mock_resource "aws_instance" {
    defaults = { private_ip = "10.0.0.10" }
  }
  mock_resource "aws_sqs_queue" {
    defaults = {
      arn = "arn:aws:sqs:eu-west-3:123456789012:acme"
      url = "https://sqs.eu-west-3.amazonaws.com/123456789012/acme"
    }
  }
  mock_data "aws_region" {
    defaults = { name = "eu-west-3" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
}

variables {
  company = {
    name     = "acme", public_id = "acme", allowed_domains = ["acme.com", "partner.io"], cpu = 1024, memory = 2048, desired_count = 1
    features = { elasticsearch = false, langsmith = false, ambient = false }
  }
  project_name                   = "ewake"
  tenant_name                    = "acme"
  root_domain                    = "ewake.acme.com"
  aws_region                     = "eu-west-3"
  common_tags                    = {}
  telemetry_destinations         = []
  vpc_id                         = "vpc-1"
  private_subnets                = ["subnet-1", "subnet-2"]
  ecs_cluster_arn                = "arn:aws:ecs:eu-west-3:123456789012:cluster/acme"
  alb_arn                        = "arn:aws:elasticloadbalancing:eu-west-3:123456789012:loadbalancer/app/a/1"
  alb_dns_name                   = "alb.example.com"
  alb_zone_id                    = "Z1"
  alb_listener_arn               = "arn:aws:elasticloadbalancing:eu-west-3:123456789012:listener/app/a/1/2"
  ecs_task_sg_id                 = "sg-1"
  rds_endpoint                   = "db.example.com"
  rds_resource_id                = "db-1"
  rds_port                       = 5432
  rds_master_secret_arn          = "arn:aws:secretsmanager:eu-west-3:123456789012:secret:ewake/acme/rds/master-AbCdEf"
  bootstrap_lambda_function_name = "acme-rds-bootstrap"
  datadog_forwarder_arn          = null
  ecr_repository_urls            = { reactive = "r/reactive", "dex-sidecar" = "r/dex", "log-clustering-sidecar" = "r/lc", "cloudwatch-mcp" = "r/cw" }
  sidecar_image_tag              = "ewake-v1.3.0"
  reactive_service_image_uri     = "r/reactive:ewake-v1.3.0"
  db_migrate_image_uri           = "r/reactive:ewake-v1.3.0"
  lambda_image_uris              = { reactive = "r/lambda-reactive:ewake-v1.3.0" }
  lambda_bundle_image_uri        = "r/lambda-scheduled:ewake-v1.3.0"
  deployment_mode                = "byoc"
  reactive_lambda_memory_mb      = 10240
  scheduled_lambda_memory_mb     = 4096
  llm_models                     = {}
  one_time_steps                 = { old-flows = ["convert:old-flows", "replace:workflow-schedules"] }
}

run "one_step" {
  command = plan

  assert {
    condition     = keys(terraform_data.one_time_step) == ["old-flows"]
    error_message = "Each step must have its own record."
  }
  assert {
    condition     = [for c in jsondecode(aws_ecs_task_definition.one_time_step["old-flows"].container_definitions) : c.name] == ["reactive"]
    error_message = "The task must hold the dashboard container only, with no sidecar."
  }
  assert {
    condition = { for e in jsondecode(aws_ecs_task_definition.one_time_step["old-flows"].container_definitions)[0].environment : e.name => e.value if contains(["ONE_TIME_SCRIPTS", "TS_NODE_TRANSPILE_ONLY", "ALLOWED_DOMAINS"], e.name) } == {
      ONE_TIME_SCRIPTS       = "convert:old-flows replace:workflow-schedules"
      TS_NODE_TRANSPILE_ONLY = "true"
      ALLOWED_DOMAINS        = "acme.com,partner.io"
    }
    error_message = "The task must get its scripts, no type check, and the variables of the dashboard."
  }
  assert {
    condition     = jsondecode(aws_ecs_task_definition.one_time_step["old-flows"].container_definitions)[0].logConfiguration.options.awslogs-stream-prefix == "one-time"
    error_message = "The log of a step must have its own stream prefix, which upgrade.sh reads."
  }
  assert {
    condition     = jsondecode(aws_ecs_task_definition.one_time_step["old-flows"].container_definitions)[0].portMappings == []
    error_message = "The task must not open the port of the dashboard."
  }
}

run "no_step" {
  command = plan

  variables {
    one_time_steps = {}
  }

  assert {
    condition     = length(terraform_data.one_time_step) == 0 && length(aws_ecs_task_definition.one_time_step) == 0
    error_message = "With no step to run, the deployment must have no task and no record."
  }
}
