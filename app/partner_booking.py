"""姉妹予約サービス（/partner/ 配下）。本体の予約サービスと同じ仕組み（booking_core）を使う。

教材用に創作した最小構成。架空データのみを扱う。
"""
from fastapi import APIRouter, Request
from fastapi.responses import HTMLResponse

import booking_core as core

router = APIRouter(prefix="/partner")

PARTNER_HTML = """<!doctype html>
<html lang="ja"><head><meta charset="utf-8"><title>姉妹予約サービス（教材・架空データ）</title></head>
<body>
<h1>姉妹予約サービス（教材・架空データ）</h1>
<p>本体の予約サービスと同じ仕組みを使う別サービスです。会員情報は <code>GET /partner/api/members/{member_id}</code>（Bearer トークンが必要。姉妹サービスの会員本人の分だけ）で読み込みます。</p>
</body></html>
"""


@router.get("/", response_class=HTMLResponse)
def partner_index() -> str:
    return PARTNER_HTML


@router.get("/api/members/{member_id}")
def partner_get_member(member_id: int, request: Request) -> dict:
    # 本体と同じ入口（認証 → 頻度制限 → 所有者の確認 → 記録）を通し、姉妹サービスの会員本人の分だけ返す
    member = core.guarded_read(
        request, "partner_member_detail", f"partner_member:{member_id}",
        lambda actor: core.owned_member(actor, member_id, portal="partner"),
    )
    return {"member": member}
