#!/usr/bin/env bash
# =============================================================================
# HomeLab Stack -- Authentik SSO Setup Script
# Creates OIDC providers and groups for all integrated services.
# Requires: curl, jq
# Usage:   ./scripts/setup-authentik.sh [--dry-run] [--skip-bootstrap]
# =============================================================================
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ROOT_DIR=$(dirname "$SCRIPT_DIR")
STACK_DIR="$ROOT_DIR/stacks/sso"

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
DRY_RUN=false
SKIP_BOOTSTRAP=false
for arg in "$@"; do
  case "$arg" in
    --dry-run)      DRY_RUN=true ;;
    --skip-bootstrap) SKIP_BOOTSTRAP=true ;;
    -h|--help)
      echo "Usage: $0 [--dry-run] [--skip-bootstrap]"
      echo "  --dry-run       Print API payloads without making changes"
      echo "  --skip-bootstrap Skip waiting for bootstrapping to complete"
      exit 0
      ;;
  esac
done

# ---------------------------------------------------------------------------
# Environment
# ---------------------------------------------------------------------------
if [ -f "$ROOT_DIR/.env" ]; then
  set -a; source "$ROOT_DIR/.env"; set +a
fi

AUTHENTIK_URL="https://${AUTHENTIK_DOMAIN:-auth.${DOMAIN}}"
API_URL="$AUTHENTIK_URL/api/v3"
TOKEN="${AUTHENTIK_BOOTSTRAP_TOKEN:-}"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'
log_info()  { echo -e "${GREEN}[INFO]${RESET} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${RESET} $*"; }
log_error() { echo -e "${RED}[ERROR]${RESET} $*" >&2; }
log_step()  { echo; echo -e "${BOLD}${CYAN}==> $*${RESET}"; }
log_dry()   { echo -e "${YELLOW}[DRY]${RESET} $*"; }

[ -z "$TOKEN" ] && { log_error "AUTHENTIK_BOOTSTRAP_TOKEN is not set in .env"; exit 1; }

AUTH_HEADER="Authorization: Bearer $TOKEN"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
req_get() {
  curl -sf "$API_URL/$1" -H "$AUTH_HEADER" "$2"
}

req_post() {
  if $DRY_RUN; then
    log_dry "POST $API_URL/$1  body=$2"
    echo "{}"
  else
    curl -sf -X POST "$API_URL/$1" \
      -H "$AUTH_HEADER" \
      -H "Content-Type: application/json" \
      -d "$2"
  fi
}

get_pk() {
  echo "$1" | jq -r '.pk // .results[0].pk // empty'
}

# ---------------------------------------------------------------------------
# Wait for Authentik to be ready
# ---------------------------------------------------------------------------
log_step "Waiting for Authentik API..."
for i in $(seq 1 30); do
  if curl -sf "$AUTHENTIK_URL/-/health/ready/" -o /dev/null 2>/dev/null; then
    log_info "Authentik is ready"
    break
  fi
  if [ "$i" -eq 30 ]; then
    log_error "Authentik did not become ready in 150s"
    exit 1
  fi
  echo -n "."
  sleep 5
done

# ---------------------------------------------------------------------------
# Bootstrap admin user (if not done already)
# ---------------------------------------------------------------------------
if ! $SKIP_BOOTSTRAP; then
  log_step "Ensuring bootstrap admin exists..."
  BOOTSTRAP_RESPONSE=$(curl -sf -X POST \
    "$AUTHENTIK_URL/api/v3/setup/" \
    -H "Content-Type: application/json" \
    -d "$(jq -n \
      --arg email "${AUTHENTIK_BOOTSTRAP_EMAIL:-admin@${DOMAIN}}" \
      --arg password "${AUTHENTIK_BOOTSTRAP_PASSWORD:-}" \
      --arg token "$TOKEN" \
      '{username: "admin", email: $email, password: $password, token: $token}')" \
    2>/dev/null) || true
fi

# ---------------------------------------------------------------------------
# Get required PKs
# ---------------------------------------------------------------------------
log_step "Fetching required entity PKs..."

AUTHORIZE_FLOW=$(req_get "flows/instances/?designation=authorize&ordering=slug")
FLOW_PK=$(echo "$AUTHORIZE_FLOW" | jq -r '.results[0].pk')
[ -z "$FLOW_PK" ] && { log_error "Could not find authorization flow"; exit 1; }
log_info "Authorization flow PK: $FLOW_PK"

SIGNING_KEY=$(req_get "crypto/certificatekeypairs/?has_key=true&ordering=name")
SIGNING_KEY_PK=$(echo "$SIGNING_KEY" | jq -r '.results[0].pk')
[ -z "$SIGNING_KEY_PK" ] && { log_error "Could not find signing key"; exit 1; }
log_info "Signing key PK: $SIGNING_KEY_PK"

