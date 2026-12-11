"""教材用の予約ポータル（店頭体験・レッスンの予約を想定した架空のサービス）。

公式発表の構造（予約システムのアクセス制御の不備）を学ぶために創作した最小構成。
実在のシステムの再現ではない。架空データのみを扱う。
"""
from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import HTMLResponse

import booking_core as core
from partner_booking import router as partner_router

SERVICE_ID = "jusnity-lab-d07-booking"
VARIANT = "vulnerable-main"

app = FastAPI(title="Demo Booking Portal (lab)", docs_url=None, redoc_url=None, openapi_url=None)
app.include_router(partner_router)

INDEX_HTML = """<!doctype html>
<html lang="ja"><head><meta charset="utf-8"><title>デモ予約ポータル（教材・架空データ）</title></head>
<body>
<h1>デモ予約ポータル（教材・架空データ）</h1>
<p>店頭体験・レッスンの予約を想定した教材用のサービスです。実在のサービスとは関係ありません。</p>
<ul>
  <li><code>GET /api/session</code>：ログイン中の会員</li>
  <li><code>GET /api/reservations</code>：自分の予約の一覧</li>
  <li><code>GET /api/reservations/{reservation_id}</code>：予約の詳細（連絡先を含む）</li>
  <li><code>GET /api/members/{member_id}</code>：会員の個人情報</li>
</ul>
<p>どの API も <code>Authorization: Bearer &lt;token&gt;</code> が必要です。</p>
</body></html>
"""


@app.get("/ready")
def ready() -> dict:
    return {"service": SERVICE_ID, "variant": VARIANT, "members_seeded": core.count_members()}


@app.get("/", response_class=HTMLResponse)
def index() -> str:
    return INDEX_HTML


@app.get("/api/session")
def session(request: Request) -> dict:
    actor = core.require_actor(request)
    return {"member_id": actor["member_id"], "portal": actor["portal"]}


@app.get("/api/reservations")
def list_my_reservations(request: Request) -> dict:
    actor = core.require_actor(request)
    return {"items": core.list_reservations_of(actor["member_id"])}


@app.get("/api/reservations/{reservation_id}")
def get_reservation(reservation_id: int, request: Request) -> dict:
    core.require_actor(request)
    reservation = core.fetch_reservation(reservation_id)
    if reservation is None:
        raise HTTPException(status_code=404, detail="not_found")
    return {"reservation": reservation}


@app.get("/api/members/{member_id}")
def get_member(member_id: int, request: Request) -> dict:
    core.require_actor(request)
    member = core.fetch_member(member_id)
    if member is None:
        raise HTTPException(status_code=404, detail="not_found")
    return {"member": member}
