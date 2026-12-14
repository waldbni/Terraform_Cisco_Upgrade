# ISR 4K IOS-XE upgrade with Terraform and PowerShell

This project upgrades one Cisco ISR 4000 router (4221, 4321, 4331, 4351, 4431, 4451, 4461) on IOS-XE. It works like the ADC project: Terraform drives the steps, and PowerShell scripts do the work over SSH. The image file comes from the workstation you run it on.

The upgrade sets `boot system bootflash:<new image>` first and the image running today second, as the backup. It then saves the config and reloads. The running config is saved first if it has unsaved changes, and backed up together with a system-info snapshot before anything changes.

## The three steps (after `terraform init` and `terraform validate`)

| Step | Command | What happens |
| --- | --- | --- |
| 1. Precheck | `terraform plan -out=isr-upgrade.tfplan` | Signs in and checks privilege 15, model, current build, firmware file against the model and target build (name and MD5), and health (CPU, platform resources, alarms, free bootflash space for the image + 10%, SCP). It saves the running config if unsaved, backs up the running and startup config, and saves the system snapshot. **If the router already runs the target build, it stops gracefully** with a clear warning and "No changes". |
| 2. Upgrade | `terraform apply isr-upgrade.tfplan` | If the image is already on bootflash with the right MD5, skips the copy; otherwise copies it (deleting a wrong file first) and checks the MD5 on the router against the local file. Then it saves and backs up the config, sets the new image first and the current image second, sets `config-register 0x2102`, saves, reloads, waits, and confirms the new build. |
| 3. Postcheck | `terraform apply -var "step=postcheck"` | Takes the post snapshot and backup, then compares with the pre snapshot: build, boot order, alarms, CPU, interfaces, OSPF, BGP, EIGRP, crypto, CDP, routes and HSRP. It writes a report. |

Rollback, if you need it: `terraform apply -var "step=rollback"` puts the previous image first again, saves, reloads and confirms the previous build.

## Layout

| Path | What it is |
| --- | --- |
| `versions.tf` | Terraform 1.5 or later, `hashicorp/external` provider |
| `variables.tf` | The inputs, with checks on their format |
| `main.tf` | Step 1 data source + graceful stop + gate, step 2 upgrade, step 3 postcheck, rollback |
| `outputs.tf` | Precheck and postcheck results, the next step |
| `terraform.tfvars.example` | The seven values to fill in |
| `scripts/IsrUpgrade.psm1` | Shared PowerShell functions: SSH, commands, config, backup, snapshot, copy, reload |
| `scripts/Invoke-IsrPrecheck.ps1` | Step 1 |
| `scripts/Invoke-IsrUpgrade.ps1` | Step 2 |
| `scripts/Invoke-IsrPostcheck.ps1` | Step 3 |
| `scripts/Invoke-IsrRollback.ps1` | Rollback |
| `scripts/Set-IsrCredential.ps1` | Asks for the router login once per PowerShell window |
| `scripts/askpass.cmd` | Hands the password from the environment to the Windows `ssh.exe` / `scp.exe` |
| `portscape/isr4k-iosxe-upgrade.job.yaml` | The PortScape jobs |

## Before the first run

On the workstation:

1. Terraform 1.5 or later on the PATH (`terraform -version`).
2. PowerShell. The default is Windows PowerShell 5.1 (`powershell`), which every Windows machine has. To use PowerShell 7 instead, install it and set `powershell = "pwsh"` in the tfvars (or the full path, for example `C:/Program Files/PowerShell/7/pwsh.exe`).
3. Nothing to install for SSH: the scripts use the OpenSSH client built into Windows (`C:\Windows\System32\OpenSSH\ssh.exe` and `scp.exe`). Check it with `Get-Command ssh, scp`. If it is missing, turn on **Settings > Apps > Optional features > OpenSSH Client**. The password reaches `ssh`/`scp` through `scripts\askpass.cmd`, which reads it from the environment.
4. The image file from Cisco Software Download, for example `C:/Firmware/isr4300-universalk9.17.12.04.SPA.bin`. Note its MD5 from the download page if you want it checked (`firmware_md5`).
5. Backup and snapshot folders, local or UNC. The backup folder holds the full config, so keep it on a restricted share.

