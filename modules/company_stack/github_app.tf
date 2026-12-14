# The GitHub App this deployment acts as, at ${ssm_path}/github-app.
#
# Optional, and there are two ways to fill it. Set the three variables below to seed it from an
# App you already have, or leave them null and register one from the dashboard, which writes this
# same path itself from what GitHub returns. Nothing here records which happened: the dashboard
# resolves the secret when it needs it, so an App registered after the apply needs no plan and no
# restart. `${ssm_path}/*` in iam.tf already carries the grant that lets it write.
#
# All three or none. Two of the three would leave the dashboard offering to register an App while
# your tfvars say you already have one, so terraform refuses the plan instead.
#
# Deliberately not under ${ssm_path}/integrations/: the application creates and deletes secrets
# under that prefix at runtime, and would fight terraform over one placed there.
#
# The private key and the webhook secret are ephemeral variables, written through a write-only
# argument. Terraform sends them to Secrets Manager and stores neither in the plan nor in the
# state. It cannot see that one changed either, so github_app_secret_version says when to write.

variable "github_app_client_id" {
  description = "Client ID of the GitHub App this deployment acts as — \"Client ID\" on the App's settings page. Null, with the other two, to leave the App unregistered and register one from the dashboard instead."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.github_app_client_id == null ? true : trimspace(var.github_app_client_id) != ""
    error_message = "github_app_client_id is blank. Pass null to register the App from the dashboard instead — a blank string is almost always an unexpanded variable."
  }
}

variable "github_app_slug" {
  description = "Slug of that App: the URL-safe name GitHub derives from its title, and the <slug> in github.com/apps/<slug>. It is the only way to address an App in an install URL. Read it off the App's settings URL."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.github_app_slug == null || can(regex("^[a-z0-9-]+$", var.github_app_slug))
    error_message = "github_app_slug must be a GitHub App slug: lowercase letters, digits and hyphens. Read it off the App's settings URL, or pass null to register the App from the dashboard instead."
  }
}

variable "github_app_private_key" {
  description = "PEM contents of a private key generated on that App's settings page — the file itself, newlines and all, not a path to it. Signs the App JWT that mints installation tokens. Not stored in terraform state."
  type        = string
  default     = null
  sensitive   = true
  ephemeral   = true
  nullable    = true

  validation {
    condition     = var.github_app_private_key == null ? true : trimspace(var.github_app_private_key) != ""
    error_message = "github_app_private_key is blank. Pass null to register the App from the dashboard instead — a blank string is almost always an unexpanded variable."
  }

  # Checked here and not in a precondition, because a resource cannot read an ephemeral value.
  validation {
    condition     = (var.github_app_private_key != null) == (var.github_app_client_id != null)
    error_message = "github_app_client_id, github_app_slug and github_app_private_key go together. Set all three to seed an App you already have, or none to register one from the dashboard."
  }
}

variable "github_app_webhook_secret" {
  description = "Webhook secret of that App, the \"Webhook secret\" field on its settings page. The deployment checks every webhook delivery from the App against it. Null for an App with no webhook. Not stored in terraform state."
  type        = string
  default     = null
  sensitive   = true
  ephemeral   = true
  nullable    = true

  validation {
    condition     = var.github_app_webhook_secret == null ? true : trimspace(var.github_app_webhook_secret) != ""
    error_message = "github_app_webhook_secret is blank. Pass null to run without a webhook — a blank string is almost always an unexpanded variable."
  }

  # The webhook secret is written into the App's own secret, which only exists when the App is set.
  validation {
    condition     = var.github_app_webhook_secret == null || var.github_app_client_id != null
    error_message = "github_app_webhook_secret needs the GitHub App: set github_app_client_id, github_app_slug and github_app_private_key too."
  }
}

variable "github_app_secret_version" {
  description = "Raise it by one after you change github_app_client_id, github_app_slug, github_app_private_key or github_app_webhook_secret. Terraform does not store the key, so it cannot see the change, and it writes the secret again only when this number changes."
  type        = number
  default     = 1
  nullable    = false

  validation {
    condition     = var.github_app_secret_version >= 1 && floor(var.github_app_secret_version) == var.github_app_secret_version
    error_message = "github_app_secret_version must be a whole number, 1 or more."
  }
}

locals {
  # The two arguments that are not secret. The private key is ephemeral, so it cannot decide
  # whether a resource exists. Its own validation ties it to the client ID.
  github_app_given = compact([
    var.github_app_client_id != null ? "github_app_client_id" : "",
    var.github_app_slug != null ? "github_app_slug" : "",
  ])

  github_app_enabled = length(local.github_app_given) == 2
}

resource "terraform_data" "github_app_shape" {
  lifecycle {
    precondition {
      condition = local.github_app_enabled || length(local.github_app_given) == 0
      error_message = join(" ", [
        "github_app_client_id, github_app_slug and github_app_private_key go together:",
        "only ${join(", ", local.github_app_given)} was set.",
        "Set all three to seed an App you already have, or none to register one from the dashboard."
      ])
    }
  }
}

resource "aws_secretsmanager_secret" "github_app" {
  count       = local.github_app_enabled ? 1 : 0
  name        = "${local.ssm_path}/github-app"
  description = "Credentials of the GitHub App this deployment acts as (CLIENT_ID, APP_SLUG, APP_PRIVATE_KEY, and WEBHOOK_SECRET when set). Written from terraform variables; the dashboard resolves this secret at request time."
  tags        = local.tags

  # No recovery window, because the three variables are something you can unset. AWS's 30-day
  # default would only schedule the deletion and keep the name reserved for those 30 days, so
  # turning the App off and back on a week later would fail the apply with "already scheduled for
  # deletion" and no way forward but the CLI. Nothing is lost by deleting it outright: terraform is
  # the only writer and rewrites every key from your variables on the next apply.
  recovery_window_in_days = 0
}

# Write-only: terraform sends the value and keeps no copy, so a rotated key reaches the secret
# only when github_app_secret_version changes.
resource "aws_secretsmanager_secret_version" "github_app" {
  count     = local.github_app_enabled ? 1 : 0
  secret_id = aws_secretsmanager_secret.github_app[0].id
  secret_string_wo = jsonencode(merge(
    {
      CLIENT_ID       = var.github_app_client_id
      APP_SLUG        = var.github_app_slug
      APP_PRIVATE_KEY = var.github_app_private_key
    },
    var.github_app_webhook_secret == null ? {} : { WEBHOOK_SECRET = var.github_app_webhook_secret }
  ))
  secret_string_wo_version = var.github_app_secret_version
}
