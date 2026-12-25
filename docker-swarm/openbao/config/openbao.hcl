ui = false

# OpenBao 2.7 removed the file storage backend. Use integrated raft storage
# (single node) on the image's writable /openbao/file data volume.
storage "raft" {
  path    = "/openbao/file"
  node_id = "openbao-unsealer-1"
}

listener "tcp" {
  address         = "0.0.0.0:8200"
  cluster_address = "0.0.0.0:8201"
  tls_disable     = true

  # Keep legacy unauthenticated operator endpoints disabled.
  disable_unauthed_generate_root_endpoints = true
  disable_unauthed_rekey_endpoints         = true
}

# Public HTTPS endpoint served by Traefik.
api_addr     = "https://bao-transit.ricsanfre.com"
cluster_addr = "http://127.0.0.1:8201"

# Created at container startup in the writable image layer; the plugin is
# re-downloaded on restart if the container is replaced.
plugin_directory     = "/openbao/plugins"
plugin_auto_download = true

plugin "kms" "ocikms" {
  image = "ghcr.io/openbao/openbao-plugin-kms-oci:v0.1.1@sha256:dd666ab68d9ce404e0405a7c4456adb96599c7e53aeb653a089eff6fc535ce67"
}

seal "ocikms" {
  key_id              = "<key_id from tofu output>"
  crypto_endpoint     = "<crypto_endpoint from tofu output>"
  management_endpoint = "<management_endpoint from tofu output>"
  auth_type_api_key   = "false"
}

# Audit devices are managed declaratively in OpenBao 2.7. Two devices are
# configured so requests can still be served if one fails non-blockingly.
audit "file" "file" {
  options {
    file_path = "/openbao/logs/audit.log"
    mode      = "0600"
  }
}

audit "file" "stdout" {
  options {
    file_path = "stdout"
  }
}