On the router:

1. SSH reachable from the workstation, with a login that lands at privilege 15 (prompt `#`, no enable).
2. **No router config change is needed to copy the image.** With `copy_method = "auto"` (the default), the script uses SCP if the router already has `ip scp server enable`. If not, the router pulls the image from this workstation with `copy http://<workstation>:8099/<image> bootflash:`, an exec command. During the copy, the script serves that one file to the router's IP only, then stops. The workstation needs one thing: **Windows Firewall must allow inbound TCP 8099 from the router**. As admin, once: `New-NetFirewallRule -DisplayName "ISR upgrade HTTP" -Direction Inbound -Protocol TCP -LocalPort 8099 -RemoteAddress <router IP or subnet> -Action Allow`. The precheck tests this with a 3-byte download to `null:` and stops with a clear message if it fails. The router must reach the workstation in its global routing table; if it only reaches it through a management VRF, use SCP or copy the image by hand.
3. Enough free space on `bootflash:` for the new image, with the current image kept. The precheck tells you if there isn't.

## Fill in the variables

```
Copy-Item terraform.tfvars.example terraform.tfvars
notepad terraform.tfvars
```

```hcl
router_ip     = "10.10.10.1"
model         = "ISR4331"
current_build = "17.09.04a"
target_build  = "17.12.04"
firmware_path = "C:/Firmware/isr4300-universalk9.17.12.04.SPA.bin"
backup_path   = "C:/ISR-Upgrade/backups"
snapshot_path = "C:/ISR-Upgrade/snapshots"
```

Use forward slashes in Windows paths. `model` decides which image family is accepted: ISR4221 needs `isr4200`, ISR4321/4331/4351 need `isr4300`, ISR4431/4451 need `isr4400`, ISR4461 needs `isr4400v2`. The build in the file name must equal `target_build`.

## Run it from a PowerShell terminal

```powershell
cd C:\ISR-Upgrade\isr4k-iosxe-upgrade

# 0. Login for this window, then init and validate
. .\scripts\Set-IsrCredential.ps1
terraform init
terraform validate
terraform workspace select -or-create 10-10-10-1     # one workspace per router

# 1. Precheck
terraform plan -out=isr-upgrade.tfplan
#    READY             -> "Plan: 2 to add". Read the precheck output, then go on.
#    ALREADY_ON_TARGET -> Warning "GRACEFUL STOP - ... already runs ..." and "No changes". Stop here.
#    FAILED            -> Error "PRECHECK FAILED - [reason] [reason]". Fix and run step 1 again.

# 2. Upgrade (the router reloads; allow up to about an hour on a slow link)
terraform apply isr-upgrade.tfplan

# 3. Postcheck
terraform apply -var "step=postcheck"
#    The plan also removes the step 2 record from the Terraform state. That is only
#    Terraform's own record of the run: nothing on the router changes.

# Done: clear the login from this window
Remove-Item Env:ISR_PASSWORD, Env:ISR_USERNAME
```

If you need to roll back:

```powershell
terraform apply -var "step=rollback"
```

What step 1 and step 3 write:

| Folder | File | Contents |
| --- | --- | --- |
| `backup_path` | `<host>_<ip>_<time>_pre-upgrade-running-config.cfg` and `...-startup-config.cfg` | Full config before the upgrade (step 2 adds `pre-boot-change`, step 3 adds `post-upgrade`) |
| `snapshot_path` | `<host>_<ip>_<time>_pre-snapshot.txt` | show version, inventory, platform, resources, environment, alarms, CPU, memory, bootvar, dir bootflash:, licence, interfaces, routes, OSPF, BGP, EIGRP, HSRP, crypto, CDP, logging, running config |
| `snapshot_path` | `<ip>_pre-facts.json`, `<ip>_post-facts.json` | The numbers the postcheck compares |
| `snapshot_path` | `<ip>_boot-plan.json` | Old and new image, used by the postcheck and the rollback |
| `snapshot_path` | `<host>_<ip>_<time>_postcheck-report.txt` | Every check, before and after, PASS or FAIL |
| `snapshot_path` | `<ip>_<time>_<step>.log` | The log of each run |