# ---------------------------------------------------------------------------
# Create groups
# ---------------------------------------------------------------------------
log_step "Creating user groups..."

create_group() {
  local name="$1"; local slug="$2"; local attr="$3"
  local existing=$(req_get "core/groups/?slug=$slug")
  local count=$(echo "$existing" | jq -r '.count')
  if [ "$count" -gt 0 ] 2>/dev/null; then
    log_info "  Group '$name' already exists, skipping"
  else
    req_post "core/groups/" "$(jq -n \
      --arg name "$name" \
      --arg slug "$slug" \
      --argjson attr "$attr" \
      '{name: $name, slug: $slug, attributes: {source: ["embedded"]}, is_superuser: $attr}')" \
      | jq -r '.pk // empty' | xargs -I{} log_info "  Group '$name' created (pk={})"
  fi
}

create_group "Administrators" "admins" "true"
create_group "Regular Users"  "users"  "false"

# ---------------------------------------------------------------------------
# Create OIDC provider
# ---------------------------------------------------------------------------
create_oidc_provider() {
  local name="$1"; local redirect_uri="$2"
  local client_id_var="$3"; local client_secret_var="$4"

  log_step "Creating OIDC provider: $name"

  local slug
  slug=$(echo "$name" | tr '[:upper:]' '[:lower:]')

  # Create provider
  local provider_response
  provider_response=$(req_post "providers/oauth2/" "$(jq -n \
    --arg name "${name} Provider" \
    --arg flow  "$FLOW_PK" \
    --arg uri   "$redirect_uri" \
    --arg key   "$SIGNING_KEY_PK" \
    '{
      name: $name,
      authorization_flow: $flow,
      client_type: "confidential",
      redirect_uris: $uri,
      sub_mode: "hashed_user_id",
      include_claims_in_id_token: true,
      signing_key: $key
    }")")

  local provider_pk client_id client_secret
  provider_pk=$(echo "$provider_response" | get_pk)
  client_id=$(echo "$provider_response" | jq -r '.client_id // empty')
  client_secret=$(echo "$provider_response" | jq -r '.client_secret // empty')

  [ -z "$provider_pk" ] && { log_error "  Failed to create provider for $name"; return 1; }

  log_info "  Provider PK:  $provider_pk"
  log_info "  Client ID:    $client_id"

  # Write credentials to .env (only in real run)
  if ! $DRY_RUN; then
    sed -i "s|^${client_id_var}=.*|${client_id_var}=${client_id}|" "$ROOT_DIR/.env" 2>/dev/null || true
    sed -i "s|^${client_secret_var}=.*|${client_secret_var}=${client_secret}|" "$ROOT_DIR/.env" 2>/dev/null || true
  fi

  # Create application
  req_post "core/applications/" "$(jq -n \
    --arg name "$name" \
    --arg slug "$slug" \
    --argjson pk "$provider_pk" \
    '{name: $name, slug: $slug, provider: $pk}')" \
    | jq -r '.pk // empty' | xargs -I{} log_info "  Application created (pk={})"
}

# ---------------------------------------------------------------------------
# Service providers
# ---------------------------------------------------------------------------
log_step "Creating OIDC providers for all services..."

create_oidc_provider \
  "Grafana" \
  "https://grafana.${DOMAIN}/login/generic_oauth" \
  "GRAFANA_OAUTH_CLIENT_ID" \
  "GRAFANA_OAUTH_CLIENT_SECRET"

create_oidc_provider \
  "Gitea" \
  "https://git.${DOMAIN}/user/oauth2/Authentik/callback" \
  "GITEA_OAUTH_CLIENT_ID" \
  "GITEA_OAUTH_CLIENT_SECRET"

create_oidc_provider \
  "Outline" \
  "https://outline.${DOMAIN}/auth/oidc.callback" \
  "OUTLINE_OAUTH_CLIENT_ID" \
  "OUTLINE_OAUTH_CLIENT_SECRET"

create_oidc_provider \
  "Portainer" \
  "https://portainer.${DOMAIN}/api/oauth/authorized" \
  "PORTAINER_OAUTH_CLIENT_ID" \
  "PORTAINER_OAUTH_CLIENT_SECRET"

create_oidc_provider \
  "Nextcloud" \
  "https://cloud.${DOMAIN}/apps/oauth2/api/v1/token" \
  "NEXTCLOUD_OAUTH_CLIENT_ID" \
  "NEXTCLOUD_OAUTH_CLIENT_SECRET"

