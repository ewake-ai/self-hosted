# Run from this folder: terraform init -backend=false && terraform test
# The root holds the checks of the input. This file covers what reaches the runtimes.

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
  one_time_steps                 = {}
}

run "two_domains" {
  command = plan

  assert {
    condition = { for e in jsondecode(aws_ecs_task_definition.reactive.container_definitions)[0].environment : e.name => e.value if strcontains(e.name, "DOMAIN") } == {
      ALLOWED_DOMAINS       = "acme.com,partner.io"
      COMPANY_DOMAIN        = "acme.com"
      ALLOWED_EMAIL_DOMAINS = "acme.com,partner.io"
    }
    error_message = "The dashboard must get the whole list, and the two variables that an older image reads."
  }
  assert {
    condition     = jsondecode(aws_lambda_invocation.seed_company.input).company.domain == "acme.com"
    error_message = "The seed must get the first domain."
  }
}

run "one_domain" {
  command = plan

  variables {
    company = {
      name     = "acme", public_id = "acme", allowed_domains = ["acme.com"], cpu = 1024, memory = 2048, desired_count = 1
      features = { elasticsearch = false, langsmith = false, ambient = false }
    }
  }

  assert {
    condition = { for e in jsondecode(aws_ecs_task_definition.reactive.container_definitions)[0].environment : e.name => e.value if strcontains(e.name, "DOMAIN") } == {
      ALLOWED_DOMAINS       = "acme.com"
      COMPANY_DOMAIN        = "acme.com"
      ALLOWED_EMAIL_DOMAINS = "acme.com"
    }
    error_message = "One domain must also reach an older image, whose database can hold another one."
  }
}

run "agent_lambda" {
  command = plan

  module {
    source = "./lambdas"
  }

  variables {
    arn_prefix                 = "acme-acme"
    ssm_path                   = "ewake/acme/acme"
    task_role_arn              = "arn:aws:iam::123456789012:role/acme-acme-task"
    secret_env                 = {}
    neo4j_uri                  = "bolt://10.0.0.10:7687"
    neo4j_username             = "neo4j"
    datadog_base_env           = {}
    reactive_image_uri         = "r/lambda-reactive:ewake-v1.3.0"
    sqs_queue_arn              = "arn:aws:sqs:eu-west-3:123456789012:acme"
    elasticsearch_url          = null
    elasticsearch_api_key      = null
    cloudwatch_mcp_url         = null
    log_clustering_sidecar_url = "http://task:8000"
    tags                       = {}
    langsmith_enabled          = false
    datadog_enabled            = false
    elasticsearch_enabled      = false
    internal_reactive_base_url = "http://task:3000"
    internal_sg_id             = "sg-2"
    company_base_url           = "https://acme.ewake.acme.com"
  }

  assert {
    condition     = aws_lambda_function.reactive_processor.environment[0].variables["ALLOWED_DOMAINS"] == "acme.com,partner.io"
    error_message = "The agent Lambda must get the whole list."
  }
}
