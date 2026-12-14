# Contact Ewake to add a region: the images must be replicated there first.
variable "aws_region" {
  description = "AWS region to deploy into. Only eu-west-3 is supported."
  type        = string
  default     = "eu-west-3"

  validation {
    condition     = contains(["eu-west-3"], var.aws_region)
    error_message = "aws_region must be one of: eu-west-3. Ewake's container images are only published there, so any other region fails at image pull with a hostname that does not exist. Ask your Ewake contact to add the region you need."
  }
}

# Usually the same as company.name. The two stay separate so resource and ARN
# prefixes keep one shape.
variable "tenant_name" {
  description = "Identifier for this deployment. Lowercase letters and digits, starting with a letter, 21 characters maximum. Used in resource names."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{0,20}$", var.tenant_name))
    error_message = "tenant_name must be lowercase alphanumeric, start with a letter, and be at most 21 chars (so the ALB name stays under the 32-char AWS limit)."
  }
}

variable "company" {
  description = "The company served by this deployment: name, public_id, allowed email domains, and the SSO connector IDs to enable."
  type = object({
    name          = string
    public_id     = string
    cpu           = optional(number, 1024)
    memory        = optional(number, 2048)
    desired_count = optional(number, 1)
    # Empty is a trap: Dex refuses to start with no connectors, so the sidecar dies on boot
    # while reactive keeps serving — a healthy-looking deployment nobody can sign in to.
    # Each redirect URI is this deployment's own host.
    sso_connectors = optional(list(string), [])
    # Keeps the username and password form next to the SSO connectors, for the
    # admin password in Secrets Manager. With no connector the form is always shown.
    password_login = optional(bool, false)
    # Email domains whose users may sign in with SSO, your own domain first. From
    # ewake-v1.3.0, the first person from one of them to sign in becomes the admin, so never
    # list a public domain such as gmail.com.
    allowed_domains = optional(list(string))
    # Deprecated: the two settings that allowed_domains replaces. A later major version
    # removes them.
    domain                = optional(string)
    allowed_email_domains = optional(list(string), [])
    # Your own Braintrust project, where agent traces go. See README → "Agent traces
    # in Braintrust". Unset sends traces nowhere.
    braintrust = optional(object({
      api_key_secret_arn = string
      project            = optional(string)
      app_url            = optional(string)
    }))
    features = optional(object({
      elasticsearch        = optional(bool, false)
      langsmith            = optional(bool, false)
      ambient              = optional(bool, true)
      cloudwatchMcpSidecar = optional(bool, false)
    }), {})
  })

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{0,32}$", var.company.name))
    error_message = "company.name must be lowercase alphanumeric, start with a letter, and be at most 33 chars."
  }

  validation {
    condition = (var.company.allowed_domains == null) != (var.company.domain == null) && (
      var.company.allowed_domains == null || length(var.company.allowed_email_domains) == 0
    )
    error_message = "Set exactly one form: company.allowed_domains, or the deprecated company.domain with company.allowed_email_domains."
  }

  validation {
    condition     = var.company.allowed_domains == null ? true : length(var.company.allowed_domains) > 0
    error_message = "company.allowed_domains must list at least one email domain."
  }

  validation {
    # Capital letters and outer spaces pass, because the application ignores both.
    condition     = var.company.domain == null ? true : can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$", lower(trimspace(var.company.domain))))
    error_message = "company.domain takes one domain such as \"example.com\", without \"@\"."
  }

  validation {
    condition = alltrue([
      for d in concat(coalesce(var.company.allowed_domains, []), var.company.allowed_email_domains) : can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$", d))
    ])
    error_message = "company.allowed_domains and company.allowed_email_domains take lowercase domains such as \"example.com\", without \"@\"."
  }
}

variable "root_domain" {
  description = "Domain you own and have delegated to a Route53 hosted zone in this account."
  type        = string
}

