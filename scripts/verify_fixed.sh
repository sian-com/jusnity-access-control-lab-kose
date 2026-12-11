#!/usr/bin/env bash
# solution（多層修正済み）で4つの層を1つずつ確かめる。1件でも期待と違えば終了コード 1。
# どの層の修正を戻しても、その層の検査が落ちるように作ってある。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-18820}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-lab-d07-booking"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

psql_q() {
  docker compose exec -T db psql -U postgres -d lab_booking -v ON_ERROR_STOP=1 -t -A -c "$1"
}

# expect <name> <want_status> <token|-|raw:HEADER> <path>
# 本文を $TMP_DIR/<name>.body、ヘッダーを $TMP_DIR/<name>.hdr に保存し、状態が違えば止まる
expect() {
  local name="$1" want="$2" auth="$3" path="$4" code
  local -a hdr=()
  case "$auth" in
    -) ;;
    raw:*) hdr=(-H "Authorization: ${auth#raw:}") ;;
    *) hdr=(-H "Authorization: Bearer ${auth}") ;;
  esac
  code="$(curl -sS -m 5 -D "$TMP_DIR/${name}.hdr" -o "$TMP_DIR/${name}.body" -w '%{http_code}' ${hdr[@]+"${hdr[@]}"} "${BASE_URL}${path}" || true)"
  if [[ "$code" != "$want" ]]; then
    fail "${name}: ${auth} GET ${path} expected ${want}, got ${code}: $(head -c 300 "$TMP_DIR/${name}.body")"
  fi
}

# body_is <name> <json>：本文の JSON が完全に一致すること
body_is() {
  python3 - "$TMP_DIR/$1.body" "$2" <<'PY'
import json, pathlib, sys
try:
    got = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
except Exception as exc:
    sys.exit(f"FAIL: body of {sys.argv[1]} is not JSON ({exc})")
want = json.loads(sys.argv[2])
if got != want:
    sys.exit(f"FAIL: body {got!r} != {want!r}")
PY
}

# own_record <name> <key> <member_id> <full_name>：本人の記録が正しく返ること（正常系）
own_record() {
  python3 - "$TMP_DIR/$1.body" "$2" "$3" "$4" <<'PY'
import json, pathlib, sys
path, key, member_id, name = sys.argv[1:5]
obj = json.loads(pathlib.Path(path).read_text(encoding="utf-8"))
rec = obj.get(key) if isinstance(obj, dict) else None
if not isinstance(rec, dict):
    sys.exit(f"FAIL: {key} missing in {path}")
if rec.get("member_id") != int(member_id) or rec.get("full_name") != name:
    sys.exit(f"FAIL: unexpected own record {rec.get('member_id')!r} {rec.get('full_name')!r}")
need = ("full_name", "full_name_kana", "email", "phone", "postal_code", "address", "birth_date", "gender")
if key == "reservation":
    need = ("full_name", "full_name_kana", "email", "phone")
missing = [f for f in need if not rec.get(f)]
if missing:
    sys.exit(f"FAIL: own record lacks fields {missing}")
PY
}

NOT_FOUND='{"detail":"not_found"}'
UNAUTH='{"detail":"authentication_required"}'

echo "=== [0] Waiting for ${SERVICE_ID} (hardened-solution) on ${BASE_URL}/ready ==="
[[ -n "$(docker compose ps -q app 2>/dev/null)" ]] || fail "app container of this compose project is not running (run 'docker compose up -d --build' in $(pwd))"
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-lab-d07-booking" and d.get("variant")=="hardened-solution" and d.get("members_seeded")==9 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
[[ "$ready_ok" -eq 1 ]] || fail "${SERVICE_ID} (hardened-solution) did not become ready on ${BASE_URL} (another service on this port?)"

python3 - "$(docker compose ps -q app)" "$(docker compose ps -q db)" "$(docker compose ps -q gateway)" "$PORT" <<'PY'
import json, subprocess, sys
app_cid, db_cid, gw_cid, port = sys.argv[1:5]
def ports(cid):
    out = subprocess.run(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid], capture_output=True, text=True)
    if out.returncode != 0:
        sys.exit(f"FAIL: docker inspect failed for {cid!r}: {out.stderr.strip()}")
    return json.loads(out.stdout) or {}
