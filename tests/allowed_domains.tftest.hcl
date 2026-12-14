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
    condition     = join(",", local.allowed_domains) == "acme.com,partner.io"
    error_message = "The module must get the list as it is."
  }
}

run "deprecated_settings" {
  command = plan

  variables {
    company = { name = "acme", public_id = "acme", domain = "acme.com", allowed_email_domains = ["partner.io"] }
  }

  assert {
    condition     = join(",", local.allowed_domains) == "acme.com,partner.io"
    error_message = "The deprecated settings must build the same list, with domain first."
  }
}

run "both_forms" {
  command = plan

  variables {
    company = { name = "acme", public_id = "acme", domain = "acme.com", allowed_domains = ["acme.com"] }
  }

  expect_failures = [var.company]
}

run "list_with_deprecated_extra_domains" {
  command = plan

  variables {
    company = { name = "acme", public_id = "acme", allowed_domains = ["acme.com"], allowed_email_domains = ["partner.io"] }
  }

  expect_failures = [var.company]
}

run "no_domain" {
  command = plan

  variables {
    company = { name = "acme", public_id = "acme" }
  }

  expect_failures = [var.company]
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

run "two_domains_in_domain" {
  command = plan

  variables {
    company = { name = "acme", public_id = "acme", domain = "acme.com,partner.io" }
  }

  expect_failures = [var.company]
}

run "domain_with_at_sign" {
  command = plan

  variables {
    company = { name = "acme", public_id = "acme", domain = "@acme.com" }
  }

  expect_failures = [var.company]
}

run "domain_with_capital_letter" {
  command = plan

  variables {
    company = { name = "acme", public_id = "acme", domain = "Acme.com" }
  }

  assert {
    condition     = join(",", local.allowed_domains) == "Acme.com"
    error_message = "A deployment that runs with a capital letter today must still plan."
  }
}

run "release_without_sidecar_images" {
  command = plan

  variables {
    app_image_tag = "ewake-v0.273.5"
    company       = { name = "acme", public_id = "acme", allowed_domains = ["acme.com"] }
  }

  expect_failures = [var.app_image_tag]
}
