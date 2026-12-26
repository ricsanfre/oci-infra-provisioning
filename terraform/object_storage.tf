data "oci_objectstorage_namespace" "current" {
  compartment_id = oci_identity_compartment.tf-compartment.id
}

resource "oci_objectstorage_bucket" "backups" {
  compartment_id = oci_identity_compartment.tf-compartment.id
  namespace      = data.oci_objectstorage_namespace.current.namespace
  name           = var.backup_bucket_name
  access_type    = "NoPublicAccess"
  storage_tier   = "Standard"
  versioning     = "Disabled"
  freeform_tags  = merge(local.common_tags, var.additional_tags)

  lifecycle {
    prevent_destroy = true
  }
}

resource "oci_identity_group" "restic_backup" {
  compartment_id = var.tenancy_ocid
  name           = "restic-backup"
  description    = "Group for the OCI S3 compatibility user used by restic"
  freeform_tags  = merge(local.common_tags, var.additional_tags)
}

resource "oci_identity_user" "restic_backup" {
  compartment_id = var.tenancy_ocid
  name           = "restic-backup"
  description    = "IAM user for restic OCI S3 compatibility backups"
  freeform_tags  = merge(local.common_tags, var.additional_tags)
}

resource "oci_identity_user_group_membership" "restic_backup" {
  group_id = oci_identity_group.restic_backup.id
  user_id  = oci_identity_user.restic_backup.id
}

resource "oci_identity_policy" "restic_backup" {
  compartment_id = var.tenancy_ocid
  name           = "restic-backup-policy"
  description    = "Allow restic backup group to access only the backup bucket"
  freeform_tags  = merge(local.common_tags, var.additional_tags)
  statements = [
    "Allow group ${oci_identity_group.restic_backup.name} to inspect buckets in compartment id ${oci_identity_compartment.tf-compartment.id}",
    "Allow group ${oci_identity_group.restic_backup.name} to read buckets in compartment id ${oci_identity_compartment.tf-compartment.id} where target.bucket.name = '${oci_objectstorage_bucket.backups.name}'",
    "Allow group ${oci_identity_group.restic_backup.name} to manage objects in compartment id ${oci_identity_compartment.tf-compartment.id} where target.bucket.name = '${oci_objectstorage_bucket.backups.name}'"
  ]
}

resource "oci_identity_customer_secret_key" "restic_backup" {
  user_id      = oci_identity_user.restic_backup.id
  display_name = "restic-backup-key"
}

output "restic_s3_config" {
  description = "OCI S3 compatibility settings and credentials for restic backups"
  sensitive   = true
  value = {
    bucket_name       = oci_objectstorage_bucket.backups.name
    namespace         = data.oci_objectstorage_namespace.current.namespace
    region            = var.oci_region
    endpoint          = "https://${data.oci_objectstorage_namespace.current.namespace}.compat.objectstorage.${var.oci_region}.oraclecloud.com"
    access_key_id     = oci_identity_customer_secret_key.restic_backup.id
    secret_access_key = oci_identity_customer_secret_key.restic_backup.key
  }
}