## Run it from PortScape

The job file `portscape/isr4k-iosxe-upgrade.job.yaml` sets this up. The order:

1. Put the project in the PortScape working folder (for example `C:/PortScape/projects/isr4k-iosxe-upgrade`), with one tfvars file per router under `routers/`.
2. Configure the runner as `powershell` (or `pwsh` if PowerShell 7 is installed there, with `powershell = "pwsh"` in the tfvars), with `ISR_USERNAME` and `ISR_PASSWORD` filled from the engineer's own login.
3. **Init job:** `terraform init -input=false` then `terraform validate`.
4. **Precheck job (step 1):** `terraform plan -input=false -var-file=routers/<router>.tfvars -out=isr-upgrade.tfplan -detailed-exitcode`. Exit code `0` = graceful stop (already on target), `2` = ready, `1` = precheck failed. The approver reviews this plan and its precheck output.
5. **Approval** in PortScape, by someone other than the engineer.
6. **Upgrade job (step 2), in the change window:** `terraform apply -input=false isr-upgrade.tfplan`. Give it a timeout of at least 150 minutes.
7. **Postcheck job (step 3):** `terraform apply -input=false -auto-approve -var-file=routers/<router>.tfvars -var step=postcheck`.
8. **Rollback job (manual):** `terraform apply -input=false -auto-approve -var-file=routers/<router>.tfvars -var step=rollback`.
9. Keep the backup and snapshot folders with the change record.

## When something stops

| Message | Meaning |
| --- | --- |
| `exec: "pwsh": executable file not found in %PATH%` | The tfvars ask for PowerShell 7, which is not installed. Remove the `powershell = "pwsh"` line (the default is `powershell`), or install PowerShell 7. |
| `ssh.exe not found` | Turn on the Windows OpenSSH Client (Optional features). |
| `SSH session closed. ... Permission denied` | Wrong username or password in `ISR_USERNAME` / `ISR_PASSWORD`. |
| `SSH session closed. ... Host key verification failed` | The router's SSH key changed. Remove its line from `%USERPROFILE%\.ssh\known_hosts` of the account that runs Terraform, after checking why it changed. |
| `GRACEFUL STOP - ... already runs IOS-XE ...` | Nothing to do. Nothing was saved or changed. |
| `PRECHECK FAILED - [Router runs X, but current_build is Y]` | The tfvars do not match the router. |
| `PRECHECK FAILED - [Image '...' is for isr4400, but a ISR4331 needs a isr4300 image]` | Wrong image for this model. |
| `PRECHECK FAILED - [Image '...' is build X, but target_build is Y]` | The file and `target_build` disagree. |
| `Signed in at user level` | The account does not land at privilege 15. |
| `MD5 on the router ... differs from the local file` | The copy is damaged. Delete it on the router and run step 2 again. |
| `The router came back on <old build>: the new image did not boot` | The backup boot entry worked. Check the console log before trying again. |
| `Router not back after 30 minutes` | Go to the console. It may be in ROMMON: `boot bootflash:<old image>`. |

## Notes

- This is a **bundle-mode** upgrade (`boot system` with a .bin), as requested. Cisco recommends install mode for IOS-XE 17. Bundle mode still works on the ISR 4000, but plan to move to install mode later. If the router runs in install mode today (`packages.conf`), the backup boot entry is `bootflash:packages.conf`. Keep those packages on bootflash.
- Keep the previous image on bootflash. It is the backup boot entry and the rollback.
- Credentials are read from the environment by the scripts only. They are not in the tfvars, the plan file or the Terraform state.
- SSH host keys are accepted on the first connect and checked after that (`StrictHostKeyChecking=accept-new`, stored in `known_hosts` of the account that runs Terraform). If your policy needs pinned host keys, add them to that file first.
- Test the whole run, rollback included, on a lab router before production. Compare the patterns in `Get-IsrFacts` against real outputs from your release.
