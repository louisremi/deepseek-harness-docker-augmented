#!/usr/bin/env bash
# Declarative Pocket ID setup for dsh web: create the admin, the OIDC client,
# its secret and a one-time login link, through Pocket ID's REST API instead of
# its UI. README: "Optional: sign in with Pocket ID".
#
#   docker compose -f compose.yaml -f compose.pocket-id.yaml run --rm pocket-id-bootstrap
#
# Runs inside the augmented image (it has curl and jq), so there is no extra
# image to trust and no API key on the host or in the dsh container. Every step
# is idempotent: re-running reuses the admin, the client and the secret.
#
# It needs, from the environment (compose provides them):
#   DSH_AUTH_PUBLIC_URL      Pocket ID's public HTTPS origin (also APP_URL)
#   DSH_AUTH_OWNER           username of the owner account
#   DSH_OIDC_ALLOWED_EMAILS  the owner's e-mail (first entry is used)
#   DSH_OIDC_PUBLIC_URL      dsh's public HTTPS origin
#   WORKOS-style *_FILE paths are not used here; the two secrets are read from
#   /run/secrets: pocket_id_api_key (STATIC_API_KEY) and
#   dsh_oidc_client_secret (the secret we generate, not Pocket ID).
set -euo pipefail

app="${DSH_AUTH_PUBLIC_URL:?DSH_AUTH_PUBLIC_URL is not set}"
while [[ "${app}" == */ ]]; do app="${app%/}"; done
owner="${DSH_AUTH_OWNER:?DSH_AUTH_OWNER is not set}"
email_list="${DSH_OIDC_ALLOWED_EMAILS:?DSH_OIDC_ALLOWED_EMAILS is not set}"
dsh_url="${DSH_OIDC_PUBLIC_URL:?DSH_OIDC_PUBLIC_URL is not set}"
while [[ "${dsh_url}" == */ ]]; do dsh_url="${dsh_url%/}"; done
email="${email_list%%,*}"
email="${email#"${email%%[![:space:]]*}"}"
email="${email%"${email##*[![:space:]]}"}"
api_key_file="${POCKET_ID_API_KEY_FILE:-/run/secrets/pocket_id_api_key}"
secret_file="${DSH_OIDC_CLIENT_SECRET_FILE:-/run/secrets/dsh_oidc_client_secret}"
client_id="${DSH_OIDC_CLIENT_ID:-dsh}"
callback="${dsh_url%/}/auth/callback"
# Pocket ID lists a client under "My Apps" only when it has a launch URL.
launch_url="${dsh_url%/}/auth/login"

die() { echo "pocket-id-bootstrap: $*" >&2; exit 1; }
log() { printf '  %s\n' "$*"; }

[[ -r "${api_key_file}" ]] || die "${api_key_file} is not readable (is the secret mounted?)"
[[ -r "${secret_file}" ]] || die "${secret_file} is not readable (is the secret mounted?)"
api_key="$(tr -d '\r' < "${api_key_file}")"
client_secret="$(tr -d '\r' < "${secret_file}")"
[[ ${#api_key} -ge 16 ]] || die "the API key must be at least 16 characters"
[[ ${#client_secret} -ge 16 ]] || die "the client secret must be at least 16 characters"

# Escape a value for curl's double-quoted config-file syntax so the API key is
# passed via a file descriptor rather than command-line arguments (/proc/cmdline).
curl_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "${s}"
}

api() {
  local method="$1" path="$2" data="${3:-}"
  local cfg
  cfg="$(printf 'header = "X-API-KEY: %s"\n' "$(curl_escape "${api_key}")")"
  if [[ -n "${data}" ]]; then
    printf '%s' "${data}" | curl --fail-with-body --silent --show-error --max-time 20 \
      --request "${method}" --config <(printf '%s\n' "${cfg}") \
      --header 'content-type: application/json' --data-binary @- "${app}${path}"
  else
    curl --fail-with-body --silent --show-error --max-time 20 \
      --request "${method}" --config <(printf '%s\n' "${cfg}") "${app}${path}"
  fi
}

# Fetch a JSON resource, returning empty output on 404 (and failing on other errors).
api_get_optional() {
  local path="$1" cfg out code body
  cfg="$(printf 'header = "X-API-KEY: %s"\n' "$(curl_escape "${api_key}")")"
  out="$(curl --silent --show-error --max-time 20 \
    --config <(printf '%s\n' "${cfg}") \
    --write-out '\n%{http_code}' "${app}${path}")"
  code="${out##*$'\n'}"
  body="${out%$'\n'*}"
  case "${code}" in
    200) printf '%s' "${body}" ;;
    404) return 0 ;;
    *) echo "${body}" >&2; die "GET ${path} failed (HTTP ${code})" ;;
  esac
}

# Pocket ID may still be booting when the container starts.
for attempt in $(seq 1 60); do
  curl --silent --max-time 5 --output /dev/null "${app}/api/application-configuration" && break
  [[ ${attempt} == 60 ]] && die "${app} did not answer within 2 minutes"
  sleep 2
done

echo "Pocket ID at ${app}"

# --- the owner's account -----------------------------------------------------
owner_q="$(jq -rn --arg s "${owner}" '$s | @uri')"
users="$(api GET "/api/users?pagination%5Blimit%5D=100&search=${owner_q}")"
user_id="$(echo "${users}" | jq -r --arg u "${owner}" '.data[] | select(.username | ascii_downcase == ($u | ascii_downcase)) | .id' | head -n1)"
if [[ -z "${user_id}" ]]; then
  user_id="$(api POST /api/users "$(jq -nc --arg u "${owner}" --arg e "${email}" \
    '{username: $u, email: $e, emailVerified: true, isAdmin: true, displayName: $u}')" | jq -r .id)"
  log "created admin ${owner} <${email}> (e-mail already verified)"
elif [[ "$(echo "${users}" | jq -r --arg id "${user_id}" '.data[] | select(.id == $id) | .isAdmin')" != true ]]; then
  die "${owner} exists but is not an admin; fix that in Pocket ID first"
else
  log "admin ${owner} already exists"
fi

# --- the dsh OIDC client -----------------------------------------------------
client="$(api_get_optional "/api/oidc/clients/${client_id}")"
if [[ -z "${client}" ]]; then
  api POST /api/oidc/clients "$(jq -nc --arg id "${client_id}" --arg cb "${callback}" --arg launch "${launch_url}" \
    '{id: $id, name: "DeepSeek Harness", callbackURLs: [$cb], launchURL: $launch, isPublic: false, isGroupRestricted: false, pkceEnabled: false, skipConsent: false}')" >/dev/null
  log "created client ${client_id} (confidential, All Users, callback ${callback}, launch URL ${launch_url})"
else
  callbacks="$(echo "${client}" | jq -r '.callbackURLs[]?' | tr '\n' ' ')"
  if [[ " ${callbacks} " == *" ${callback} "* ]]; then
    log "client ${client_id} already exists with the right callback"
  else
    log "WARNING: client ${client_id} exists but its callbacks are '${callbacks% }'; add ${callback} in Pocket ID"
  fi
  # Clients created by earlier versions of this script have no launch URL, so
  # Pocket ID hides them from "My Apps". PUT replaces the whole client: send
  # back every field of OidcClientUpdateDto as Pocket ID returns it (secrets in
  # credentials are read-only and ignored), with only launchURL added.
  current_launch="$(echo "${client}" | jq -r '.launchURL // ""')"
  if [[ -z "${current_launch}" ]]; then
    api PUT "/api/oidc/clients/${client_id}" "$(echo "${client}" | jq -c --arg launch "${launch_url}" \
      '{name, description, callbackURLs, logoutCallbackURLs, backchannelLogoutURL, isPublic, pkceEnabled,
        requiresReauthentication, requiresPushedAuthorizationRequests, skipConsent, credentials,
        hasLogo, hasDarkLogo, isGroupRestricted, accessTokenDurationMinutes, refreshTokenDurationMinutes,
        launchURL: $launch}')" >/dev/null
    log "set the launch URL of client ${client_id} to ${launch_url} (shows it in My Apps)"
  elif [[ "${current_launch}" == "${launch_url}" ]]; then
    log "client ${client_id} already has the right launch URL"
  else
    log "WARNING: client ${client_id} has launch URL '${current_launch}'; set it to ${launch_url} in Pocket ID"
  fi
fi

# The secret is ours: Pocket ID only keeps a hash, and the list exposes the
# first four characters as a prefix, which is enough to tell our secret apart.
prefix="${client_secret:0:4}"
if api GET "/api/oidc/clients/${client_id}" \
  | jq -e --arg p "${prefix}" '[.credentials.secrets[]? | select(.isActive and .prefix == $p)] | length > 0' >/dev/null; then
  log "client secret already registered"
else
  api POST "/api/oidc/clients/${client_id}/secrets" "$(printf '%s' "${client_secret}" | jq -cRs '{secret: .}')" >/dev/null
  log "registered the client secret from $(basename "${secret_file}")"
fi

# --- one login link for the owner --------------------------------------------
# An explicit TTL above 15 minutes: Pocket ID defaults to 15 minutes and gives
# codes that short-lived only 6 characters, which its login page (/lc/<code>,
# "Login Code" field) refuses: it requires at least 12. One hour gets a
# 12-character code, like Pocket ID's own `one-time-access-token` command.
token="$(api POST "/api/users/${user_id}/one-time-access-token" '{"ttl": 3600}' | jq -r .token)"
[[ -n "${token}" && "${token}" != null ]] || die "Pocket ID did not return a login code"
cat <<EOF

Open this once, then click "Add Passkey" (it signs you in without a passkey):

  ${app%/}/lc/${token}

Then sign in to dsh at ${dsh_url%/}/auth/login with that passkey (bookmark it:
dsh's own page at / does not link to it), and the setup is done. The code is
single use and valid for one hour; re-run this script for a fresh one.
EOF
