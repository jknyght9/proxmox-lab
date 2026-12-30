output "pbs_ips" {
  description = "Map of PBS hostname => IP"
  value       = { for k, v in var.vm_configs : k => v.ip }
}

output "pbs_vm_ids" {
  description = "Map of PBS hostname => VMID"
  value       = { for k, v in var.vm_configs : k => v.vm_id }
}

output "pbs_fqdns" {
  description = "Map of PBS hostname => FQDN"
  value       = { for k, v in var.vm_configs : k => "${v.name}.${var.dns_postfix}" }
}

output "datastore_name" {
  description = "PBS datastore name (used when registering the PVE storage)"
  value       = var.datastore_name
}