variable "company_host" {
  description = "Host the dashboard is served on. Defaults to <company.name>.<root_domain>. Must be root_domain itself or one label under it, unless you supply your own certificate."
  type        = string
  default     = null

  validation {
    # Only binding while acm.tf issues the cert. A customer-supplied certificate
    # carries whatever names they put on it, so the wildcard's one-label reach
    # stops being our constraint to enforce.
    condition = (
      var.acm_certificate_arn != null ||
      var.company_host == null ||
      var.company_host == var.root_domain ||
      (
        endswith(var.company_host, ".${var.root_domain}") &&
        !strcontains(trimsuffix(var.company_host, ".${var.root_domain}"), ".")
      )
    )
    error_message = "company_host must be root_domain itself or exactly one label under it; the ACM cert covers only root_domain and *.root_domain. Set acm_certificate_arn to bring your own certificate instead."
  }
}

# Set alb_internal and alb_ingress_cidrs together: `internal` only removes the
# public addresses, the security group is what refuses a packet.
variable "transit_gateway_id" {
  description = "Transit gateway to attach this VPC to. It must already be shared with this account. Null creates no attachment. Not usable with existing_network: a VPC you supply is attached to your network by you."
  type        = string
  default     = null

  validation {
    condition     = var.transit_gateway_id == null || var.existing_network == null
    error_message = "transit_gateway_id cannot be combined with existing_network. The attachment, its route table association and its propagation all belong to whoever owns the VPC, and attaching a VPC that is already attached fails at apply. Leave it null and route to the deployment's subnets the way you route to the rest of that VPC."
  }
}

variable "transit_gateway_routes" {
  description = "CIDRs reached through the transit gateway, added to every private route table. The gateway owner must route back to this VPC's CIDR."
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.transit_gateway_routes) == 0 || var.transit_gateway_id != null
    error_message = "transit_gateway_routes needs transit_gateway_id set; a route to no gateway cannot be created."
  }
}

variable "alb_internal" {
  description = "Give the load balancer private addresses only. Cannot be changed after the first apply."
  type        = bool
  default     = false
}

variable "alb_ingress_cidrs" {
  description = "CIDRs allowed to reach the load balancer on 443 and 80. Editable at any time."
  type        = list(string)
  default     = ["0.0.0.0/0"]

  validation {
    condition     = length(var.alb_ingress_cidrs) > 0
    error_message = "alb_ingress_cidrs must list at least one CIDR; an empty list makes the dashboard unreachable by anything, including a port-forward."
  }
}

variable "hosted_zone_id" {
  description = "Route53 hosted zone for root_domain, in this account. Terraform creates the DNS record and the certificate. Set to null to own both yourself, and supply acm_certificate_arn."
  type        = string
  default     = null
}

variable "acm_certificate_arn" {
  description = "Your own certificate for company_host, in aws_region. Required when hosted_zone_id is null. You own its renewal."
  type        = string
  default     = null

  validation {
    condition     = var.acm_certificate_arn != null || var.hosted_zone_id != null
    error_message = "Set hosted_zone_id (so Terraform can issue and validate a certificate) or acm_certificate_arn (to supply your own). With neither, the HTTPS listener has no certificate and there is no way to obtain one."
  }

  validation {
    condition     = var.acm_certificate_arn == null || can(regex("^arn:aws[a-z-]*:acm:", var.acm_certificate_arn))
    error_message = "acm_certificate_arn must be an ACM certificate ARN. An IAM server certificate or a bare certificate ID will not attach to the listener."
  }
}

variable "extra_certificate_arns" {
  description = "Extra certificates on the HTTPS listener. Used during a hostname change to serve the old and new names at once."
  type        = list(string)
  default     = []
}

variable "alb_extra_host_headers" {
  description = "Extra hostnames the listener routes. Used with extra_certificate_arns during a hostname change."
  type        = list(string)
  default     = []
}

variable "ewake_aws_account_id" {
  description = "AWS account that owns the Ewake image repositories. Override only if Ewake tells you to."
  type        = string
  default     = "058264427976"

  validation {
    condition     = can(regex("^\\d{12}$", var.ewake_aws_account_id))
    error_message = "ewake_aws_account_id must be a 12-digit AWS account ID."
  }
}



