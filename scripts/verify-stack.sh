#!/usr/bin/env bash
# =============================================================================
# DonaLabs — verify the running stack against its compose definition
#
#   ./scripts/verify-stack.sh
#
# The part of docs/operational-readiness.md (§4 volumes, §5 network, §6 usage)
# that health.sh does not cover. health.sh says whether the services answer;
# this says whether they are wired as declared:
#
#   * every always-on container is running, on exactly its declared networks (a
#     database attached to the shared network is a failure);
#   * no container from outside the stack is on a private network, where the
#     databases are (on the shared network they are expected, and only listed);
#   * every declared named volume is mounted where it should be (otherwise the
#     data goes to a throwaway volume, and backup.sh saves the wrong one);
#   * from the n8n container, the other services answer by name over the shared
#     network, which is how other projects consume them.
#
# It ends with one `docker stats` sample: a measurement, never a failure.
#
# Read-only: it starts, stops and changes nothing. It does not prove that data
# survives a reboot: for that, reboot the host and run it again.
# It expects the whole stack: a service you stopped on purpose is a failure.
#
# Exit status: 0 everything matches · 1 a mismatch, or something that could not
# be checked · 2 usage error.
# =============================================================================
set -euo pipefail
. "$(dirname "$0")/lib.sh"

case "${1:-}" in
  "") ;;
  -h|--help) echo "usage: ./scripts/verify-stack.sh   (read-only, no options)"; exit 0 ;;
  *) err "unknown argument: $1 (usage: ./scripts/verify-stack.sh)"; exit 2 ;;
esac

PROBE_CONTAINER="donalabs-n8n"
# What n8n must reach over the shared network, by service name (docs/consuming.md).
PEERS=(
  "http://vaultwarden:80/alive"
  "http://calcom:3000/auth/login"
  "http://plausible:8000/api/health"
  "http://penpot-frontend:8080/readyz"
  "http://open-webui:8080/health"
)

