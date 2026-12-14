# Needs Terraform 1.17 or later: an older version cannot mock the ephemeral resource of rds.tf.
# modules/company_stack/tests covers what reaches the runtimes, and runs on 1.11.

mock_provider "aws" {}

variables {
  tenant_name         = "acme"
  root_domain         = "ewake.acme.com"
  app_image_tag       = "ewake-v1.0.0"
  acm_certificate_arn = "arn:aws:acm:eu-west-3:123456789012:certificate/00000000-0000-0000-0000-000000000000"
  azs                 = ["eu-west-3a", "eu-west-3b"]
  company = {
    name = "acme", public_id = "acme", allowed_domains = ["acme.com"]
  }
}

run "unknown_scope" {
  command = plan

  variables {
    telemetry_destinations = [{ name = "ewake", endpoint = "https://telemetry.ewake.ai", metrics = ["logs"] }]
  }

  expect_failures = [var.telemetry_destinations]
}

run "same_name_two_times" {
  command = plan

  variables {
    telemetry_destinations = [
      { name = "ewake", endpoint = "https://telemetry.ewake.ai" },
      { name = "ewake", endpoint = "http://otel-collector.internal:4318" },
    ]
  }

  expect_failures = [var.telemetry_destinations]
}

run "name_not_a_secret_key" {
  command = plan

  variables {
    telemetry_destinations = [{ name = "Our Collector", endpoint = "http://otel-collector.internal:4318" }]
  }

  expect_failures = [var.telemetry_destinations]
}

run "endpoint_with_no_scheme" {
  command = plan

  variables {
    telemetry_destinations = [{ name = "ours", endpoint = "otel-collector.internal:4318" }]
  }

  expect_failures = [var.telemetry_destinations]
}

run "two_valid_destinations" {
  command = plan

  variables {
    telemetry_destinations = [
      { name = "ewake", endpoint = "https://telemetry.ewake.ai", metrics = ["system"] },
      { name = "our_collector-2", endpoint = "http://otel-collector.internal:4318", metrics = ["system", "usage"] },
    ]
  }

  assert {
    condition     = length(var.telemetry_destinations) == 2
    error_message = "A valid list must pass every check."
  }
}