variable "app_image_tag" {
  description = "Application version this deployment runs. Required. A moving tag such as \"stable\" is rejected, because only an apply from this repository migrates the database."
  type        = string
  nullable    = false

  # A moving channel would let an unrelated task replacement pick up a new image
  # with no migration having run.
  validation {
    condition     = !contains(["stable", "latest", "main"], var.app_image_tag)
    error_message = "app_image_tag must name a specific build (e.g. \"ewake-v0.153.0\"), not a channel. A channel tag moves under a running deployment and nothing here would migrate the database to match it."
  }

  validation {
    condition     = var.app_image_tag != "ewake-v0.273.5"
    error_message = "ewake-v0.273.5 has no sidecar images, so SSO sign-in would fail. Set app_image_tag to ewake-v1.1.0 in the same apply. See UPGRADING.md."
  }

  validation {
    condition     = trimspace(var.app_image_tag) != ""
    error_message = "app_image_tag must not be empty; an empty string is almost always an unexpanded variable."
  }

  # From 0.273.0 each release also pushes its tag to the three sidecar repositories, and
  # the sidecars pin app_image_tag. An older tag has no sidecar images to pull. (From
  # 0.270.0 the bootstrap Lambda fills the secrets; an older image starts with no database
  # password.) A tag that is not a release version, such as a build of your own, is not
  # checked. Terraform evaluates both sides of ||, so try() keeps regex() from failing on
  # such a tag.
  #
  # The number is the version as major * 1000000 + minor * 1000 + patch: 0.273.0 is 273000.
  validation {
    condition = !can(regex("^ewake-v\\d+\\.\\d+\\.\\d+$", var.app_image_tag)) || try(sum([
      for index, part in regex("^ewake-v(\\d+)\\.(\\d+)\\.(\\d+)$", var.app_image_tag) :
      tonumber(part) * pow(1000, 2 - index)
    ]) >= 273000, false)
    error_message = "This release needs app_image_tag ewake-v0.273.0 or later. From that version each release tags the sidecar images, which this deployment pins to app_image_tag. See UPGRADING.md."
  }

  # From 1.0.0 the dashboard serves the CloudWatch MCP sidecar config at
  # /api/v1/integrations/cloudwatch/mcp-config, which the sidecar now reads. An older
  # dashboard refuses the request, and the sidecar exits. Only a deployment with
  # features.cloudwatchMcpSidecar on runs the sidecar, so only that deployment is checked.
  # Same number format as above.
  validation {
    condition = !var.company.features.cloudwatchMcpSidecar || !can(regex("^ewake-v\\d+\\.\\d+\\.\\d+$", var.app_image_tag)) || try(sum([
      for index, part in regex("^ewake-v(\\d+)\\.(\\d+)\\.(\\d+)$", var.app_image_tag) :
      tonumber(part) * pow(1000, 2 - index)
    ]) >= 1000000, false)
    error_message = "With features.cloudwatchMcpSidecar on, this release needs app_image_tag ewake-v1.0.0 or later. From that version the dashboard serves the config route that the CloudWatch MCP sidecar reads. See UPGRADING.md."
  }
}

# Optional. Leave all three unset to connect GitHub with a personal access token instead.
# Set all three to have the deployment act as a GitHub App you own — see README → "GitHub".
# modules/company_stack/github_app.tf validates them and writes the secret the task reads.

variable "github_app_client_id" {
  description = "Client ID of a GitHub App you created in your own organisation. Optional; see README."
  type        = string
  default     = null
  nullable    = true
}

variable "github_app_slug" {
  description = "Slug of that App — the <slug> in github.com/apps/<slug>, read off the App's settings URL."
  type        = string
  default     = null
  nullable    = true
}

variable "github_app_private_key" {
  description = "PEM contents of a private key generated on that App's settings page. Terraform sends it to Secrets Manager and does not store it in the plan or in the state."
  type        = string
  default     = null
  sensitive   = true
  ephemeral   = true
  nullable    = true
}

variable "github_app_webhook_secret" {
  description = "Webhook secret of that App, the \"Webhook secret\" field on its settings page. Optional, and only with the three variables above. Not stored in the plan or in the state, like the private key."
  type        = string
  default     = null
  sensitive   = true
  ephemeral   = true
  nullable    = true
}

variable "github_app_secret_version" {
  description = "Raise it by one after you change any of the four github_app variables above. Terraform does not store the private key or the webhook secret, so it cannot see a change, and it writes the secret again only when this number changes."
  type        = number
  default     = 1
  nullable    = false
}