# What the compose file declares for the always-on services (same rule as
# always_on_containers in lib.sh), one fact per line:
#   container NAME · net NAME NETWORK · vol NAME VOLUME TARGET
#   private NETWORK · shared NETWORK (external: true), only if one of them uses it
# The resolved config holds every secret: awk prints only names and paths.
declared_stack() {
  dc config 2>/dev/null | awk '
    function clean(s) { gsub(/["\047]/, "", s); return s }
    function key(s)   { sub(/:$/, "", s); return clean(s) }
    function flush(  c, i) {
      if (svc != "" && keep) {
        c = (name != "" ? name : project "-" svc "-1")
        out[++o] = "container " c
        for (i = 1; i <= nn; i++) { out[++o] = "net " c; ref[o] = "networks" SUBSEP nets[i]; used[nets[i]] = 1 }
        for (i = 1; i <= nv; i++) if (vtype[i] == "volume") {
          out[++o] = "vol " c; ref[o] = "volumes" SUBSEP vsrc[i]; tail[o] = " " vdst[i]
        }
      }
      svc = name = sub_ = ""; keep = nn = nv = 0
    }
    /^name:/ { project = clean($2) }
    /^[^ ]/  { flush(); top = key($1); item = ""; next }

    top == "services" && /^  [^ ]/ { flush(); svc = key($1); next }
    top == "services" && /^    [^ ]/ && !/^    - / {
      sub_ = key($1)
      if (sub_ == "container_name") name = clean($2)
      if (sub_ == "restart") { v = clean($2); keep = (v == "always" || v == "unless-stopped") }
      next
    }
    top == "services" && sub_ == "networks" && /^      [^ ]/ { nets[++nn] = key($1) }
    top == "services" && sub_ == "volumes" {
      if ($0 ~ /^      - /) { nv++; vtype[nv] = vsrc[nv] = vdst[nv] = ""; sub(/^      - /, "        ") }
      if ($0 ~ /^        type:/)   vtype[nv] = clean($2)
      if ($0 ~ /^        source:/) vsrc[nv]  = clean($2)
      if ($0 ~ /^        target:/) vdst[nv]  = clean($2)
    }

    (top == "networks" || top == "volumes") && /^  [^ ]/ { item = key($1); real[top, item] = item; if (top == "networks") order[++no] = item }
    (top == "networks" || top == "volumes") && /^    name:/ { real[top, item] = clean($2) }
    top == "networks" && /^    external: true/ { ext[item] = 1 }

    END {
      flush()
      for (i = 1; i <= o; i++) print out[i] (i in ref ? " " real[ref[i]] tail[i] : "")
      for (i = 1; i <= no; i++) if (order[i] in used) print (ext[order[i]] ? "shared " : "private ") real["networks", order[i]]
    }'
}

rc=0
bad() { rc=1; err "$*"; }

# facts KIND [CONTAINER]: the declared facts of that kind, without those columns.
facts() {
  awk -v k="$1" -v c="${2:-}" '$1 == k && (c == "" || $2 == c) {
    sub(c == "" ? "^[^ ]+ " : "^[^ ]+ [^ ]+ ", ""); print }' <<< "$declared"
}
has_line() { grep -qxF -- "$2" <<< "$1"; }

require_docker
require_env

declared="$(declared_stack)" && [ -n "$(facts container)" ] \
  || { err "could not read the stack from 'docker compose config': nothing was checked"; exit 1; }

containers="$(facts container)"

echo "== Containers, networks and volumes =="
while IFS= read -r c; do
  # One inspect per container: "state X", "net NAME", "vol NAME TARGET" lines.
  if ! live="$(docker inspect --type container -f \
      '{{println "state" .State.Status}}{{range $n, $_ := .NetworkSettings.Networks}}{{println "net" $n}}{{end}}{{range .Mounts}}{{if eq .Type "volume"}}{{println "vol" .Name .Destination}}{{end}}{{end}}' \
      "$c" 2>/dev/null)"; then
    bad "$c: no such container"
    continue
  fi
  problems=()
  has_line "$live" "state running" \
    || problems+=("not running ($(sed -n 's/^state //p' <<< "$live"))")
  want_nets="$(facts net "$c")"
  while IFS= read -r n; do
    [ -z "$n" ] || has_line "$live" "net $n" || problems+=("not on its network $n")
  done <<< "$want_nets"
  while IFS= read -r n; do
    [ -z "$n" ] || has_line "$want_nets" "$n" || problems+=("on a network it should not be on: $n")
  done < <(sed -n 's/^net //p' <<< "$live")
  while read -r vol target; do
    [ -n "$vol" ] || continue
    has_line "$live" "vol $vol $target" && continue
    other="$(awk -v t="$target" '$1 == "vol" && $3 == t { print $2 }' <<< "$live")"
    problems+=("volume $vol not mounted at $target (${other:-no volume} is there)")
  done <<< "$(facts vol "$c")"
  if [ "${#problems[@]}" -eq 0 ]; then
    ok "$c"
  else
    for p in "${problems[@]}"; do bad "$c: $p"; done
  fi
done <<< "$containers"

echo
echo "== Who else is on the stack's networks =="
while read -r kind net; do
  if ! members="$(docker network inspect -f '{{range .Containers}}{{println .Name}}{{end}}' "$net" 2>/dev/null)"; then
    bad "network $net does not exist"
    continue
  fi
  others="$(grep -vxF -e "" -f <(printf '%s\n' "$containers") <<< "$members" | sort | paste -sd ' ' -)" || true
  if [ -z "$others" ]; then
    ok "$net ($kind): only the stack"
  elif [ "$kind" = shared ]; then
    info "$net ($kind): also $others"
  else
    bad "$net ($kind): containers from outside the stack can reach its databases: $others"
  fi
done < <(grep -E '^(shared|private) ' <<< "$declared")

echo
echo "== Services by name, from $PROBE_CONTAINER =="
# With the container's node, not wget: it shows a redirect's own code (Cal.com
# answers 307), tells a DNS failure from a refused connection, and ignores proxy
# variables. $-free on purpose: the URLs go as arguments.
PROBE_JS='
Promise.all(process.argv.slice(1).map(async (u) => {
  try {
    const r = await fetch(u, { redirect: "manual", signal: AbortSignal.timeout(10000) });
    return r.status + " " + u;
  } catch (e) { return ((e.cause && e.cause.code) || e.name) + " " + u; }
})).then((l) => { console.log(l.join("\n")); process.exit(0); });'
if ! answers="$(docker exec "$PROBE_CONTAINER" node -e "$PROBE_JS" "${PEERS[@]}" 2>/dev/null)"; then
  bad "not checked: cannot run node in $PROBE_CONTAINER"
else
  for url in "${PEERS[@]}"; do
    code="$(awk -v u="$url" '$2 == u { print $1 }' <<< "$answers")"
    case "$code" in
      2??|3??) ok "$url answered $code" ;;
      ENOTFOUND|EAI_AGAIN) bad "$url: the name does not resolve on the shared network ($code)" ;;
      ECONNREFUSED|502|503) bad "$url: $code (still starting? see ./scripts/health.sh)" ;;
      *) bad "$url: ${code:-no result}" ;;
    esac
  done
fi

echo
echo "== Resource usage (one sample, informative) =="
mapfile -t names <<< "$containers"
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' "${names[@]}" 2>/dev/null \
  || warn "not available: docker stats failed (is a container missing?)"

echo
if [ "$rc" -eq 0 ]; then
  ok "the running stack matches its compose definition"
else
  err "verification failed: see the ✗ lines above"
fi
exit "$rc"