for label, cid in (("app", app_cid), ("db", db_cid)):
    published = {k: v for k, v in ports(cid).items() if v}
    if published:
        sys.exit(f"FAIL: {label} publishes host ports: {published}")
gw = {k: v for k, v in ports(gw_cid).items() if v}
binding = gw.get("8080/tcp") or []
if list(gw) != ["8080/tcp"] or len(binding) != 1 or binding[0].get("HostIp") != "127.0.0.1" or binding[0].get("HostPort") != port:
    sys.exit(f"FAIL: gateway is not bound strictly to 127.0.0.1:{port}: {gw}")
def networks(cid):
    out = subprocess.run(["docker", "inspect", "-f", "{{json .NetworkSettings.Networks}}", cid], capture_output=True, text=True)
    if out.returncode != 0:
        sys.exit(f"FAIL: docker inspect failed for {cid!r}: {out.stderr.strip()}")
    return set(json.loads(out.stdout) or {})
def internal(net):
    out = subprocess.run(["docker", "network", "inspect", "-f", "{{.Internal}}", net], capture_output=True, text=True)
    return out.returncode == 0 and out.stdout.strip() == "true"
gw_n, app_n, db_n = networks(gw_cid), networks(app_cid), networks(db_cid)
if gw_n & db_n:
    sys.exit(f"FAIL: gateway and db share a network: {sorted(gw_n & db_n)}")
if not (gw_n & app_n) or not (app_n & db_n):
    sys.exit(f"FAIL: unexpected network layout gateway={sorted(gw_n)} app={sorted(app_n)} db={sorted(db_n)}")
not_internal = sorted(n for n in app_n | db_n if not internal(n))
if not_internal:
    sys.exit(f"FAIL: app/db are attached to non-internal networks: {not_internal}")
PY
host_code="$(curl -sS -m 5 -o /dev/null -w '%{http_code}' -H 'Host: attacker.example' "${BASE_URL}/ready" 2>/dev/null || true)"
[[ "$host_code" == "000" ]] || fail "gateway answered a request with a foreign Host header (got ${host_code}; expected the connection to be closed)"
start_id="$(psql_q "SELECT coalesce(max(event_id), 0) FROM lab_access_events;")"
[[ "$start_id" =~ ^[0-9]+$ ]] || fail "could not read lab_access_events: ${start_id}"
# 同じコンテナで続けて流したとき、前回の実行の頻度制限の窓（10秒）が残っていれば過ぎるまで待つ
wait_s="$(psql_q "SELECT coalesce(ceil(greatest(0, 11 - extract(epoch FROM now() - max(occurred_at))))::int, 0) FROM lab_access_events;")"
[[ "$wait_s" =~ ^[0-9]+$ ]] || fail "could not read the last access time: ${wait_s}"
if (( wait_s > 0 )); then
  echo "Waiting ${wait_s}s for the rate-limit window of a previous run to pass ..."
  sleep "$wait_s"
fi
echo "OK [0]: ready; only the gateway is published on 127.0.0.1:${PORT}; app/db only on internal networks and the gateway shares none with db; foreign Host rejected; audit start event_id=${start_id}"

echo "=== [1] Layer 1 (authorization): own data only; other / missing ids are indistinguishable; no login -> 401 ==="
expect own_member 200 demo_tok_1001 /api/members/1001;       own_record own_member member 1001 "山田 太郎"
expect own_me     200 demo_tok_1001 /api/members/me;         own_record own_me member 1001 "山田 太郎"
expect own_resv   200 demo_tok_1001 /api/reservations/5001;  own_record own_resv reservation 1001 "山田 太郎"
expect own_list   200 demo_tok_1001 /api/reservations
python3 - "$TMP_DIR/own_list.body" <<'PY'
import json, pathlib, sys
items = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")).get("items")
if not isinstance(items, list) or [x.get("reservation_id") for x in items] != [5001]:
    sys.exit(f"FAIL: own reservation list expected [5001], got {items!r}")