variable "azs" {
  description = "Availability zones to build subnets in, two or more, all in aws_region. Leave unset with existing_network: the zones are then whatever the supplied subnets are in, and nothing here is read."
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.azs) >= 2 || var.existing_network != null
    error_message = "At least two AZs are required for the ALB and RDS multi-AZ."
  }

  validation {
    # Anchored regex, not startswith — startswith("eu-west-3", "eu-west-3") is
    # true (bare region string with no zone letter), and startswith("us-east-11a", "us-east-1")
    # would be true too if AWS ever ships a us-east-11. The plan fails deep inside
    # subnet creation with an opaque API error either way, so gate at plan.
    condition     = alltrue([for az in var.azs : length(regexall("^${var.aws_region}[a-z]$", az)) > 0])
    error_message = "Every entry in azs must be an availability zone of aws_region (they are named <region><letter>, e.g. \"eu-west-3a\")."
  }
}

variable "vpc_cidr" {
  description = "CIDR for the VPC this deployment creates. Changing it later requires a rebuild, not an apply. Ignored with existing_network, where the addressing is yours."
  type        = string
  default     = "10.10.0.0/16"
}

# Supply a VPC instead of having one created. See network.tf for what the
# deployment then relies on and cannot check — egress, routing, free addresses.
variable "existing_network" {
  description = "Deploy into a VPC you already run, instead of creating one. vpc_id and at least two private subnets in different availability zones are required; public_subnet_ids only when alb_internal is false. private_route_table_ids is optional and used only by the S3 gateway endpoint and create_nat_gateway. create_nat_gateway adds internet egress for a VPC that has none — see egress.tf. Unset (the default) creates the whole network — see vpc.tf."
  type = object({
    vpc_id                  = string
    private_subnet_ids      = list(string)
    public_subnet_ids       = optional(list(string), [])
    private_route_table_ids = optional(list(string), [])

    # Egress for a VPC with no route to the internet — see egress.tf.
    create_nat_gateway  = optional(bool, false)
    public_subnet_cidrs = optional(list(string), [])
    internet_gateway_id = optional(string)
  })
  default  = null
  nullable = true

  validation {
    condition     = var.existing_network == null || length(try(var.existing_network.private_subnet_ids, [])) >= 2
    error_message = "existing_network.private_subnet_ids needs at least two subnets, in different availability zones: the load balancer and the database both require it. Whether they really are in different zones is checked against AWS at plan time."
  }

  validation {
    condition     = var.existing_network == null || var.alb_internal || length(try(var.existing_network.public_subnet_ids, [])) >= 2
    error_message = "alb_internal = false puts the load balancer in public subnets, so existing_network.public_subnet_ids must list at least two. Set alb_internal = true for a load balancer with private addresses only."
  }

  validation {
    condition     = !try(var.existing_network.create_nat_gateway, false) || length(try(var.existing_network.private_route_table_ids, [])) >= 1
    error_message = "existing_network.create_nat_gateway adds the default route to the NAT gateway in the private subnets' route tables, so existing_network.private_route_table_ids must list them."
  }

  validation {
    condition = !try(var.existing_network.create_nat_gateway, false) || (
      (length(try(var.existing_network.public_subnet_ids, [])) > 0) != (length(try(var.existing_network.public_subnet_cidrs, [])) > 0)
    )
    error_message = "existing_network.create_nat_gateway needs somewhere to put the NAT gateways: either public_subnet_ids, subnets you already route to an internet gateway, or public_subnet_cidrs, free ranges in the VPC to create them from. Exactly one of the two."
  }

  validation {
    condition = try(var.existing_network.create_nat_gateway, false) || (
      length(try(var.existing_network.public_subnet_cidrs, [])) == 0 && try(var.existing_network.internet_gateway_id, null) == null
    )
    error_message = "existing_network.public_subnet_cidrs and internet_gateway_id are only used with create_nat_gateway = true."
  }

  validation {
    condition     = try(var.existing_network.internet_gateway_id, null) == null || length(try(var.existing_network.public_subnet_cidrs, [])) > 0
    error_message = "existing_network.internet_gateway_id is only used for the public subnets created from public_subnet_cidrs. Subnets listed in public_subnet_ids are expected to route to an internet gateway already."
  }

  validation {
    condition     = alltrue([for c in try(var.existing_network.public_subnet_cidrs, []) : can(cidrhost(c, 0))])
    error_message = "Every entry in existing_network.public_subnet_cidrs must be a CIDR block, such as 10.20.8.0/28."
  }
}