create_oidc_provider \
  "Open WebUI" \
  "https://ai.${DOMAIN}/auth/callback" \
  "OWEBUI_OAUTH_CLIENT_ID" \
  "OWEBUI_OAUTH_CLIENT_SECRET"

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------
echo
log_step "SSO setup complete!"
echo
echo "  Authentik admin UI: $AUTHENTIK_URL/if/admin/"
echo "  OAuth2 issuer URL:  $AUTHENTIK_URL/application/o/"
echo
echo "  Add the following to each service's .env file:"
echo "  (credentials written to $ROOT_DIR/.env automatically)"
echo
echo "  # --- Grafana (monitoring) ---"
echo "  GF_AUTH_GENERIC_OAUTH_ENABLED=true"
echo "  GF_AUTH_GENERIC_OAUTH_NAME=Authentik"
echo "  GF_AUTH_GENERIC_OAUTH_CLIENT_ID=\${GRAFANA_OAUTH_CLIENT_ID}"
echo "  GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET=\${GRAFANA_OAUTH_CLIENT_SECRET}"
echo "  GF_AUTH_GENERIC_OAUTH_SCOPES=openid profile email"
echo "  GF_AUTH_GENERIC_OAUTH_AUTH_URL=$AUTHENTIK_URL/application/o/<slug>/authorize"
echo "  GF_AUTH_GENERIC_OAUTH_TOKEN_URL=$AUTHENTIK_URL/oauth2/token/"
echo "  GF_AUTH_GENERIC_OAUTH_API_URL=$AUTHENTIK_URL/api/v3/userinfo/"
echo "  GF_AUTH_SKIP_ORG_ROLE_SYNC=false"
echo "  GF_AUTH_MODE=server"
echo
echo "  # --- Gitea (productivity) ---"
echo "  OAUTH2_CLIENT_ID=\${GITEA_OAUTH_CLIENT_ID}"
echo "  OAUTH2_CLIENT_SECRET=\${GITEA_OAUTH_CLIENT_SECRET}"
echo "  OAUTH2_AUTH_URL=$AUTHENTIK_URL/application/o/<slug>/authorize"
echo "  OAUTH2_TOKEN_URL=$AUTHENTIK_URL/oauth2/token/"
echo
echo "  # --- Nextcloud (storage) ---"
echo "  OAUTH2_CLIENT_ID=\${NEXTCLOUD_OAUTH_CLIENT_ID}"
echo "  OAUTH2_CLIENT_SECRET=\${NEXTCLOUD_OAUTH_CLIENT_SECRET}"
echo "  OAUTH2_AUTH_URL=$AUTHENTIK_URL/application/o/<slug>/authorize"
echo "  OAUTH2_TOKEN_URL=$AUTHENTIK_URL/oauth2/token/"
echo "  OAUTH2_USERINFO_URL=$AUTHENTIK_URL/api/v3/userinfo/"
echo
echo "  # --- Outline (productivity) ---"
echo "  OIDC_CLIENT_ID=\${OUTLINE_OAUTH_CLIENT_ID}"
echo "  OIDC_CLIENT_SECRET=\${OUTLINE_OAUTH_CLIENT_SECRET}"
echo "  OIDC_AUTH_URL=$AUTHENTIK_URL/application/o/<slug>/authorize"
echo "  OIDC_TOKEN_URL=$AUTHENTIK_URL/oauth2/token/"
echo "  OIDC_USERINFO_URL=$AUTHENTIK_URL/api/v3/userinfo/"
echo
echo "  # --- Open WebUI (AI) ---"
echo "  OAUTH_CLIENT_ID=\${OWEBUI_OAUTH_CLIENT_ID}"
echo "  OAUTH_CLIENT_SECRET=\${OWEBUI_OAUTH_CLIENT_SECRET}"
echo "  OAUTH_REDIRECT_URL=https://ai.${DOMAIN}/auth/callback"
echo "  OAUTH_AUTHORITY=$AUTHENTIK_URL/application/o/<slug>/"
echo
echo "  # --- Portainer (infrastructure) ---"
echo "  PORTAINER_OAUTH_CLIENT_ID=\${PORTAINER_OAUTH_CLIENT_ID}"
echo "  PORTAINER_OAUTH_CLIENT_SECRET=\${PORTAINER_OAUTH_CLIENT_SECRET}"
echo "  PORTAINER_OAUTH_AUTHORIZATION_URL=$AUTHENTIK_URL/application/o/<slug>/authorize"
echo "  PORTAINER_OAUTH_ACCESS_TOKEN_URL=$AUTHENTIK_URL/oauth2/token/"
echo "  PORTAINER_OAUTH_RESOURCE_JWKS_URL=$AUTHENTIK_URL/.well-known/jwks.json"
echo "  PORTAINER_OAUTH_USER_ID_URL=$AUTHENTIK_URL/api/v3/userinfo/"