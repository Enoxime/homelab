variable "cf_api_token" {
  type = string
  sensitive = true
}

variable "zone_id" {
  type = string
}

variable "account_id" {
  type = string
}

variable "domain" {
  type = string
}

variable "ipv4" {
  type = string
}

variable "ipv6" {
  type = string
}

variable "wg_mgmt_ipv6" {
  type = string
}
