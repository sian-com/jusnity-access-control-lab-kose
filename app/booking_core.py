"""予約ポータルの共通部品（本体の予約サービスと姉妹予約サービスの両方が使う）。

教材用に創作した最小構成。架空データのみを扱う。
"""
import os

import psycopg
from fastapi import HTTPException, Request
from psycopg.rows import dict_row

DATABASE_URL = os.environ["DATABASE_URL"]

MEMBER_COLUMNS = (
    "member_id, portal, full_name, full_name_kana, email, phone, "
    "postal_code, address, birth_date, gender"
)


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


def require_actor(request: Request) -> dict:
    """ログイン中の会員（member_id と portal）を返す。ログインしていなければ 401。"""
    token = bearer_token(request)
    if token:
        with connect() as conn:
            row = conn.execute(
                "SELECT m.member_id, m.portal FROM lab_sessions s "
                "JOIN lab_members m ON m.member_id = s.member_id WHERE s.token = %s",
                (token,),
            ).fetchone()
        if row:
            return row
    raise HTTPException(status_code=401, detail="authentication_required")


def fetch_member(member_id: int) -> dict | None:
    with connect() as conn:
        return conn.execute(
            f"SELECT {MEMBER_COLUMNS} FROM lab_members WHERE member_id = %s", (member_id,)
        ).fetchone()


def fetch_reservation(reservation_id: int) -> dict | None:
    with connect() as conn:
        return conn.execute(
            "SELECT r.reservation_id, r.portal, r.menu_code, r.menu_title, r.slot_at, "
            "r.member_id, m.full_name, m.full_name_kana, m.email, m.phone "
            "FROM lab_reservations r JOIN lab_members m ON m.member_id = r.member_id "
            "WHERE r.reservation_id = %s",
            (reservation_id,),
        ).fetchone()


def list_reservations_of(member_id: int) -> list[dict]:
    with connect() as conn:
        return conn.execute(
            "SELECT reservation_id, portal, menu_code, menu_title, slot_at "
            "FROM lab_reservations WHERE member_id = %s ORDER BY reservation_id",
            (member_id,),
        ).fetchall()
