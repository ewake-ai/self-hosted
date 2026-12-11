# Run from the root: terraform init -backend=false && terraform test
# Needs Terraform 1.17 or later: an older version cannot mock the ephemeral resource of rds.tf.

mock_provider "aws" {}

variables {
  tenant_name         = "acme"
  root_domain         = "ewake.acme.com"
  app_image_tag       = "ewake-v1.0.0"
  acm_certificate_arn = "arn:aws:acm:eu-west-3:123456789012:certificate/00000000-0000-0000-0000-000000000000"
  azs                 = ["eu-west-3a", "eu-west-3b"]
}

run "one_list" {
  command = plan

  variables {
    company = { name = "acme", public_id = "acme", allowed_domains = ["acme.com", "partner.io"] }
  }

  assert {
    condition     = join(",", var.company.allowed_domains) == "acme.com,partner.io"
    error_message = "The module must get the list as it is."
  }
}

run "empty_list" {
  command = plan

  variables {
    company = { name = "acme", public_id = "acme", allowed_domains = [] }
  }

  expect_failures = [var.company]
}

run "not_a_domain" {
  command = plan

  variables {
    company = { name = "acme", public_id = "acme", allowed_domains = ["@Acme.com"] }
  }

  expect_failures = [var.company]
}
