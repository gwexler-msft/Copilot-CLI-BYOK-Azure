variable "name_prefix" { type = string }
variable "location" { type = string }
variable "resource_group_name" { type = string }
variable "notifications" {
  type      = any
  sensitive = true
}
variable "tags" { type = map(string) }
