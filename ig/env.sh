#!/bin/sh
# PingGateway environment variables
#
# This file is templated at install time by ig/ig8.sh (replace_placeholders).
# Values wrapped in {{...}} are substituted from platformconfig.env.

# Agent password for IG SSO filter (used by SystemAndEnvSecretStore)
# The password must be base64-encoded
export AGENT_SECRET_ID='cGFzc3dvcmQ='

# PAZ Sideband API shared secret (used by the native PingAuthorizeFilter in
# route 09-pgsampleapp.json). Must be base64-encoded for SystemAndEnvSecretStore.
# The plaintext value is PAZ_SIDEBAND_SECRET in platformconfig.env and is also
# registered in PingAuthorize as the sideband shared secret named 'pg-sideband'
# (created by paz/paz.sh configure_sideband_api).
export PAZ_SIDEBAND_SECRET_ID='{{PAZ_SIDEBAND_SECRET_B64}}'
