# The one-time steps of an upgrade. Each step is a list of npm scripts of the application image
# that convert the data of an earlier application version. Each is safe to run on a deployment
# that has nothing to convert, such as a new install.
#
# A step runs once for each deployment, in the first apply that has it, after the dashboard
# starts (modules/company_stack/one_time_steps.tf). The Terraform state records that it ran.
# The scripts of one step run in order. The steps run at the same time, so a step must not
# need the result of another step.
#
# To add a step, add an entry. To run a step again in a later version of this repository, for
# example after a fix of its script, give it a new name: the name is the record. To remove a
# step, remove its entry: Terraform then removes its task definition and forgets the record.
#
#   old-flows       Moves the alert agents, routines and incident flows of a version before
#                   ewake-v1.0.0 into the On-call setup, and replaces the routine schedules.
#   feedback-votes  Writes each old thumb click as a vote.
locals {
  one_time_steps = {
    old-flows      = ["convert:old-flows", "replace:workflow-schedules"]
    feedback-votes = ["backfill:feedback-votes"]
  }

  # The steps of this apply. The scripts are in the image from ewake-v1.0.0 on. A tag that is
  # not a release, such as a build of your own, gets every step, and a script that its image
  # does not hold is skipped.
  one_time_steps_due = {
    for step, scripts in local.one_time_steps : step => scripts
    if(local.app_version == null ? true : local.app_version >= 1000000) && !contains(var.one_time_steps_done, step)
  }
}

variable "one_time_steps_done" {
  description = "One-time steps that this deployment must not run, because someone ran their scripts by hand already. For example [\"old-flows\"] when you converted the old flows in the dashboard container and then changed the On-call setup: a second conversion would add the old triggers again. See one_time_steps.tf for the names."
  type        = list(string)
  default     = []
  nullable    = false

  validation {
    condition     = alltrue([for step in var.one_time_steps_done : contains(keys(local.one_time_steps), step)])
    error_message = "one_time_steps_done takes names of one_time_steps.tf: ${join(", ", keys(local.one_time_steps))}."
  }
}