PY
expect a_other    404 demo_tok_1003 /api/members/1002;                 body_is a_other "$NOT_FOUND"
expect a_zeropad  404 demo_tok_1003 /api/members/001002;               body_is a_zeropad "$NOT_FOUND"
expect a_xportal  404 demo_tok_1003 /api/members/2001;                 body_is a_xportal "$NOT_FOUND"
expect a_missing  404 demo_tok_1003 /api/members/999999;               body_is a_missing "$NOT_FOUND"
expect a_resv     404 demo_tok_1003 /api/reservations/5002;            body_is a_resv "$NOT_FOUND"
expect a_resv_p   404 demo_tok_1003 /api/reservations/5004;            body_is a_resv_p "$NOT_FOUND"
expect a_query    404 demo_tok_1003 "/api/members/1002?member_id=1003"; body_is a_query "$NOT_FOUND"
expect u_none     401 -                         /api/members/1002;      body_is u_none "$UNAUTH"
expect u_invalid  401 invalid_token_value       /api/members/1002;      body_is u_invalid "$UNAUTH"
expect u_basic    401 "raw:Basic demo_tok_1002" /api/members/1002;      body_is u_basic "$UNAUTH"
expect u_resv     401 -                         /api/reservations/5002; body_is u_resv "$UNAUTH"
expect own_1002   200 demo_tok_1002 /api/members/1002;       own_record own_1002 member 1002 "佐藤 花子"
for f in a_other a_zeropad a_xportal a_missing a_resv a_resv_p a_query u_none u_invalid u_basic u_resv; do
  if grep -q -E '佐藤 花子|渡辺 健太|example\.invalid|090-0000-00' "$TMP_DIR/${f}.body"; then
    fail "${f}: personal data found in a rejected response"
  fi
done
echo "PASS [1]: own reads 200 (id, /me, reservation, list); 7 cross-member / cross-portal / zero-padded / missing / query-override reads -> identical 404; 4 unauthenticated variants -> 401."

echo "=== [2] Layer 2 (same mechanism in the sibling service /partner/) ==="
expect p_own      200 demo_tok_2001 /partner/api/members/2001; own_record p_own member 2001 "渡辺 健太"
expect p_other    404 demo_tok_2001 /partner/api/members/2002; body_is p_other "$NOT_FOUND"
expect p_mainTok  404 demo_tok_1003 /partner/api/members/2001; body_is p_mainTok "$NOT_FOUND"
expect p_mainSelf 404 demo_tok_1001 /partner/api/members/1001; body_is p_mainSelf "$NOT_FOUND"
expect p_viaMain  404 demo_tok_2001 /api/members/2001;         body_is p_viaMain "$NOT_FOUND"
expect p_none     401 -             /partner/api/members/2002; body_is p_none "$UNAUTH"
expect p_own2     200 demo_tok_2002 /partner/api/members/2002; own_record p_own2 member 2002 "中村 彩"
for f in p_other p_mainTok p_mainSelf p_viaMain p_none; do
  if grep -q -E '中村 彩|渡辺 健太|山田 太郎|example\.invalid|090-0000-00' "$TMP_DIR/${f}.body"; then
    fail "${f}: personal data found in a rejected sibling-service response"
  fi
done
echo "PASS [2]: sibling service returns only its own member's data (2 owners 200); cross-member, main-portal tokens and portal mixing -> 404; no login -> 401."

