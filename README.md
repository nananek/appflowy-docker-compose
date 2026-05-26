# AppFlowy Cloud セルフホスト (Tailscale)

[AppFlowy Cloud](https://github.com/AppFlowy-IO/AppFlowy-Cloud) を Tailscale tailnet
内だけで使う前提のセルフホスト構成。外部公開ポートゼロ、TLS 終端は Tailscale serve、
PostgreSQL / Valkey は TCP 完全遮断で Unix Domain Socket のみ。

## 構成

```
インターネット
  │ HTTPS (Tailscale が TLS 終端 / 証明書自動)
  ▼
[tailscale コンテナ + nginx (service:tailscale で netns 継承)]
  │
  ├─ /              → appflowy_web:80     (SPA / Web UI)
  ├─ /api, /ws, /ai → appflowy_cloud:8000 (Rust 本体 + WebSocket)
  ├─ /gotrue/       → gotrue:9999         (認証)
  └─ /console       → admin コンソール (appflowy_cloud 同居)

[internal bridge ネット]
  appflowy_cloud / gotrue / appflowy_web / versitygw

[network_mode: "none" / UDS のみ]
  postgres (pgvector/pg18) → pg_sock named volume
  valkey                   → valkey_sock named volume
```

| サービス | イメージ | 役割 |
|---|---|---|
| tailscale | `tailscale/tailscale:latest` | VPN + TLS 終端 + 証明書 |
| nginx | `nginx:alpine` | リバプロ (パス分岐) |
| appflowy_cloud | `appflowyinc/appflowy_cloud:latest` | API + WebSocket (Rust/actix) |
| appflowy_web | `appflowyinc/appflowy_web:latest` | Web UI (SPA) |
| gotrue | `appflowyinc/gotrue:latest` | 認証 (Supabase auth fork) |
| postgres | `pgvector/pgvector:pg18` | DB + ベクター拡張 |
| valkey | `valkey/valkey:8-alpine` | キャッシュ / Pub-Sub |
| versitygw | `ghcr.io/versity/versitygw:latest` | S3 互換オブジェクトストア (POSIX backend + xattr) |

## セットアップ手順

```bash
# 1. 秘密値を埋めた .env を用意
cp .env.example .env
$EDITOR .env  # CHANGE_ME_ を全て実値に置換
# JWT secret 生成例: openssl rand -hex 32

# 2. データディレクトリ作成
mkdir -p volumes/{postgres,valkey,tailscale} \
         volumes/versitygw/{s3,versioning,iam}

# 3. tailscale だけ先に上げて認証
docker compose up -d tailscale
docker compose exec tailscale tailscale up
# → 表示された URL をブラウザで承認
# → tailnet 内の MagicDNS FQDN (例: appflowy.tail-xxxxx.ts.net) を控える

# 4. .env の APPFLOWY_BASE_URL / APPFLOWY_WS_BASE_URL を実 FQDN に更新
$EDITOR .env

# 5. 残りを起動
docker compose up -d
```

iPhone/Mac アプリ: Settings → Cloud Server → **Self-hosted** → `APPFLOWY_BASE_URL` の値。
ブラウザ: `APPFLOWY_BASE_URL` を直接開く。

## 初回ユーザー作成

`.env` の `GOTRUE_ADMIN_EMAIL/PASSWORD` で作られる admin user は
`is_system_admin: true` が付き、**AppFlowy クライアント (アプリ / Web UI) ではログイン不可**。
admin コンソール (`/console`) 専用。

通常ユーザー (アプリ用) を別途作る必要がある:

```bash
# SQL 直接 INSERT (signup 開放したくないので)
docker compose exec -T postgres psql -U appflowy -h /var/run/postgresql -d appflowy <<SQL
CREATE EXTENSION IF NOT EXISTS pgcrypto;

INSERT INTO auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data,
  confirmation_token, recovery_token, email_change_token_new, email_change,
  phone_change, phone_change_token, email_change_token_current, reauthentication_token,
  created_at, updated_at
) VALUES (
  gen_random_uuid(), '00000000-0000-0000-0000-000000000000',
  '',                         -- ⚠ aud は '' 必須 ('authenticated' だと signin 失敗)
  'authenticated',
  'you@example.com',
  crypt('your-password', gen_salt('bf', 10)),
  now(), '{}'::jsonb, '{"email_verified": true}'::jsonb,
  '', '', '', '', '', '', '', '',    -- ⚠ NULL 不可、空文字で埋める
  now(), now()
);

INSERT INTO auth.identities (
  id, user_id, identity_data, provider, provider_id,
  last_sign_in_at, created_at, updated_at
)
SELECT
  gen_random_uuid(), id,
  jsonb_build_object('sub', id::text, 'email', email, 'email_verified', true),
  'email', id::text,
  now(),                    -- ⚠ NULL だと appflowy_cloud の deserialize が落ちる
  now(), now()
FROM auth.users WHERE email = 'you@example.com';
SQL
```

## 構成上の落とし穴 (memo)

このスタックを組むときに踏んだ罠 (将来の自分または読者へ):

### 1. pg18+ のマウントレイアウト

pg17 以前と異なり、`./volumes/postgres:/var/lib/postgresql/data` ではなく親
`./volumes/postgres:/var/lib/postgresql` を mount する。
pg18 はメジャーバージョンサブディレクトリ (`data/18/`) 構成に変わったため。

### 2. GoTrue の `search_path`

GoTrue は migration を `auth` schema に作るが、`admin createuser` は非修飾名
(`identities` 等) でテーブルを引く。**postgres ロール側で search_path 設定が必須**:

```sql
-- postgres/init/01_search_path.sql で初回起動時に流す
ALTER USER appflowy SET search_path = public, auth;
```

(`?search_path=...` を DATABASE_URL に付けても lib/pq は認識しない)

### 3. Rust sqlx の UDS URL

`postgresql://user:pass@/db?host=/var/run/postgresql` (空ホスト + ?host=) 形式は
psycopg/lib/pq では動くが、sqlx (Rust) は **`empty host`** で拒否する。
sqlx には socket path を percent-encode して host 部に直接入れる:

```
postgresql://user:pass@%2Fvar%2Frun%2Fpostgresql/dbname
```

同じスタックで GoTrue (Go) と AppFlowy Cloud (Rust) を併用する場合、
URL 形式はサービスごとに分ける。

### 4. auth.users 直接 INSERT の罠 (上記 SQL 参照)

- `aud=''` 必須 (`'authenticated'` だと invalid_credentials)
- string カラム (`confirmation_token` 等) を NULL のままにすると Go scan が落ちる → `''` で埋める
- ただし `phone` は unique 制約があるため NULL のままに
- `auth.identities.last_sign_in_at` は NULL 不可 (appflowy_cloud 側)

### 5. tailscale-serve.json は `${TS_CERT_DOMAIN}` 使用

ホスト名ハードコード不要。tailscale 自身が起動時に MagicDNS FQDN へ展開する。

## オペレーション

```bash
# ステータス
docker compose ps

# ログ追従
docker compose logs -f appflowy_cloud

# postgres に UDS 経由で psql
docker compose exec postgres psql -U appflowy -h /var/run/postgresql appflowy

# valkey に UDS 経由
docker compose exec valkey valkey-cli -s /var/run/valkey/valkey.sock

# tailscale 状態
docker compose exec tailscale tailscale status

# 全停止 (データ保持)
docker compose down

# postgres データ初期化 (data dir は root 所有なので Docker 経由で削除)
docker run --rm -v "$(pwd)/volumes/postgres:/data" alpine sh -c 'rm -rf /data/* /data/.[!.]*'
```

## ディレクトリ構成

```
.
├── docker-compose.yml
├── .env(.example)
├── nginx/nginx.conf            # /, /api, /ws, /ai, /gotrue 振り分け
├── tailscale-serve.json        # 443/HTTPS → 127.0.0.1:80
├── postgres/init/              # /docker-entrypoint-initdb.d/ に bind mount
│   └── 01_search_path.sql
└── volumes/                    # (gitignore) 永続データ
    ├── postgres/
    ├── valkey/
    ├── tailscale/
    └── versitygw/{s3,versioning,iam}/
```

## 動作確認

```bash
# 外部 (tailnet 上の別デバイスから)
curl -I https://${APPFLOWY_FQDN}/                # 200 (Web UI)
curl -I https://${APPFLOWY_FQDN}/api/health      # 200
curl -I https://${APPFLOWY_FQDN}/gotrue/health   # 200

# ports 公開ゼロ
docker compose ps --format json | jq -r '.[] | .Publishers'  # 全て [] であること
```
