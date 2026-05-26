-- AppFlowy/GoTrue 用 postgres ロール初期化
-- ============================================================
-- GoTrue は migration を auth schema に作るが、admin createuser など
-- 一部のコードパスは非修飾名 (例: identities) でテーブルを引くため
-- search_path に auth を含めないと "relation does not exist" になる。
-- ロールのデフォルト search_path に auth を追加することで全セッションに適用される。
-- appflowy_cloud 側は af_* テーブルを public に作るので public が前にあって OK。

ALTER USER appflowy SET search_path = public, auth;