echo "=== [3] Layer 4 (recording & detection): 1-to-1 audit rows without personal data, alert view flags the prober only ==="
psql_q "SELECT coalesce(json_agg(t ORDER BY t.event_id)::text, '[]') FROM (SELECT event_id, actor_member_id, endpoint_kind, target_ref, decision, http_status FROM lab_access_events WHERE event_id > ${start_id}) t;" > "$TMP_DIR/events.json"
# 通知の判定は、この実行で増えた記録（event_id > start_id）だけで行う（前回の実行の記録に左右されない）
psql_q "SELECT count(*) FROM lab_reader_alerts;" > /dev/null || fail "view lab_reader_alerts is not queryable"
psql_q "SELECT coalesce(json_agg(actor_member_id ORDER BY actor_member_id)::text, '[]') FROM lab_reader_alerts_after(${start_id});" > "$TMP_DIR/alerts.json"
python3 - "$TMP_DIR/events.json" "$TMP_DIR/alerts.json" <<'PY'
import json, pathlib, sys
raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
rows = json.loads(raw)
D, A, U = "denied_not_owner_or_missing", "allowed", "denied_unauthenticated"
expected = [
    (1001, "member_detail", "member:1001", A, 200),
    (1001, "member_detail", "member:me", A, 200),
    (1001, "reservation_detail", "reservation:5001", A, 200),
    (1003, "member_detail", "member:1002", D, 404),
    (1003, "member_detail", "member:1002", D, 404),
    (1003, "member_detail", "member:2001", D, 404),
    (1003, "member_detail", "member:999999", D, 404),
    (1003, "reservation_detail", "reservation:5002", D, 404),
    (1003, "reservation_detail", "reservation:5004", D, 404),
    (1003, "member_detail", "member:1002", D, 404),
    (None, "member_detail", "member:1002", U, 401),
    (None, "member_detail", "member:1002", U, 401),
    (None, "member_detail", "member:1002", U, 401),
    (None, "reservation_detail", "reservation:5002", U, 401),
    (1002, "member_detail", "member:1002", A, 200),
    (2001, "partner_member_detail", "partner_member:2001", A, 200),
    (2001, "partner_member_detail", "partner_member:2002", D, 404),
    (1003, "partner_member_detail", "partner_member:2001", D, 404),
    (1001, "partner_member_detail", "partner_member:1001", D, 404),
    (2001, "member_detail", "member:2001", D, 404),
    (None, "partner_member_detail", "partner_member:2002", U, 401),
    (2002, "partner_member_detail", "partner_member:2002", A, 200),
]
actual = [(r["actor_member_id"], r["endpoint_kind"], r["target_ref"], r["decision"], r["http_status"]) for r in rows]
if actual != expected:
    sys.exit(f"FAIL: audit rows mismatch\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}")
for secret in ("山田 太郎", "佐藤 花子", "渡辺 健太", "中村 彩", "ヤマダ", "example.invalid", "090-0000-00", "サンプル区", "demo_tok_", "invalid_token_value"):
    if secret in raw:
        sys.exit(f"FAIL: '{secret}' leaked into lab_access_events")
alerts = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
if 1003 not in alerts:
    sys.exit(f"FAIL: lab_reader_alerts did not flag the probing member 1003: {alerts}")
for benign in (1001, 1002, 2002):
    if benign in alerts:
        sys.exit(f"FAIL: lab_reader_alerts flagged benign member {benign}: {alerts}")
print(f"PASS [3]: {len(actual)} requests matched 1-to-1 in lab_access_events (no names, contacts or tokens); alerts={alerts} flag 1003 and not 1001/1002/2002.")
PY

echo "=== [4] Layer 3 (rate limit): repeated reads by one member -> 429, other members unaffected, recovery after the window ==="
pre_ok=0
for _ in $(seq 1 15); do
  c="$(curl -sS -m 5 -o /dev/null -w '%{http_code}' -H 'Authorization: Bearer demo_tok_1004' "${BASE_URL}/api/members/1004" || true)"
  if [[ "$c" == "200" ]]; then pre_ok=1; break; fi
  [[ "$c" == "429" ]] || fail "preflight for member 1004 got unexpected ${c}"
  sleep 1
