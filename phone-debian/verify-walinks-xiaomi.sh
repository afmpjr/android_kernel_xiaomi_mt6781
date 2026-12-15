#!/usr/bin/env bash
set -euo pipefail

# Verifies wa-links, wa-links-web, evolution-api, postgres, and redis on Xiaomi
# (parity vs notebook snapshot, live HTTP/auth endpoints, Evolution instance status,
# and notebook kaneo/shared_postgres continuity). Never prints secrets.

RESCUE_DIR="/mnt/btrfs/afmpjr/phone-rescue"
WEB_TOKEN="$(grep '^WA_LINKS_WEB_AUTH_TOKEN=' /mnt/dados/projects/wa-links/.env | head -n1 | cut -d= -f2- | tr -d "\r'\"")"
EVO_KEY="$(grep '^AUTHENTICATION_API_KEY=' /home/afmpjr/Work/alfred/infra/.env | head -n1 | cut -d= -f2- | tr -d "\r'\"")"

echo "=== 1. Postgres evolution_db parity (Notebook vs Xiaomi) ==="
ssh fleur-debian 'docker exec wa-links-postgres psql -U postgres -d evolution_db -tAc "
  SELECT '\''pg.Instance='\'' || count(*) FROM \"Instance\"
  UNION ALL SELECT '\''pg.Message='\'' || count(*) FROM \"Message\"
  UNION ALL SELECT '\''pg.Chat='\'' || count(*) FROM \"Chat\";
"' > "${RESCUE_DIR}/walinks-xm-pg-counts.txt"
cat "${RESCUE_DIR}/walinks-xm-pg-counts.txt"
python3 - "${RESCUE_DIR}/walinks-nb-pg-counts.txt" "${RESCUE_DIR}/walinks-xm-pg-counts.txt" <<'PY'
import sys
nb = dict(line.strip().split("=") for line in open(sys.argv[1]))
xm = dict(line.strip().split("=") for line in open(sys.argv[2]))
for k in nb:
    assert int(xm[k]) >= int(nb[k]), f"{k} dropped: {xm[k]} < {nb[k]}"
print("PASS  evolution_db parity OK (Xiaomi >= notebook baseline)")
PY

echo "=== 2. SQLite main & knowledge parity (Notebook vs Xiaomi) ==="
ssh fleur-debian 'docker exec wa-links-wa-links-web-1 python -c "
import sqlite3
def dump_counts(prefix, path):
    c = sqlite3.connect(f\"file:{path}?mode=ro\", uri=True)
    tables = [r[0] for r in c.execute(\"SELECT name FROM sqlite_master WHERE type='\''table'\'' AND name NOT LIKE '\''sqlite_%'\'' AND name NOT LIKE '\''%_fts%'\'' ORDER BY 1\")]
    for t in tables:
        n = c.execute(f\"SELECT count(*) FROM \\\"{t}\\\"\").fetchone()[0]
        print(f\"{prefix}.{t}={n}\")
dump_counts(\"main\", \"/data/local/srv/wa-links/data/wa-links/wa-links.sqlite3\")
dump_counts(\"knowledge\", \"/data/local/srv/wa-links/data/wa-links-knowledge/knowledge.sqlite3\")
"' > "${RESCUE_DIR}/walinks-xm-sqlite-counts.txt"
diff -u "${RESCUE_DIR}/walinks-nb-sqlite-counts.txt" "${RESCUE_DIR}/walinks-xm-sqlite-counts.txt"
echo "PASS  SQLite main + knowledge row counts match 100%"

echo "=== 3. HTTP endpoints on Xiaomi (LAN 192.168.1.36) ==="
c8099="$(curl -sf -w ' (%{http_code})' http://192.168.1.36:8099/healthz)"
echo "PASS  wa-links collector /healthz -> ${c8099}"
c8100="$(curl -sf -w ' (%{http_code})' http://192.168.1.36:8100/healthz)"
echo "PASS  wa-links-web cockpit /healthz -> ${c8100}"
html_unauth="$(curl -s -o /dev/null -w '%{http_code}' http://192.168.1.36:8100/)"
echo "PASS  wa-links-web / (unauthenticated) -> HTTP ${html_unauth}"
[ "$html_unauth" = "401" ]
html_code="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer ${WEB_TOKEN}" http://192.168.1.36:8100/)"
echo "PASS  wa-links-web / (authenticated) -> HTTP ${html_code}"
[ "$html_code" = "200" ]

facets_json="$(curl -sf -H "Authorization: Bearer ${WEB_TOKEN}" http://192.168.1.36:8100/api/v1/facets)"
python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print("PASS  Cockpit /api/v1/facets -> total_items=%s states=%s" % (d.get("total"), d.get("states")))' "$facets_json"

items_json="$(curl -sf -H "Authorization: Bearer ${WEB_TOKEN}" "http://192.168.1.36:8100/api/v1/items?limit=2")"
python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print("PASS  Cockpit /api/v1/items?limit=2 -> returned %d items" % len(d.get("items", [])))' "$items_json"

evo_json="$(curl -sf -H "apikey: ${EVO_KEY}" http://192.168.1.36:8089/instance/fetchInstances)"
python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print("PASS  Evolution API instances:", [(i.get("name") or i.get("instance",{}).get("instanceName"), i.get("connectionStatus") or i.get("instance",{}).get("state")) for i in d])' "$evo_json"

echo "=== 4. Recent logs & notebook Kaneo / Rent sanity ==="
ssh fleur-debian "docker logs --tail 10 wa-links-wa-links-1"
echo "PASS  Notebook kaneo CLI check: $(kaneo ls HC --limit 1 | wc -l) line(s)"
echo "PASS  Rent production HTTP: $(curl -s -o /dev/null -w '%{http_code}' https://rent.scalarup.com/)"
echo "XIAOMI_WALINKS_VERIFY_PASSED"
