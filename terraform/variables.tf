variable "cloudflare_zone_id" {
  description = "Cloudflare zone ID of holderhub.net. The workflows set it from the repository variable CLOUDFLARE_ZONE_ID."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{32}$", var.cloudflare_zone_id))
    error_message = "cloudflare_zone_id must be the 32-character zone ID from the zone's Overview page in Cloudflare."
  }
}