done
[[ "$pre_ok" -eq 1 ]] || fail "member 1004 never got 200 in preflight (limit window never cleared)"
rl_start="$(psql_q "SELECT coalesce(max(event_id), 0) FROM lab_access_events;")"
codes=""
for i in $(seq 1 15); do
  c="$(curl -sS -m 5 -D "$TMP_DIR/burst.hdr" -o "$TMP_DIR/burst.body" -w '%{http_code}' -H 'Authorization: Bearer demo_tok_1004' "${BASE_URL}/api/members/1004" || true)"
  codes+="${c} "
  if [[ "$c" == "429" && ! -s "$TMP_DIR/first429.body" ]]; then
    cp "$TMP_DIR/burst.body" "$TMP_DIR/first429.body"; cp "$TMP_DIR/burst.hdr" "$TMP_DIR/first429.hdr"
  fi
done
enum_codes=""
for id in 1001 1002 1003 1004 1005 2001 2002 2003 1007 1008 1009 1010 1011 1012 1013; do
  enum_codes+="$(curl -sS -m 5 -o /dev/null -w '%{http_code}' -H 'Authorization: Bearer demo_tok_1006' "${BASE_URL}/api/members/${id}" || true) "
done
expect rl_other 200 demo_tok_1005 /api/members/1005; own_record rl_other member 1005 "伊藤 健"
[[ -s "$TMP_DIR/first429.body" ]] || fail "no 429 in 15 rapid reads by member 1004: ${codes}"
body_is first429 '{"detail":"rate_limited"}'
grep -qi '^retry-after: *[0-9]' "$TMP_DIR/first429.hdr" || fail "429 response lacks a numeric Retry-After header"
psql_q "SELECT coalesce(json_agg(t ORDER BY t.event_id)::text, '[]') FROM (SELECT event_id, actor_member_id, decision, http_status FROM lab_access_events WHERE event_id > ${rl_start}) t;" > "$TMP_DIR/rl_events.json"
python3 - "$codes" "$enum_codes" "$TMP_DIR/rl_events.json" <<'PY'
import json, pathlib, sys
codes = sys.argv[1].split()
enum = sys.argv[2].split()
rows = json.loads(pathlib.Path(sys.argv[3]).read_text(encoding="utf-8"))

def check_burst(label, seq, ok_code):
    if len(seq) != 15 or seq[0] != ok_code:
        sys.exit(f"FAIL: {label} expected first response {ok_code}: {seq}")
    if "429" not in seq:
        sys.exit(f"FAIL: {label} never limited: {seq}")
    k = seq.index("429")
    if k > 10 or any(c != "429" for c in seq[k:]) or any(c != ok_code for c in seq[:k]):
        sys.exit(f"FAIL: {label} unexpected pattern (limit must start within 11 requests and stay): {seq}")
    return k

k_own = check_burst("own-read burst by 1004", codes, "200")
k_enum = check_burst("id enumeration by 1006", enum, "404")
mine = [r for r in rows if r["actor_member_id"] == 1004]
got = (sum(r["decision"] == "allowed" and r["http_status"] == 200 for r in mine),
       sum(r["decision"] == "denied_rate_limited" and r["http_status"] == 429 for r in mine))
if got != (k_own, 15 - k_own) or len(mine) != 15:
    sys.exit(f"FAIL: rate-limit audit rows for 1004 {got} (total {len(mine)}) != ({k_own}, {15 - k_own})")
enum_rows = [r for r in rows if r["actor_member_id"] == 1006]
if sum(r["decision"] == "denied_rate_limited" for r in enum_rows) != 15 - k_enum or len(enum_rows) != 15:
    sys.exit(f"FAIL: enumeration audit rows for 1006 mismatch: {enum_rows}")
print(f"OK: 1004 limited after {k_own} reads, 1006 enumeration limited after {k_enum} probes; every 429 recorded as denied_rate_limited.")
PY
echo "Waiting 11s for the limit window to pass ..."
sleep 11
expect rl_recover 200 demo_tok_1004 /api/members/1004; own_record rl_recover member 1004 "高橋 美咲"
echo "PASS [4]: per-member limit returns 429 with Retry-After for repeated own reads and for id enumeration; member 1005 unaffected; 1004 recovers after the window."

echo "ALL FIXED VERIFICATION CHECKS PASSED"