variable "rds_subnet_group_name" {
  description = "Existing DB subnet group name to keep, for a deployment created before this repository generated the name. Leave unset otherwise. See UPGRADING.md."
  type        = string
  default     = null
}

variable "rds_instance_class" {
  description = "RDS instance class."
  type        = string
  default     = "db.t4g.small"
}

variable "rds_storage_gb" {
  description = "RDS allocated storage, in GB."
  type        = number
  default     = 50
}

variable "rds_multi_az" {
  description = "Run RDS across two availability zones."
  type        = bool
  default     = true
}

# The Neo4j AMI is arm64, so this must be a Graviton family (t4g.*, c7g.*, m7g.*).
# or larger if the first apply stalls on Neo4j.
variable "neo4j_instance_type" {
  description = "EC2 instance type for Neo4j. Must be a Graviton (arm64) type."
  type        = string
  default     = "t4g.small"
}

locals {
  common_tags = {
    Project    = "ewake"
    Tenant     = var.tenant_name
    ManagedBy  = "terraform"
    Deployment = "byoc"
  }

  # No coalesce onto a channel: app_image_tag is required and refuses a channel name,
  # so there is nothing to fall back to. It now pins the Lambda images too.
  app_image_tag = var.app_image_tag

  # The release as one number, major * 1000000 + minor * 1000 + patch, as in the checks of
  # app_image_tag. Null for a tag that is not a release, such as a build of your own.
  app_version = try(sum([
    for index, part in regex("^ewake-v(\\d+)\\.(\\d+)\\.(\\d+)$", var.app_image_tag) :
    tonumber(part) * pow(1000, 2 - index)
  ]), null)

  # Resolved once here and passed down, so the root output and the module cannot
  # disagree about which name this deployment answers on.
  company_host = coalesce(var.company_host, "${var.company.name}.${var.root_domain}")

  # The two halves of the edge are owned independently. A customer can hand us a
  # zone and no cert, a cert and no zone, both, or — the common case — just the
  # zone. Everything downstream reads these rather than re-deriving the test.
  manage_dns         = var.hosted_zone_id != null
  manage_certificate = var.acm_certificate_arn == null
  certificate_arn    = local.manage_certificate ? aws_acm_certificate_validation.this[0].certificate_arn : var.acm_certificate_arn

  # Every Ewake image lives in Ewake's account.
  ewake_ecr_registry = "${var.ewake_aws_account_id}.dkr.ecr.${var.aws_region}.amazonaws.com"
  ecr_repository_urls = {
    reactive                 = "${local.ewake_ecr_registry}/ewake-reactive"
    "cloudwatch-mcp"         = "${local.ewake_ecr_registry}/ewake-cloudwatch-mcp"
    "dex-sidecar"            = "${local.ewake_ecr_registry}/ewake-dex-sidecar"
    "log-clustering-sidecar" = "${local.ewake_ecr_registry}/ewake-log-clustering-sidecar"
  }

  # Container-image Lambdas company_stack consumes via var.lambda_image_uris.
  # Only reactive is left: the scheduled Lambdas are folded
  # into the single ewake-lambdas bundle below and deleted their per-Lambda
  # ECR repos, so pinning them here would resolve to tags CI no longer moves.
  # rds-bootstrap is NOT here: bootstrap_lambda.tf pins it to app_image_tag. The
  # sidecars are not Lambdas: company_stack pins them through sidecar_image_tag.
  lambda_names = toset([
    "reactive",
  ])
  lambda_image_uris = {
    for name in local.lambda_names : name => "${local.ewake_ecr_registry}/ewake-lambda-${name}:${local.app_image_tag}"
  }

  # The scheduled Lambdas all run from this one image, each picking its
  # handler via image_config. Pinned to app_image_tag for the same reason the
  # server is: a channel tag moves in ECR under a running deployment, and
  # nothing here would migrate the database to match it. Lambda resolves a tag
  # to a digest once, at deploy time, so a retag does not move a running
  # function — it moves at the *next* unrelated update, to whatever the channel
  # points at then, with no migration having run. Naming the version makes the
  # whole deployment advance as one act.
  lambda_bundle_image_uri = "${local.ewake_ecr_registry}/ewake-lambdas:${local.app_image_tag}"
}

