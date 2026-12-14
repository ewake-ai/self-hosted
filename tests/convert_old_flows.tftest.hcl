# Run from the root: terraform init -backend=false && terraform test
# Needs Terraform 1.17 or later: an older version cannot mock the ephemeral resource of rds.tf.
#
# The conversion task exists from ewake-v1.0.0 on, the first release whose image has the scripts,
# and for a tag that is not a release, such as a build of your own.

mock_provider "aws" {}

variables {
  tenant_name         = "acme"
  root_domain         = "ewake.acme.com"
  acm_certificate_arn = "arn:aws:acm:eu-west-3:123456789012:certificate/00000000-0000-0000-0000-000000000000"
  azs                 = ["eu-west-3a", "eu-west-3b"]
  company             = { name = "acme", public_id = "acme", allowed_domains = ["acme.com"] }
}

run "release_before_the_scripts" {
  command = plan

  variables {
    app_image_tag = "ewake-v0.273.3"
  }

  assert {
    condition     = local.app_version == 273003
    error_message = "ewake-v0.273.3 must be the number 273003."
  }

  assert {
    condition     = !module.company.convert_old_flows
    error_message = "A release before ewake-v1.0.0 has no scripts to run."
  }
}

run "first_release_with_the_scripts" {
  command = plan

  variables {
    app_image_tag = "ewake-v1.0.0"
  }

  assert {
    condition     = module.company.convert_old_flows
    error_message = "ewake-v1.0.0 must run the conversion."
  }
}

run "later_release" {
  command = plan

  variables {
    app_image_tag = "ewake-v1.3.0"
  }

  assert {
    condition     = local.app_version == 1003000 && module.company.convert_old_flows
    error_message = "ewake-v1.3.0 must run the conversion."
  }
}

run "own_build" {
  command = plan

  variables {
    app_image_tag = "my-build-1"
  }

  assert {
    condition     = local.app_version == null && module.company.convert_old_flows
    error_message = "A tag that is not a release must run the conversion."
  }
}
