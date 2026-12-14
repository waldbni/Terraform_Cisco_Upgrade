output "precheck" {
  description = "Step 1 result: status (READY, ALREADY_ON_TARGET, FAILED), message, files written."
  value       = var.step == "upgrade" ? local.precheck : null
}

output "next_step" {
  value = (
    var.step == "upgrade" && local.already_on_target ? "Nothing to do: the router already runs ${var.target_build}." :
    var.step == "upgrade" && local.ready_to_upgrade ? "Precheck passed. Step 2: terraform apply (the router reloads)." :
    var.step == "upgrade" ? "Precheck failed: fix the reasons above and run terraform plan again." :
    var.step == "postcheck" ? "Postcheck done: see postcheck.report_file." :
    "Rollback requested: the router boots ${var.current_build} again."
  )
}

output "postcheck" {
  description = "Step 3 result: status (PASSED, FAILED), message, report file."
  value       = try(data.external.postcheck[0].result, null)
}