variable "public_inbound_base_url" {
  description = "Public URL that Slack and Datadog use to reach this deployment, when the load balancer is private and you run your own entry point in front of it."
  type        = string
  default     = null

  validation {
    condition     = var.public_inbound_base_url == null || can(regex("^https://", var.public_inbound_base_url))
    error_message = "public_inbound_base_url must be an https:// URL; Slack and Datadog refuse to deliver to anything else."
  }
}

variable "public_inbound_gateway" {
  description = "Create an API Gateway in front of a private load balancer, routing only the paths third parties call."
  type        = bool
  default     = false
}

variable "reactive_lambda_memory_mb" {
  description = "Memory in MB for the reactive Lambda, which runs the investigations. The default is 10240, the AWS maximum: an investigation can fan out to sub-agents and its peak demand is not knowable in advance. Lower it only if your account's Lambda memory quota has not been raised above the 3008 MB a new account starts with — see README, \"Lambda memory quota\"."
  type        = number
  default     = 10240

  validation {
    condition     = var.reactive_lambda_memory_mb >= 2048 && var.reactive_lambda_memory_mb <= 10240
    error_message = "reactive_lambda_memory_mb must be between 2048 and 10240. Below 2048 the reactive Lambda has been seen to run out of memory mid-investigation."
  }
}

variable "scheduled_lambda_memory_mb" {
  description = "Memory in MB for the scheduled Lambda, which runs every background job: the knowledge graph every 15 minutes and the daily discovery of each connected source. 4096 by default: a large metrics or tracing estate has run discovery out of memory at 2048. Raise it if a discovery job reports Runtime.OutOfMemory; lower it only for the same Lambda quota reason as reactive_lambda_memory_mb."
  type        = number
  default     = 4096

  validation {
    condition     = var.scheduled_lambda_memory_mb >= 128 && var.scheduled_lambda_memory_mb <= 10240
    error_message = "scheduled_lambda_memory_mb must be between 128 and 10240, the range AWS Lambda accepts."
  }
}

variable "llm_models" {
  description = "The Bedrock model behind each of the application's three tiers, overriding the defaults the image ships with. simple runs the sub-agents that query each connected source, medium the fallback and the summaries, advanced the investigation itself. Each is a Bedrock model or inference profile id in this region, such as eu.anthropic.claude-opus-4-5-20251101-v1:0, and must be enabled for the account. Unset tiers keep the image's default. Needs app_image_tag ewake-v0.196.0 or later; an older image ignores it."
  type = object({
    simple   = optional(string)
    medium   = optional(string)
    advanced = optional(string)
  })
  default  = {}
  nullable = false

  validation {
    condition = alltrue([
      for id in [var.llm_models.simple, var.llm_models.medium, var.llm_models.advanced] :
      id == null || can(regex("^[a-z0-9][a-z0-9._-]*(:[0-9]+)?$", id))
    ])
    error_message = "Each llm_models entry must be a Bedrock model or inference profile id, such as eu.anthropic.claude-opus-4-5-20251101-v1:0."
  }
}

