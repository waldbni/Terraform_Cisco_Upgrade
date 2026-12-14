locals {
  scripts = abspath("${path.module}/scripts")

  # PowerShell runs every script the same way.
  ps = [var.powershell, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File"]

  # Passed to the scripts as JSON. Credentials are NOT here: the scripts read
  # ISR_USERNAME / ISR_PASSWORD from the environment, so they never reach the state.
  params = {
    router_ip              = var.router_ip
    ssh_port               = var.ssh_port
    model                  = upper(var.model)
    current_build          = var.current_build
    target_build           = var.target_build
    firmware_path          = var.firmware_path
    firmware_md5           = lower(var.firmware_md5)
    backup_path            = var.backup_path
    snapshot_path          = var.snapshot_path
    copy_method            = var.copy_method
    http_port              = var.http_port
    workstation_ip         = var.workstation_ip
    reload_timeout_minutes = var.reload_timeout_minutes
    copy_timeout_minutes   = var.copy_timeout_minutes
  }
  params_json = jsonencode(local.params)
}

# ===========================================================================
# STEP 1 - terraform plan: precheck
#   health, privilege, model and build, firmware file against model and target
#   build, save running config if unsaved, config backup, system snapshot.
# ===========================================================================
data "external" "precheck" {
  count   = var.step == "upgrade" ? 1 : 0
  program = concat(local.ps, ["${local.scripts}/Invoke-IsrPrecheck.ps1"])
  query   = { params = local.params_json }
}

locals {
  precheck          = try(data.external.precheck[0].result, {})
  precheck_status   = lookup(local.precheck, "status", "NOT_RUN")
  already_on_target = local.precheck_status == "ALREADY_ON_TARGET"
  ready_to_upgrade  = local.precheck_status == "READY"
}

# Graceful stop: the router already runs the target build. The plan ends with
# this warning and "No changes", and apply does nothing.
check "router_already_on_target" {
  assert {
    condition     = !local.already_on_target
    error_message = "GRACEFUL STOP - ${lookup(local.precheck, "message", "")} Nothing to upgrade."
  }
}

# Hard stop: any failed precheck ends the plan with the reasons.
resource "terraform_data" "precheck_gate" {
  count = var.step == "upgrade" && !local.already_on_target ? 1 : 0
  input = local.precheck

  lifecycle {
    precondition {
      condition     = local.ready_to_upgrade
      error_message = "PRECHECK FAILED - ${lookup(local.precheck, "message", "precheck did not run")} Log: ${lookup(local.precheck, "log_file", "")}"
    }
  }
}

# ===========================================================================
# STEP 2 - terraform apply: upgrade
#   copy the image, verify MD5, save config, boot system <new> then <current>
#   as the backup, save, reload, wait, confirm the new build.
# ===========================================================================
resource "terraform_data" "upgrade_run" {
  count = local.ready_to_upgrade ? 1 : 0

  triggers_replace = {
    router       = var.router_ip
    target_build = var.target_build
    firmware_md5 = lookup(local.precheck, "firmware_md5", "")
  }

  provisioner "local-exec" {
    interpreter = local.ps
    command     = "${local.scripts}/Invoke-IsrUpgrade.ps1"
    environment = { ISR_PARAMS = local.params_json }
  }

  depends_on = [terraform_data.precheck_gate]
}

# ===========================================================================
# STEP 3 - terraform apply -var step=postcheck: compare with the pre snapshot
# ===========================================================================
data "external" "postcheck" {
  count   = var.step == "postcheck" ? 1 : 0
  program = concat(local.ps, ["${local.scripts}/Invoke-IsrPostcheck.ps1"])
  query   = { params = local.params_json }
}

resource "terraform_data" "postcheck_gate" {
  count = var.step == "postcheck" ? 1 : 0
  input = data.external.postcheck[0].result

  lifecycle {
    precondition {
      condition     = data.external.postcheck[0].result.status == "PASSED"
      error_message = "POSTCHECK FAILED - ${data.external.postcheck[0].result.message} Report: ${data.external.postcheck[0].result.report_file}"
    }
  }
}

# ===========================================================================
# ROLLBACK - terraform apply -var step=rollback
#   boot system <previous> first, <new> second, save, reload, wait, confirm.
# ===========================================================================
resource "terraform_data" "rollback_run" {
  count = var.step == "rollback" ? 1 : 0

  triggers_replace = {
    router        = var.router_ip
    current_build = var.current_build
  }

  provisioner "local-exec" {
    interpreter = local.ps
    command     = "${local.scripts}/Invoke-IsrRollback.ps1"
    environment = { ISR_PARAMS = local.params_json }
  }
}
