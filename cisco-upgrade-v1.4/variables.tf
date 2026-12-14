# ---------------------------------------------------------------------------
# Required: the values in terraform.tfvars.example
# ---------------------------------------------------------------------------
variable "router_ip" {
  description = "Management IP address of the ISR 4K router."
  type        = string

  validation {
    condition     = can(cidrhost("${var.router_ip}/32", 0))
    error_message = "router_ip must be an IPv4 address, for example 10.10.10.1."
  }
}

variable "model" {
  description = "Router model as \"show version\" reports it, without /K9 (ISR4221, ISR4321, ISR4331, ISR4351, ISR4431, ISR4451, ISR4461)."
  type        = string

  validation {
    condition     = contains(["ISR4221", "ISR4321", "ISR4331", "ISR4351", "ISR4431", "ISR4451", "ISR4461"], upper(var.model))
    error_message = "model must be one of ISR4221, ISR4321, ISR4331, ISR4351, ISR4431, ISR4451, ISR4461."
  }
}

variable "current_build" {
  description = "IOS-XE build the router runs today, for example 17.09.04a. The precheck stops if the router reports another one."
  type        = string

  validation {
    condition     = can(regex("^1[67]\\.[0-9]+\\.[0-9]+[a-z]?$", var.current_build))
    error_message = "current_build must look like 17.09.04a."
  }
}

variable "target_build" {
  description = "IOS-XE build to install, for example 17.12.04. Must appear in the firmware file name."
  type        = string

  validation {
    condition     = can(regex("^17\\.[0-9]+\\.[0-9]+[a-z]?$", var.target_build))
    error_message = "target_build must look like 17.12.04."
  }
}

variable "firmware_path" {
  description = "Full path of the .bin image on this workstation, for example C:/Firmware/isr4300-universalk9.17.12.04.SPA.bin."
  type        = string

  validation {
    condition     = can(regex("(?i)\\.bin$", var.firmware_path))
    error_message = "firmware_path must point to the .bin image file."
  }
}

variable "backup_path" {
  description = "Folder (local or UNC) for the running and startup config backups. Restricted access: it holds the full config."
  type        = string
}

variable "snapshot_path" {
  description = "Folder (local or UNC) for the system-info snapshots, logs and pre/post reports."
  type        = string
}

# ---------------------------------------------------------------------------
# Optional: defaults fit most runs
# ---------------------------------------------------------------------------
variable "step" {
  description = "upgrade (steps 1 and 2: plan, then apply) | postcheck (step 3) | rollback (boot the previous image again)."
  type        = string
  default     = "upgrade"

  validation {
    condition     = contains(["upgrade", "postcheck", "rollback"], var.step)
    error_message = "step must be upgrade, postcheck or rollback."
  }
}

variable "firmware_md5" {
  description = "Optional MD5 from Cisco Software Download. If set, the local file must match it."
  type        = string
  default     = ""

  validation {
    condition     = var.firmware_md5 == "" || can(regex("^[0-9a-fA-F]{32}$", var.firmware_md5))
    error_message = "firmware_md5 must be empty or a 32-character MD5."
  }
}

variable "copy_method" {
  description = "How the image reaches bootflash: auto (scp if the router has \"ip scp server enable\", else http), scp, or http (the router pulls it from this workstation; no router config change)."
  type        = string
  default     = "auto"

  validation {
    condition     = contains(["auto", "scp", "http"], var.copy_method)
    error_message = "copy_method must be auto, scp or http."
  }
}

variable "http_port" {
  description = "TCP port this workstation listens on during the HTTP copy. Allow it inbound from the router in Windows Firewall."
  type        = number
  default     = 8099
}

variable "workstation_ip" {
  description = "Address the router uses to reach this workstation. Empty = found automatically (set it when NAT is in between)."
  type        = string
  default     = ""
}

variable "ssh_port" {
  description = "SSH port of the router."
  type        = number
  default     = 22
}

variable "reload_timeout_minutes" {
  description = "How long to wait for the router to come back after the reload."
  type        = number
  default     = 30
}

variable "copy_timeout_minutes" {
  description = "How long the SCP copy of the image may take."
  type        = number
  default     = 90
}

variable "powershell" {
  description = "PowerShell executable: powershell (Windows PowerShell 5.1, on every Windows machine), pwsh (PowerShell 7), or a full path such as C:/Program Files/PowerShell/7/pwsh.exe."
  type        = string
  default     = "powershell"
}
