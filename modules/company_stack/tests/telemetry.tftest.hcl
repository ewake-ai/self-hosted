# Run from this folder: terraform init -backend=false && terraform test
# The root holds the checks of the input. This file covers what reaches the runtimes.

mock_provider "aws" {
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
    name     = "acme", public_id = "acme", allowed_domains = ["acme.com"], cpu = 1024, memory = 2048, desired_count = 1
    features = { elasticsearch = false, langsmith = false, ambient = false }
  }
  project_name                   = "ewake"
  tenant_name                    = "acme"
  root_domain                    = "ewake.acme.com"
  aws_region                     = "eu-west-3"
  common_tags                    = {}
  one_time_steps                 = {}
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
  sidecar_image_tag              = "ewake-v1.0.0"
  reactive_service_image_uri     = "r/reactive:ewake-v1.0.0"
  db_migrate_image_uri           = "r/reactive:ewake-v1.0.0"
  lambda_image_uris              = { reactive = "r/lambda-reactive:ewake-v1.0.0" }
  lambda_bundle_image_uri        = "r/lambda-scheduled:ewake-v1.0.0"
  deployment_mode                = "byoc"
  reactive_lambda_memory_mb      = 10240
  scheduled_lambda_memory_mb     = 4096
  llm_models                     = {}
  telemetry_destinations         = []
}

run "empty_list" {
  command = plan

  assert {
    condition     = length(local.telemetry_env) == 0 && length(local.telemetry_secret_env) == 0
    error_message = "An empty list must set nothing on the runtimes."
  }
  assert {
    condition     = length(aws_secretsmanager_secret.telemetry) == 1
    error_message = "The secret must exist before a destination does, so that it can be filled first."
  }
}

run "root_default" {
  command = plan

  variables {
    telemetry_destinations = [{ name = "ewake", endpoint = "https://telemetry.ewake.ai", metrics = [] }]
  }

  assert {
    condition     = length(local.telemetry_env) == 0 && length(local.telemetry_secret_env) == 0
    error_message = "An entry with no scope must set nothing on the runtimes."
  }
  assert {
    condition     = !contains(keys(local.lambda_secret_env), "TELEMETRY_HEADERS")
    error_message = "An entry with no scope must not make the Lambdas read the secret."
  }
}

run "one_scope" {
  command = plan

  variables {
    telemetry_destinations = [{ name = "ewake", endpoint = "https://telemetry.ewake.ai", metrics = ["system"] }]
  }

  assert {
    condition     = jsondecode(local.telemetry_env["TELEMETRY_DESTINATIONS"]) == [{ name = "ewake", endpoint = "https://telemetry.ewake.ai", metrics = ["system"] }]
    error_message = "The destination must reach the runtimes as it is."
  }
  assert {
    condition     = contains(keys(local.telemetry_secret_env), "TELEMETRY_HEADERS")
    error_message = "The task must read the headers secret."
  }
  assert {
    condition     = contains(keys(local.lambda_secret_env), "TELEMETRY_HEADERS")
    error_message = "The Lambdas must read the headers secret."
  }
}

run "one_entry_with_no_scope" {
  command = plan

  variables {
    telemetry_destinations = [
      { name = "ewake", endpoint = "https://telemetry.ewake.ai", metrics = [] },
      { name = "ours", endpoint = "http://otel-collector.internal:4318", metrics = ["system", "usage"] },
    ]
  }

  assert {
    condition     = jsondecode(local.telemetry_env["TELEMETRY_DESTINATIONS"])[*].name == ["ours"]
    error_message = "Only a destination with a scope must reach the runtimes."
  }
}
