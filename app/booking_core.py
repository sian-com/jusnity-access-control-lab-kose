"""予約ポータルの共通部品（本体の予約サービスと姉妹予約サービスの両方が使う）。

教材用に創作した最小構成。架空データのみを扱う。

solution での修正：個人情報の読み込みはすべて guarded_read() を通す。
  1. 認証（未ログインは 401）
  2. 頻度制限（会員ごと。超えたら 429）
  3. 所有者の確認（本人の情報だけ。他人・存在しない識別子は同じ 404）
  4. 記録（許可・拒否・頻度超過のすべてを lab_access_events へ。氏名・連絡先・トークンは書かない）
"""
import collections
import os
import threading
import time
from typing import Callable

import psycopg
from fastapi import HTTPException, Request
from psycopg.rows import dict_row

DATABASE_URL = os.environ["DATABASE_URL"]

MEMBER_COLUMNS = (
    "member_id, portal, full_name, full_name_kana, email, phone, "
    "postal_code, address, birth_date, gender"
)

# 頻度制限：同じ会員が READ_WINDOW_SECONDS 秒のあいだに読み込める回数
READ_LIMIT = 10
READ_WINDOW_SECONDS = 10


def connect():
    return psycopg.connect(DATABASE_URL, autocommit=True, row_factory=dict_row)


def count_members() -> int:
    with connect() as conn:
        return conn.execute("SELECT count(*) AS n FROM lab_members").fetchone()["n"]


def bearer_token(request: Request) -> str | None:
    scheme, _, token = request.headers.get("authorization", "").partition(" ")
    if scheme.lower() != "bearer" or not token.strip():
        return None
    return token.strip()


def authenticate(request: Request) -> dict | None:
    """ログイン中の会員（member_id と portal）を返す。ログインしていなければ None。"""
    token = bearer_token(request)
    if not token:
        return None
    with connect() as conn:
        return conn.execute(
            "SELECT m.member_id, m.portal FROM lab_sessions s "
            "JOIN lab_members m ON m.member_id = s.member_id WHERE s.token = %s",
            (token,),
        ).fetchone()


def require_actor(request: Request) -> dict:
    actor = authenticate(request)
    if actor is None:
        raise HTTPException(status_code=401, detail="authentication_required")
    return actor


# ---- 頻度制限（層3） --------------------------------------------------------
class SlidingWindowLimiter:
    """会員ごとのスライディングウィンドウ（1プロセス内のメモリ）。

    所有者の確認より前に数えるので、404 で拒否した要求（他人・存在しない識別子）も数える。
    頻度超過で 429 を返した要求は数えない（窓は許可・拒否を問わず通した要求だけで埋まる）。
    """

    def __init__(self, limit: int, window_seconds: float) -> None:
        self.limit = limit
        self.window = window_seconds
        self._hits: dict[int, collections.deque] = collections.defaultdict(collections.deque)
        self._lock = threading.Lock()

    def allow(self, key: int) -> bool:
        now = time.monotonic()
        with self._lock:
            hits = self._hits[key]
            while hits and now - hits[0] >= self.window:
                hits.popleft()
            if len(hits) >= self.limit:
                return False
            hits.append(now)
            return True


read_limiter = SlidingWindowLimiter(READ_LIMIT, READ_WINDOW_SECONDS)


# ---- 記録（層4） ------------------------------------------------------------
def record_access(actor_member_id: int | None, endpoint_kind: str, target_ref: str,
                  decision: str, http_status: int) -> None:
    """誰が・どの対象に・どう判定したかだけを書く（個人情報の中身やトークンは書かない）。"""
    with connect() as conn:
        conn.execute(
            "INSERT INTO lab_access_events (actor_member_id, endpoint_kind, target_ref, decision, http_status) "
            "VALUES (%s, %s, %s, %s, %s)",
            (actor_member_id, endpoint_kind, target_ref, decision, http_status),
        )


# ---- 所有者の確認（層1・層2） ----------------------------------------------
def owned_member(actor: dict, member_id: int, portal: str) -> dict | None:
    """ログイン中の会員本人で、かつ指定したサービス（portal）の会員のときだけ返す。"""
    if actor["member_id"] != member_id or actor["portal"] != portal:
        return None
    with connect() as conn:
        return conn.execute(
            f"SELECT {MEMBER_COLUMNS} FROM lab_members WHERE member_id = %s AND portal = %s",
            (member_id, portal),
        ).fetchone()


def owned_reservation(actor: dict, reservation_id: int, portal: str) -> dict | None:
    with connect() as conn:
        return conn.execute(
            "SELECT r.reservation_id, r.portal, r.menu_code, r.menu_title, r.slot_at, "
            "r.member_id, m.full_name, m.full_name_kana, m.email, m.phone "
            "FROM lab_reservations r JOIN lab_members m ON m.member_id = r.member_id "
            "WHERE r.reservation_id = %s AND r.member_id = %s AND r.portal = %s",
            (reservation_id, actor["member_id"], portal),
        ).fetchone()


def guarded_read(request: Request, endpoint_kind: str, target_ref: str,
                 load: Callable[[dict], dict | None]) -> dict:
    """個人情報を読み込む要求の共通の入口（認証 → 頻度制限 → 所有者の確認 → 記録）。"""
    actor = authenticate(request)
    if actor is None:
        record_access(None, endpoint_kind, target_ref, "denied_unauthenticated", 401)
        raise HTTPException(status_code=401, detail="authentication_required")
    actor_id = actor["member_id"]
    if not read_limiter.allow(actor_id):
        record_access(actor_id, endpoint_kind, target_ref, "denied_rate_limited", 429)
        raise HTTPException(status_code=429, detail="rate_limited",
                            headers={"Retry-After": str(READ_WINDOW_SECONDS)})
    obj = load(actor)
    if obj is None:
        # 他人の情報と存在しない識別子を同じ応答にする（存在の有無を教えない）
        record_access(actor_id, endpoint_kind, target_ref, "denied_not_owner_or_missing", 404)
        raise HTTPException(status_code=404, detail="not_found")
    record_access(actor_id, endpoint_kind, target_ref, "allowed", 200)
    return obj


def list_reservations_of(member_id: int) -> list[dict]:
    with connect() as conn:
        return conn.execute(
            "SELECT reservation_id, portal, menu_code, menu_title, slot_at "
            "FROM lab_reservations WHERE member_id = %s ORDER BY reservation_id",
            (member_id,),
        ).fetchall()
