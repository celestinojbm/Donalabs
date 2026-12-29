#!/usr/bin/env bash
# =============================================================================
# DonaLabs — start services
#
#   ./start.sh                 start every service
#   ./start.sh n8n vaultwarden start only the named services (+ dependencies)
#
# Creates the shared network and verifies .env exists first. Refuses to start
# while .env still holds a GENERATE placeholder (copied from .env.example
# instead of made by ./scripts/generate-secrets.sh). Warns when BIND_ADDR
# publishes the services beyond this host.
# =============================================================================
set -euo pipefail
. "$(dirname "$0")/scripts/lib.sh"

require_docker
require_env
require_generated_secrets
ensure_network
warn_if_exposed
BIND="$(bind_addr)"

if [ "$#" -gt 0 ]; then
  info "starting: $*"
  dc up -d "$@"
else
  info "starting all DonaLabs services..."
  dc up -d
fi

echo
ok "Services started. Current status:"
dc ps --format 'table {{.Name}}\t{{.Status}}\t{{.Ports}}' 2>/dev/null || dc ps

echo
if bind_is_local "$BIND"; then
  info "Access URLs (ports bound to $BIND: this host only):"
else
  info "Access URLs (ports bound to $BIND: reachable from the network):"
fi
OWUI_HOST="$(probe_host "$BIND")"   # the only URL below with no setting of its own
[ "$OWUI_HOST" != 127.0.0.1 ] || OWUI_HOST=localhost
# Each as Compose just resolved it for the containers: the shell, then .env.
cat <<EOF
  Vaultwarden (passwords)   $(compose_var VW_DOMAIN http://localhost:8200)
  Cal.com     (scheduling)  $(compose_var CALCOM_WEBAPP_URL http://localhost:3000)
  Plausible   (analytics)   $(compose_var PLAUSIBLE_BASE_URL http://localhost:8210)
  Penpot      (design)      $(compose_var PENPOT_PUBLIC_URI http://localhost:9001)
  n8n         (automation)  $(compose_var N8N_WEBHOOK_URL http://localhost:5678/)
  Open WebUI  (AI)          http://${OWUI_HOST}:$(compose_var OPENWEBUI_HOST_PORT 3001)

  Health check:  ./scripts/health.sh
  yt-dlp:        ./services/ytdlp/ytdlp.sh help
EOF
