resource "oci_kms_vault" "openbao" {
  compartment_id = oci_identity_compartment.tf-compartment.id
  display_name   = "openbao-unseal-vault"
  vault_type     = "DEFAULT"
  freeform_tags  = merge(local.common_tags, var.additional_tags)

  lifecycle {
    prevent_destroy = true
  }
}

resource "oci_kms_key" "openbao" {
  compartment_id      = oci_identity_compartment.tf-compartment.id
  display_name        = "openbao-unseal-key"
  management_endpoint = oci_kms_vault.openbao.management_endpoint
  protection_mode     = "SOFTWARE"
  freeform_tags       = merge(local.common_tags, var.additional_tags)

  key_shape {
    algorithm = "AES"
    length    = 32
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "oci_identity_dynamic_group" "openbao_node" {
  compartment_id = var.tenancy_ocid
  name           = "openbao-unsealer-dg"
  description    = "Dynamic group for the OpenBao unsealer on oci-amd-2"
  matching_rule  = "instance.id = '${oci_core_instance.compute_instance["oci-amd-2"].id}'"
  freeform_tags  = merge(local.common_tags, var.additional_tags)
}

resource "oci_identity_policy" "openbao_kms" {
  compartment_id = var.tenancy_ocid
  name           = "openbao-unsealer-policy"
  description    = "Allow the OpenBao unsealer node to use the OpenBao KMS key"
  freeform_tags  = merge(local.common_tags, var.additional_tags)
  statements = [
    "Allow dynamic-group ${oci_identity_dynamic_group.openbao_node.name} to use keys in compartment id ${oci_identity_compartment.tf-compartment.id} where target.key.id = '${oci_kms_key.openbao.id}'"
  ]
}

output "openbao_kms_config" {
  description = "OCI KMS settings required by the OpenBao ocikms seal"
  value = {
    key_id              = oci_kms_key.openbao.id
    crypto_endpoint     = oci_kms_vault.openbao.crypto_endpoint
    management_endpoint = oci_kms_vault.openbao.management_endpoint
  }
}
