# Run from the root: terraform init -backend=false && terraform test
# Needs Terraform 1.17 or later: an older version cannot mock the ephemeral resource of rds.tf.
#
# Which one-time steps an apply runs (one_time_steps.tf). The scripts are in the image from
# ewake-v1.0.0 on.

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
    condition     = length(local.one_time_steps_due) == 0
    error_message = "A release before ewake-v1.0.0 has no scripts to run, and must not record a step as done."
  }
}

run "first_release_with_the_scripts" {
  command = plan

  variables {
    app_image_tag = "ewake-v1.0.0"
  }

  assert {
    condition     = local.one_time_steps_due == local.one_time_steps
    error_message = "ewake-v1.0.0 must run every step."
  }
}

run "later_release" {
  command = plan

  variables {
    app_image_tag = "ewake-v1.3.0"
  }

  assert {
    condition     = local.app_version == 1003000 && local.one_time_steps_due == local.one_time_steps
    error_message = "ewake-v1.3.0 must run every step."
  }
}

run "own_build" {
  command = plan

  variables {
    app_image_tag = "my-build-1"
  }

  assert {
    condition     = local.app_version == null && local.one_time_steps_due == local.one_time_steps
    error_message = "A tag that is not a release must run every step."
  }
}

run "step_done_by_hand" {
  command = plan

  variables {
    app_image_tag       = "ewake-v1.3.0"
    one_time_steps_done = ["old-flows"]
  }

  assert {
    condition     = keys(local.one_time_steps_due) == ["feedback-votes"]
    error_message = "A step that someone ran by hand must not run again."
  }
}

run "unknown_step" {
  command = plan

  variables {
    app_image_tag       = "ewake-v1.3.0"
    one_time_steps_done = ["old-flow"]
  }

  expect_failures = [var.one_time_steps_done]
}
