resource "null_resource" "wait_for_profile" {
  depends_on = [aws_instance.SaaSTenancyNginx]

  triggers = {
    profile_bucket = local.profile_bucket
    instance_id    = aws_instance.SaaSTenancyNginx.id
  }

  provisioner "local-exec" {
    command = <<-SCRIPT
      set -e
      MAX_ATTEMPTS=10
      ATTEMPT=0
      while [ $$ATTEMPT -lt $$MAX_ATTEMPTS ]; do
        ATTEMPT=$$((ATTEMPT + 1))
        aws s3 cp 's3://${local.profile_bucket}/${local.profile_key}' '${path.module}/.profile.tmp' --region '${var.aws_region}' >/dev/null 2>&1 && \
          mv '${path.module}/.profile.tmp' '${path.module}/.profile.mobileconfig' && \
          echo "Profile retrieved on attempt $$ATTEMPT" && \
          exit 0
        echo "Attempt $$ATTEMPT of $$MAX_ATTEMPTS failed, waiting 20s..." >&2
        sleep 20
      done
      echo "ERROR: Failed to retrieve s3://${local.profile_bucket}/${local.profile_key} after $$MAX_ATTEMPTS attempts" >&2
      exit 1
    SCRIPT
  }
}

data "local_file" "profile" {
  filename   = "${path.module}/.profile.mobileconfig"
  depends_on = [null_resource.wait_for_profile]
}

resource "jamfpro_macos_configuration_profile_plist" "jamfpro_macos_configuration_profile_SaaSTenCert" {
  name                = "SaaS Tenancy Cert"
  description         = "An example mobile device configuration profile."
  level               = "System"                // "User", "Device"
  distribution_method = "Install Automatically" // "Make Available in Self Service", "Install Automatically"
  payloads            = data.local_file.profile.content
  payload_validate    = false

  user_removable = false

  scope {
    all_computers = true
  }

  lifecycle {
    precondition {
      condition     = length(data.local_file.profile.content) > 0
      error_message = "Profile content is empty; the S3 object may be empty"
    }

    # payload_validate is false, so check the structure here before the profile is scoped to all computers
    precondition {
      condition = (
        length(regexall("<string>com\\.apple\\.security\\.root</string>", data.local_file.profile.content)) == 1 &&
        length(regexall("<data>[A-Za-z0-9+/=]{100,}</data>", data.local_file.profile.content)) == 3
      )
      error_message = "Decoded profile must contain exactly one com.apple.security.root payload and three non-empty certificate <data> blocks (root, intermediate, leaf)"
    }
  }
}

output "profile_s3_uri" {
  description = "Private S3 object holding the mobileconfig profile (operator needs s3:GetObject on this to inspect the profile)"
  value       = "s3://${local.profile_bucket}/${local.profile_key}"
}
