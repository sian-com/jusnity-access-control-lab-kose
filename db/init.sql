-- 教材用の予約ポータルのデータベース（架空データのみ。実在の人物・企業・サービスとは無関係）
-- 会員の個人情報は7項目（氏名（漢字・カナ）、メールアドレス、電話番号、郵便番号、住所、生年月日、性別）。
-- パスワードとクレジットカード情報は持たない。

CREATE TABLE lab_members (
    member_id      INTEGER PRIMARY KEY,
    portal         TEXT NOT NULL CHECK (portal IN ('main', 'partner')),
    full_name      TEXT NOT NULL,
    full_name_kana TEXT NOT NULL,
    email          TEXT NOT NULL,
    phone          TEXT NOT NULL,
    postal_code    TEXT NOT NULL,
    address        TEXT NOT NULL,
    birth_date     DATE NOT NULL,
    gender         TEXT NOT NULL
);

-- 教材用の固定ログイン（Bearer トークン）。実在の認証情報ではない
CREATE TABLE lab_sessions (
    token     TEXT PRIMARY KEY,
    member_id INTEGER NOT NULL REFERENCES lab_members (member_id)
);

CREATE TABLE lab_reservations (
    reservation_id INTEGER PRIMARY KEY,
    member_id      INTEGER NOT NULL REFERENCES lab_members (member_id),
    portal         TEXT NOT NULL CHECK (portal IN ('main', 'partner')),
    menu_code      TEXT NOT NULL,
    menu_title     TEXT NOT NULL,
    slot_at        TIMESTAMPTZ NOT NULL
);

-- 読み込みの記録を置くための表（アプリが書き込むかどうかはブランチによる）
CREATE TABLE lab_access_events (
    event_id        BIGSERIAL PRIMARY KEY,
    occurred_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    actor_member_id INTEGER,
    endpoint_kind   TEXT NOT NULL,
    target_ref      TEXT NOT NULL,
    decision        TEXT NOT NULL,
    http_status     INTEGER NOT NULL
);

INSERT INTO lab_members VALUES
    (1001, 'main',    '山田 太郎', 'ヤマダ タロウ',   'taro.yamada@example.invalid',     '090-0000-0011', '100-0011', '東京都サンプル区一丁目1-11', '1990-04-01', '男性'),
    (1002, 'main',    '佐藤 花子', 'サトウ ハナコ',   'hanako.sato@example.invalid',     '090-0000-0012', '100-0012', '東京都サンプル区二丁目2-12', '1992-08-15', '女性'),
    (1003, 'main',    '鈴木 一郎', 'スズキ イチロウ', 'ichiro.suzuki@example.invalid',   '090-0000-0013', '100-0013', '東京都サンプル区三丁目3-13', '1988-11-30', '男性'),
    (1004, 'main',    '高橋 美咲', 'タカハシ ミサキ', 'misaki.takahashi@example.invalid', '090-0000-0014', '100-0014', '東京都サンプル区四丁目4-14', '1995-02-20', '女性'),
    (1005, 'main',    '伊藤 健',   'イトウ ケン',     'ken.ito@example.invalid',         '090-0000-0015', '100-0015', '東京都サンプル区五丁目5-15', '1985-06-09', '男性'),
    (1006, 'main',    '小林 由美', 'コバヤシ ユミ',   'yumi.kobayashi@example.invalid',  '090-0000-0016', '100-0016', '東京都サンプル区六丁目6-16', '1999-12-03', '女性'),
    (2001, 'partner', '渡辺 健太', 'ワタナベ ケンタ', 'kenta.watanabe@example.invalid',  '090-0000-0021', '100-0021', '東京都サンプル区七丁目7-21', '1991-07-07', '男性'),
    (2002, 'partner', '中村 彩',   'ナカムラ アヤ',   'aya.nakamura@example.invalid',    '090-0000-0022', '100-0022', '東京都サンプル区八丁目8-22', '1993-03-14', '女性'),
    (2003, 'partner', '加藤 翔',   'カトウ ショウ',   'sho.kato@example.invalid',        '090-0000-0023', '100-0023', '東京都サンプル区九丁目9-23', '1997-10-21', '男性');

INSERT INTO lab_sessions VALUES
    ('demo_tok_1001', 1001), ('demo_tok_1002', 1002), ('demo_tok_1003', 1003),
    ('demo_tok_1004', 1004), ('demo_tok_1005', 1005), ('demo_tok_1006', 1006),
    ('demo_tok_2001', 2001), ('demo_tok_2002', 2002), ('demo_tok_2003', 2003);

INSERT INTO lab_reservations VALUES
    (5001, 1001, 'main',    'trial_a',  '体験メニューA（デモ）', '2026-12-20 10:00+09'),
    (5002, 1002, 'main',    'lesson_b', 'レッスンB（デモ）',     '2026-12-20 11:00+09'),
    (5003, 1003, 'main',    'trial_c',  '体験メニューC（デモ）', '2026-12-21 13:00+09'),
    (5004, 2001, 'partner', 'lesson_p', 'レッスンP（デモ）',     '2026-12-22 15:00+09'),
    (5005, 2002, 'partner', 'lesson_p', 'レッスンP（デモ）',     '2026-12-22 16:00+09');

-- アプリ接続ロール（スーパーユーザーではない）
CREATE ROLE lab_app LOGIN PASSWORD 'lab_app_demo_pass';
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO lab_app;
GRANT SELECT ON lab_members, lab_sessions, lab_reservations TO lab_app;
GRANT INSERT ON lab_access_events TO lab_app;
GRANT USAGE ON SEQUENCE lab_access_events_event_id_seq TO lab_app;

-- 検知（solution で追加）：直近5分の読み込みの記録から、拒否が3回以上あった会員か、
-- 5種類以上の対象を読みにいった会員を「不審な読み手」として挙げる（運用者が postgres で参照する）
CREATE VIEW lab_reader_alerts AS
SELECT actor_member_id,
       count(*) FILTER (WHERE decision LIKE 'denied%')  AS denied_count,
       count(DISTINCT target_ref)                       AS distinct_targets,
       count(*) FILTER (WHERE decision = 'denied_rate_limited') AS rate_limited_count,
       min(occurred_at) AS first_seen,
       max(occurred_at) AS last_seen
FROM lab_access_events
WHERE actor_member_id IS NOT NULL
  AND occurred_at > now() - interval '5 minutes'
GROUP BY actor_member_id
HAVING count(*) FILTER (WHERE decision LIKE 'denied%') >= 3
    OR count(DISTINCT target_ref) >= 5;