variable "telemetry_destinations" {
  description = "Where this deployment sends metrics about itself: a list of OTLP/HTTP endpoints. `metrics` lists the scopes that the destination gets: \"system\" (the health of the processes), \"usage\" (model calls, tools, runs and the outcome of the alerts), both, or none. The default names the Ewake endpoint with no scope, so nothing is sent until you add one. README, \"Telemetry\", lists each metric with its scope and the application version that it needs."
  type = list(object({
    name     = string
    endpoint = string
    metrics  = optional(list(string), [])
  }))
  default = [
    { name = "ewake", endpoint = "https://telemetry.ewake.ai", metrics = [] },
  ]
  nullable = false

  validation {
    condition     = alltrue([for destination in var.telemetry_destinations : alltrue([for scope in destination.metrics : contains(["system", "usage"], scope)])])
    error_message = "A scope of `metrics` is \"system\" or \"usage\"."
  }

  validation {
    condition     = length(distinct(var.telemetry_destinations[*].name)) == length(var.telemetry_destinations)
    error_message = "Two destinations have the same name. The name joins a destination to its headers."
  }

  validation {
    condition     = alltrue([for destination in var.telemetry_destinations : can(regex("^[a-z0-9_-]+$", destination.name))])
    error_message = "A name is lower case letters, digits, - or _. It is the key of the destination in the telemetry secret."
  }

  validation {
    condition     = alltrue([for destination in var.telemetry_destinations : can(regex("^https?://", destination.endpoint))])
    error_message = "An endpoint starts with http:// or https://."
  }
}

variable "container_insights" {
  description = "Send ECS Container Insights metrics for this cluster. Off by default: it is billed per metric series and nothing in this deployment reads it. Per-task CPU and memory stay available for free under the AWS/ECS namespace either way. Turn it on if you want the per-container breakdown in the ECS console."
  type        = bool
  default     = false
}

variable "vpc_interface_endpoints" {
  description = "Reach AWS APIs (SSM, Secrets Manager, ECR, CloudWatch Logs) over PrivateLink interface endpoints in this VPC. Unset means on when this deployment creates the VPC — the only path that works when egress through the NAT gateway is filtered — and off when existing_network supplies one, where they usually exist already and AWS refuses a second endpoint for the same service with private DNS. Setting true or false always wins. Each endpoint bills hourly per availability zone, so a deployment with unrestricted egress can set this to false and reach the same APIs over the NAT path instead; expect NAT data processing charges on image pulls in exchange."
  type        = bool
  default     = null
  nullable    = true
}

variable "create_dlm_default_role" {
  description = "Create AWSDataLifecycleManagerDefaultRole, the role the Neo4j snapshot policy runs as. The name is fixed and account-global, and AWS creates it itself the first time Data Lifecycle Manager is used, so an account that already has it must set this to false or the first apply fails with EntityAlreadyExists. The snapshot policy references the role by name either way."
  type        = bool
  default     = true
}

variable "rds_snapshot_identifier" {
  description = "Restore the database from this RDS snapshot instead of creating an empty one, at first apply. The way to keep data across a move RDS will not make in place, such as into a different VPC. Once set, leave it set: the attribute is create-only and removing it is ignored rather than planning a replacement. See UPGRADING.md."
  type        = string
  default     = null
}

# Use a database you already run, instead of having one created. See database.tf
# for what this deployment still does to it, and what it needs from you.
variable "existing_database" {
  description = "Deploy against an RDS Postgres instance you already run, in this account and region, instead of creating one. identifier is the instance id; master_secret_arn is a Secrets Manager secret holding {username, password} for its master user, which the bootstrap Lambda uses once to create this deployment's database and roles. security_group_id is the instance's own security group: give it and the ingress rules this deployment needs are added there, leave it out and you add them yourself. Unset (the default) creates the instance."
  type = object({
    identifier        = string
    master_secret_arn = string
    security_group_id = optional(string)
  })
  default  = null
  nullable = true

  validation {
    condition     = var.existing_database == null || can(regex("^arn:aws[a-z-]*:secretsmanager:", try(var.existing_database.master_secret_arn, "")))
    error_message = "existing_database.master_secret_arn must be a Secrets Manager secret ARN holding the instance's master username and password."
  }

  validation {
    condition     = var.existing_database == null || var.rds_snapshot_identifier == null
    error_message = "rds_snapshot_identifier restores an instance this deployment creates, and existing_database means it creates none. Restore your snapshot into your own instance instead, then point existing_database at it."
  }
}

variable "vpc_s3_gateway_endpoint" {
  description = "Create the S3 gateway endpoint. Unset means on when this deployment creates the VPC, and off when existing_network supplies one — a gateway endpoint is a route in a route table, most managed VPCs already have one, and a second fails the apply with RouteAlreadyExists. Setting true also requires existing_network.private_route_table_ids, since there is nowhere else to put the routes."
  type        = bool
  default     = null
  nullable    = true
}
