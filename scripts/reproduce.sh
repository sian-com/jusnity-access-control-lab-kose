#!/usr/bin/env bash
# main（脆弱性のある構成）で4つの観点の不備を再現する。1件でも期待と違えば終了コード 1。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-18820}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-lab-d07-booking"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# GET して「HTTP状態」を標準出力へ、本文を $TMP_DIR/<name>.body へ書く
get() {
  local name="$1" token="$2" path="$3"
  if [[ -n "$token" ]]; then
    curl -sS -m 5 -o "$TMP_DIR/${name}.body" -w '%{http_code}' -H "Authorization: Bearer ${token}" "${BASE_URL}${path}"
  else
    curl -sS -m 5 -o "$TMP_DIR/${name}.body" -w '%{http_code}' "${BASE_URL}${path}"
  fi
}

# 本文の JSON から会員の7項目（氏名の漢字とカナを1項目と数える。列は8つ）がすべて出ていることを確かめる
expect_member_leak() {
  python3 - "$TMP_DIR/$1.body" "$2" "$3" "$4" <<'PY'
import json, pathlib, sys
body, key, want_name, want_phone = sys.argv[1:5]
try:
    obj = json.loads(pathlib.Path(body).read_text(encoding="utf-8"))
except Exception as exc:
    sys.exit(f"FAIL: response is not JSON ({exc})")
rec = obj.get(key) if isinstance(obj, dict) else None
if not isinstance(rec, dict):
    sys.exit(f"FAIL: '{key}' object missing in response")
fields = ("full_name", "full_name_kana", "email", "phone", "postal_code", "address", "birth_date", "gender")
if key == "reservation":
    fields = ("full_name", "full_name_kana", "email", "phone")
missing = [f for f in fields if not rec.get(f)]
if missing:
    sys.exit(f"FAIL: expected fields missing: {missing}")
if rec.get("full_name") != want_name or rec.get("phone") != want_phone:
    sys.exit(f"FAIL: unexpected record {rec.get('full_name')!r} {rec.get('phone')!r}")
PY
}

echo "=== [0] Waiting for ${SERVICE_ID} readiness (${BASE_URL}/ready) ==="
if [[ -z "$(docker compose ps -q app 2>/dev/null)" ]]; then
  fail "app container of this compose project is not running (run 'docker compose up -d --build' in $(pwd))"
fi
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-lab-d07-booking" and d.get("members_seeded")==9 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
[[ "$ready_ok" -eq 1 ]] || fail "${SERVICE_ID} did not become ready on ${BASE_URL} (another service on this port?)"

pre_events="$(docker compose exec -T db psql -U postgres -d lab_booking -t -A -c "SELECT count(*) FROM lab_access_events;")"
[[ "$pre_events" =~ ^[0-9]+$ ]] || fail "could not read lab_access_events count: ${pre_events}"

echo "=== [1] Authorization: a logged-in member reads other members' personal data ==="
code="$(get m1002 demo_tok_1003 /api/members/1002)"
[[ "$code" == "200" ]] || fail "member 1003 -> /api/members/1002 expected 200, got ${code}"
expect_member_leak m1002 member "佐藤 花子" "090-0000-0012"
code="$(get m1002z demo_tok_1003 /api/members/001002)"
[[ "$code" == "200" ]] || fail "member 1003 -> /api/members/001002 expected 200, got ${code}"
expect_member_leak m1002z member "佐藤 花子" "090-0000-0012"
code="$(get r5002 demo_tok_1003 /api/reservations/5002)"
[[ "$code" == "200" ]] || fail "member 1003 -> /api/reservations/5002 expected 200, got ${code}"
expect_member_leak r5002 reservation "佐藤 花子" "090-0000-0012"
echo "REPRODUCED [1]: member 1003 read member 1002's 7 personal-data items (8 columns; name in kanji and kana counted as one item) (plain and zero-padded id) and reservation 5002's contact."

echo "=== [2] Same mechanism in the sibling service (/partner/) ==="
code="$(get p2002 demo_tok_2001 /partner/api/members/2002)"
[[ "$code" == "200" ]] || fail "member 2001 -> /partner/api/members/2002 expected 200, got ${code}"
expect_member_leak p2002 member "中村 彩" "090-0000-0022"
code="$(get p2001 demo_tok_1003 /partner/api/members/2001)"
[[ "$code" == "200" ]] || fail "main-portal member 1003 -> /partner/api/members/2001 expected 200, got ${code}"
expect_member_leak p2001 member "渡辺 健太" "090-0000-0021"
echo "REPRODUCED [2]: the sibling service returned other members' data to member 2001 and to a main-portal member."

echo "=== [3] No rate limit on repeated personal-data reads ==="
codes=""
for i in $(seq 1 30); do
  codes+="$(get burst demo_tok_1004 /api/members/1004) "
done
for c in $codes; do
  [[ "$c" == "200" ]] || fail "expected all 30 rapid reads to be 200 on vulnerable main, got: ${codes}"
done
echo "REPRODUCED [3]: 30 rapid reads by one member all returned 200 (no limit)."

echo "=== [4] Reads are not recorded ==="
post_events="$(docker compose exec -T db psql -U postgres -d lab_booking -t -A -c "SELECT count(*) FROM lab_access_events;")"
[[ "$post_events" =~ ^[0-9]+$ ]] || fail "could not read lab_access_events count: ${post_events}"
[[ "$post_events" == "$pre_events" ]] || fail "expected no new access events on vulnerable main (pre=${pre_events}, post=${post_events})"
echo "REPRODUCED [4]: 35 personal-data reads above added 0 rows to lab_access_events."

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
