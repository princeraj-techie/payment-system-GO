# Payment System (Go) — Architecture, Behavior & Engineering Guide

> [!NOTE]
> **Living Technical Reference — Version 2.0**  
> **Module:** `github.com/fiston-user/payments` · **Go:** `1.26.5` (toolchain `go1.27.5`)  
> **Active Services:** `cmd/wallet` (`:8081`) · `cmd/auth` (`:8082`)  
> **Backing Stack:** PostgreSQL 17 · Redis 8 · NATS 2.11 (JetStream)

> [!TIP]
> **Viewing the Styled Preview (Instead of Raw Markdown):**  
> Open this file in your editor and press **`Ctrl+Shift+V`** (full preview) or **`Ctrl+K` then `V`** (side-by-side preview), or click the **Open Preview** icon in the top-right editor tab bar. All callout boxes and diagrams render in color—and you can print/export to PDF from the preview or browser!

---

## Table of Contents

1. [Project Overview & Vision](#1-project-overview--vision)
2. [Quick-Start Commands & Testing Playbook (Windows PowerShell)](#2-quick-start-commands--testing-playbook-windows-powershell)
3. [Repository Layout](#3-repository-layout)
4. [System & Service Architecture](#4-system--service-architecture)
5. [Infrastructure, Build & Developer Tooling](#5-infrastructure-build--developer-tooling)
6. [Database Design: Ledger, Idempotency & Auth](#6-database-design-ledger-idempotency--auth)
7. [Platform Packages (`internal/platform`)](#7-platform-packages-internalplatform)
8. [Auth Service (`internal/auth` & `cmd/auth`)](#8-auth-service-internalauth--cmdauth)
9. [Wallet Service (`internal/wallet` & `cmd/wallet`)](#9-wallet-service-internalwallet--cmdwallet)
10. [End-to-End Request Lifecycles](#10-end-to-end-request-lifecycles)
11. [Design Choices: Why We Use What (Pros & Cons)](#11-design-choices-why-we-use-what-pros--cons)
12. [Go Deep Dive: Pass by Value vs. Pass by Pointer ("Reference")](#12-go-deep-dive-pass-by-value-vs-pass-by-pointer-reference)
13. [Testing Strategy](#13-testing-strategy)
14. [Living Document Changelog](#14-living-document-changelog)

---

## 1. Project Overview & Vision

This project is a **production-oriented, multi-service payment backend written in Go**. It separates shared platform plumbing (`internal/platform`) from bounded domain services (`internal/wallet`, `internal/auth`, and a planned `transfer` service) while enforcing financial and security invariants in PostgreSQL and cryptographic primitives.

| Component | Status | Purpose |
| :--- | :---: | :--- |
| **`wallet` service** (`:8081`) | 🟢 **Implemented** | Owns accounts, customer wallets, derived balances, deposits, **deadlock-safe wallet-to-wallet transfers**, **idempotent money movement**, and the immutable double-entry ledger (`wallet` DB). |
| **`auth` service** (`:8082`) | 🟢 **Implemented** | Owns user registration, Argon2id password hashing, **Ed25519/EdDSA JWT access tokens**, **rotating refresh tokens with reuse revocation**, and `/v1/auth/me` (`auth` DB). |
| **`platform/authn`** | 🟢 **Implemented** | Shared Ed25519 JWT verifier & `Require` middleware so any service can authenticate callers locally using only the public key. |
| **`platform/idempotency` + `redis`** | 🟢 **Implemented** | Postgres-backed idempotency keys (`idempotency_keys`) with atomic transaction completion + optional Redis fast-path cache. |
| **`transfer` service** | 🟡 **DB Provisioned** | Separate `transfer` DB created at Postgres init for future saga/orchestrated multi-step transfers (single-ledger wallet transfers currently live in `wallet`). |
| **NATS JetStream** | 🔵 **Infra Ready** | Provisioned in `docker-compose.yml` (`-js`, `:4222` / `:8222`) for future asynchronous event publishing. |
| **`proto/` directory** | 🟣 **Reserved** | Reserved for future gRPC / Protobuf contracts between services. |

---

## 2. Quick-Start Commands & Testing Playbook (Windows PowerShell)

> [!IMPORTANT]
> **Windows Note:** `make` is not installed in PATH by default on Windows. Below are direct **PowerShell** commands for your installed tools (`go`, `docker`, `migrate`, `air`, `openssl`), alongside the `Makefile` shortcuts for WSL/Linux/macOS.

### 2.1 Start Infrastructure (Docker Desktop + Compose)

```powershell
# 1. Start Docker Desktop if it isn't running yet
& "C:\Users\aisha\AppData\Local\Programs\DockerDesktop\Docker Desktop.exe"

# 2. Verify Docker daemon is ready, then start Postgres 17, Redis 8, and NATS 2.11
docker info
docker compose up -d
docker compose ps
```

### 2.2 Generate Ed25519 Signing Keys (Required for `auth` Service)

The `auth` service signs JWTs with an Ed25519 private key (stored in `secrets/`, which is git-ignored):

```powershell
New-Item -ItemType Directory -Force -Path secrets | Out-Null
openssl genpkey -algorithm ed25519 -out secrets/auth_ed25519.pem
openssl pkey -in secrets/auth_ed25519.pem -pubout -out secrets/auth_ed25519.pub.pem
```

*(With Make: `make keys`.)*

### 2.3 Run Database Migrations (`golang-migrate`)

```powershell
# Wallet service migrations (000001 ledger, 000002 wallets, 000003 idempotency_keys)
migrate -path db/wallet/migrations -database "postgres://payments:payments@localhost:5432/wallet?sslmode=disable" up

# Auth service migrations (000001 users, 000002 refresh_tokens)
migrate -path db/auth/migrations -database "postgres://payments:payments@localhost:5432/auth?sslmode=disable" up

# Check version or roll back 1 migration (replace wallet with auth for auth DB)
migrate -path db/wallet/migrations -database "postgres://payments:payments@localhost:5432/wallet?sslmode=disable" version
migrate -path db/wallet/migrations -database "postgres://payments:payments@localhost:5432/wallet?sslmode=disable" down 1
```

*(With Make: `make migrate-up` for wallet, `make migrate-up SERVICE=auth` for auth, `make migrate-new SERVICE=auth name=...`.)*

### 2.4 Regenerate Type-Safe SQL Code (`sqlc`)

`sqlc.yaml` now generates **both** `internal/wallet/walletdb` and `internal/auth/authdb`:

```powershell
sqlc generate
# Or with Make: make generate
```

### 2.5 Run the Services

#### Wallet Service (`:8081`)

```powershell
$env:WALLET_DATABASE_URL = "postgres://payments:payments@localhost:5432/wallet?sslmode=disable"
$env:WALLET_REDIS_URL    = "redis://localhost:6379/0"   # optional; defaults to localhost:6379/0

# Standard run OR auto-reload with air:
go run ./cmd/wallet
# air
```

#### Auth Service (`:8082`)

```powershell
$env:AUTH_DATABASE_URL     = "postgres://payments:payments@localhost:5432/auth?sslmode=disable"
$env:AUTH_PRIVATE_KEY_FILE = "secrets/auth_ed25519.pem"

go run ./cmd/auth
```

#### Service Configuration Reference

| Service | Variable | Default | Description |
| :--- | :--- | :--- | :--- |
| **Shared** | `APP_ENV` / `LOG_LEVEL` / `LOG_FORMAT` | `development` / `info` / `text` (or `json` in prod) | Shared environment & `slog` options |
| **Wallet** | `WALLET_DATABASE_URL` | *(required)* | Wallet Postgres DSN |
| **Wallet** | `WALLET_REDIS_URL` | `redis://localhost:6379/0` | Redis URL for idempotency fast-path cache |
| **Wallet** | `WALLET_HTTP_ADDR` / `WALLET_SHUTDOWN_TIMEOUT` / `WALLET_DB_MAX_CONNS` | `:8081` / `10s` / `10` | HTTP bind, shutdown grace, pool cap (`1..100`) |
| **Auth** | `AUTH_DATABASE_URL` | *(required)* | Auth Postgres DSN |
| **Auth** | `AUTH_PRIVATE_KEY_FILE` | *(required)* | Path to PKCS #8 Ed25519 private key PEM |
| **Auth** | `AUTH_HTTP_ADDR` / `AUTH_SHUTDOWN_TIMEOUT` / `AUTH_DB_MAX_CONNS` | `:8082` / `10s` / `10` | HTTP bind, shutdown grace, pool cap (`1..100`) |
| **Auth** | `AUTH_ACCESS_TOKEN_TTL` / `AUTH_REFRESH_TOKEN_TTL` | `15m` / `720h` (30d) | Access (`1m..1h`) & Refresh (`> AccessTTL`) TTLs |

### 2.6 Run Tests (Unit & Integration)

```powershell
# 1. Run ALL unit tests (DB integration tests auto-skip without env vars)
go test -count=1 ./...

# 2. Run ALL unit + Postgres integration tests (requires Docker Postgres + migrated wallet & auth DBs)
$env:WALLET_TEST_DATABASE_URL = "postgres://payments:payments@localhost:5432/wallet?sslmode=disable"
$env:AUTH_TEST_DATABASE_URL   = "postgres://payments:payments@localhost:5432/auth?sslmode=disable"
go test -count=1 -v ./...

# 3. Target a specific package or test (e.g., concurrent transfers, idempotency, auth)
go test -count=1 -v ./internal/wallet -run "TestTransfer|TestPostTransaction"
go test -count=1 -v ./internal/auth/...
go test -count=1 -v ./internal/platform/idempotency/...
go test -count=1 -v ./internal/platform/postgres/...
```

> [!WARNING]
> Always include **`-count=1`** so Go does not return cached results when database state changes, and ensure **both** `wallet` and `auth` migrations are applied before running integration tests.

### 2.7 Manual API Smoke Tests (PowerShell)

#### Auth Service (`:8082`)

```powershell
# 1. Register a user (password must be 12..128 characters)
$email = "alice.$(Get-Random)@example.com"
Invoke-RestMethod -Method Post -Uri http://localhost:8082/v1/auth/register `
  -ContentType "application/json" `
  -Body "{`"email`": `"$email`", `"password`": `"correct horse battery staple`"}"

# 2. Login -> returns access_token + refresh_token
$tokens = Invoke-RestMethod -Method Post -Uri http://localhost:8082/v1/auth/login `
  -ContentType "application/json" `
  -Body "{`"email`": `"$email`", `"password`": `"correct horse battery staple`"}"

# 3. Call protected /v1/auth/me with Bearer token
Invoke-RestMethod http://localhost:8082/v1/auth/me `
  -Headers @{ Authorization = "Bearer $($tokens.access_token)" }

# 4. Rotate refresh token
$next = Invoke-RestMethod -Method Post -Uri http://localhost:8082/v1/auth/refresh `
  -ContentType "application/json" `
  -Body "{`"refresh_token`": `"$($tokens.refresh_token)`"}"

# 5. Logout (revokes the token family)
Invoke-RestMethod -Method Post -Uri http://localhost:8082/v1/auth/logout `
  -ContentType "application/json" `
  -Body "{`"refresh_token`": `"$($next.refresh_token)`"}"
```

#### Wallet Service (`:8081`)

> [!IMPORTANT]
> **`Idempotency-Key` Required:** `POST /v1/wallets/{id}/deposits` and `POST /v1/transfers` require an `Idempotency-Key` header (1–255 chars), or they return `400 idempotency_key_required`.

```powershell
# Health & readiness
Invoke-RestMethod http://localhost:8081/healthz
Invoke-RestMethod http://localhost:8081/readyz

# 1. Create two USD wallets (Alice & Bob)
$alice = Invoke-RestMethod -Method Post -Uri http://localhost:8081/v1/wallets `
  -ContentType "application/json" -Body "{`"owner_id`": `"$([guid]::NewGuid())`", `"currency`": `"USD`"}"
$bob = Invoke-RestMethod -Method Post -Uri http://localhost:8081/v1/wallets `
  -ContentType "application/json" -Body "{`"owner_id`": `"$([guid]::NewGuid())`", `"currency`": `"USD`"}"

# 2. Deposit $25.00 (2500 cents) into Alice's wallet with an Idempotency-Key
$depKey = [guid]::NewGuid().ToString()
Invoke-RestMethod -Method Post -Uri "http://localhost:8081/v1/wallets/$($alice.id)/deposits" `
  -Headers @{ "Idempotency-Key" = $depKey } -ContentType "application/json" `
  -Body '{"amount": 2500, "currency": "USD"}'

# Retry with the SAME Idempotency-Key -> replays cached/stored response with Idempotent-Replayed: true
Invoke-WebRequest -Method Post -Uri "http://localhost:8081/v1/wallets/$($alice.id)/deposits" `
  -Headers @{ "Idempotency-Key" = $depKey } -ContentType "application/json" `
  -Body '{"amount": 2500, "currency": "USD"}'

# 3. Transfer $10.00 (1000 cents) from Alice to Bob
Invoke-RestMethod -Method Post -Uri http://localhost:8081/v1/transfers `
  -Headers @{ "Idempotency-Key" = ([guid]::NewGuid().ToString()) } -ContentType "application/json" `
  -Body "{`"from`": `"$($alice.id)`", `"to`": `"$($bob.id)`", `"amount`": 1000, `"currency`": `"USD`"}"

# 4. Check balances & entries
Invoke-RestMethod "http://localhost:8081/v1/wallets/$($alice.id)/balance"
Invoke-RestMethod "http://localhost:8081/v1/wallets/$($bob.id)/balance"
Invoke-RestMethod "http://localhost:8081/v1/wallets/$($alice.id)/entries?limit=10"
```

---

## 3. Repository Layout

```text
Payment-System-GO/
├── cmd/
│   ├── auth/                      # Auth service entrypoint (:8082)
│   │   ├── main.go                # Loads Ed25519 key, Postgres pool, routes, graceful shutdown
│   │   └── config.go              # Auth env vars (DB, key path, access/refresh TTLs)
│   └── wallet/                    # Wallet service entrypoint (:8081)
│       ├── main.go                # Postgres + Redis init, hourly key cleanup, routes, shutdown
│       └── config.go              # Wallet env vars (DB, Redis, HTTP addr, pool size)
├── db/
│   ├── auth/
│   │   ├── migrations/            # 000001_users, 000002_refresh_tokens
│   │   └── queries/               # users.sql, refresh_tokens.sql
│   └── wallet/
│       ├── migrations/            # 000001_init_ledger, 000002_wallets, 000003_idempotency_keys
│       └── queries/               # accounts.sql (incl. LockAccount), ledger.sql
├── deploy/
│   └── postgres/                  # Creates wallet, auth, transfer databases on first boot
├── docs/
│   └── ARCHITECTURE_GUIDE.md      # This living reference guide
├── internal/
│   ├── platform/                  # Shared cross-service infrastructure
│   │   ├── apperr/                # ErrNotFound, ErrConflict, ErrUnauthenticated, ValidationError, RuleError
│   │   ├── authn/                 # Ed25519 JWT Verifier & HTTP Require middleware
│   │   ├── config/                # Accumulating typed env var parser
│   │   ├── httpx/                 # Middleware chain, strict JSON, query parsing, HTTP error mapping
│   │   ├── idempotency/           # Postgres-backed idempotency + Redis fast-path cache + cleanup
│   │   ├── logging/               # Structured slog setup + context attribute injection
│   │   ├── postgres/              # pgxpool setup + Retry() for 40001/40P01 backoff with jitter
│   │   └── redis/                 # Fast-fail go-redis client + slog bridge
│   ├── auth/                      # Auth bounded context
│   │   ├── http.go                # /v1/auth/{register,login,refresh,logout,me}
│   │   ├── service.go             # Register, Login (timing-safe), Refresh (reuse detection), Logout
│   │   ├── password.go            # Argon2id PHC hashing/verification + concurrency semaphore
│   │   ├── tokens.go              # Ed25519 JWT Signer + PEM reader + SHA-256 refresh helpers
│   │   ├── *_test.go              # Password, token forgery, and Postgres session rotation tests
│   │   └── authdb/                # Generated by sqlc
│   └── wallet/                    # Wallet bounded context
│       ├── http.go                # Wallets, deposits, transfers, balances, entries + idempotent() wrapper
│       ├── service.go             # Validation, currency/settlement rules, Transfer, cursor pagination
│       ├── store.go               # Repository + WithTx() + type aliases over walletdb
│       ├── ledger.go              # inTx() (ReadCommitted + Retry) + PostTransaction + insertTransaction
│       ├── transfer.go            # Deadlock-free ordered LockAccount + balance check + ErrInsufficientFunds
│       ├── *_test.go              # Store, HTTP, retry-storm, and concurrent transfer tests
│       └── walletdb/              # Generated by sqlc
├── proto/                         # Reserved for future gRPC definitions
├── docker-compose.yml             # Postgres 17, Redis 8, NATS 2.11
├── Makefile                       # Migrations, sqlc, tests, run-wallet, run-auth, keys
├── sqlc.yaml                      # Multi-service codegen config (walletdb + authdb)
├── .air.toml                      # Live reload for local development
├── go.mod / go.sum                # pgx/v5, google/uuid, golang-jwt/jwt/v5, go-redis/v9, x/crypto
└── .gitignore                     # Ignores bin/ and secrets/
```

---

## 4. System & Service Architecture

Both services share `internal/platform/*` while owning completely isolated databases (`wallet` and `auth`). In `auth`, token signing uses an **asymmetric Ed25519 private key**, while any service can verify tokens locally via `platform/authn` using only the **public key**.

```mermaid
flowchart TD
    Client["HTTP Client"]:::client --> WalletMW["cmd/wallet (:8081) — httpx Chain"]:::entry
    Client --> AuthMW["cmd/auth (:8082) — httpx Chain"]:::entry

    subgraph AuthService["Auth Service"]
        AuthMW --> AuthH["auth.Handler (register, login, refresh, logout, me)"]:::transport
        AuthH -->|"/me protected by"| AuthN["platform/authn.Verifier (Ed25519 Public Key)"]:::platform
        AuthH --> AuthS["auth.Service + Argon2id + Ed25519 Signer"]:::domain
        AuthS --> AuthDB["authdb (sqlc)"]:::data
    end

    subgraph WalletService["Wallet Service"]
        WalletMW --> WalletH["wallet.Handler (wallets, deposits, transfers, balance, entries)"]:::transport
        WalletH -->|"deposits & transfers"| Idemp["platform/idempotency.Store"]:::platform
        Idemp -->|"fast-path cache"| Redis[("Redis 8")]:::infra
        Idemp -->|"single-tx claim & complete"| PGW[("PostgreSQL 17 — wallet DB")]:::db
        WalletH --> WalletS["wallet.Service (WithTx)"]:::domain
        WalletS --> WalletStore["wallet.Store + ledger.go + transfer.go"]:::data
        WalletStore --> WalletDB["walletdb (sqlc)"]:::data
        WalletDB --> PGW
    end

    AuthDB --> PGA[("PostgreSQL 17 — auth DB")]:::db

    classDef client fill:#E0F2FE,stroke:#0284C7,color:#0C4A6E,stroke-width:2px;
    classDef entry fill:#FEF3C7,stroke:#D97706,color:#78350F,stroke-width:2px;
    classDef platform fill:#EDE9FE,stroke:#7C3AED,color:#4C1D95,stroke-width:2px;
    classDef transport fill:#DBEAFE,stroke:#2563EB,color:#1E3A8A,stroke-width:2px;
    classDef domain fill:#D1FAE5,stroke:#059669,color:#064E3B,stroke-width:2px;
    classDef data fill:#FCE7F3,stroke:#DB2777,color:#831843,stroke-width:2px;
    classDef db fill:#F1F5F9,stroke:#334155,color:#0F172A,stroke-width:2px;
    classDef infra fill:#FFE4E6,stroke:#E11D48,color:#881337,stroke-width:2px;
```

---

## 5. Infrastructure, Build & Developer Tooling

- **Docker Compose (`docker-compose.yml`)**:
  - **PostgreSQL 17 (`:5432`)**: First-boot script `./deploy/postgres/01-create-databases.sql` creates `wallet`, `auth`, and `transfer` databases.
  - **Redis 8 (`:6379`)**: Actively used as an optional fast-path response cache for `platform/idempotency`. If Redis goes down, `wallet` logs a warning and falls back to PostgreSQL seamlessly.
  - **NATS 2.11 (`:4222` / `:8222`)**: JetStream enabled (`-js`) for upcoming asynchronous event workflows.
- **`Makefile`**: Now supports multi-service `SERVICE=wallet|auth`, `AUTH_TEST_DATABASE_URL`, `PKGS`/`TESTFLAGS` filtering, `run-auth`, and `keys` (Ed25519 key generation with `umask 077`).
- **`sqlc.yaml`**: Uses a YAML anchor (`&overrides`) to share `uuid`, `*uuid.UUID`, and `time.Time` type mappings across `walletdb` and `authdb`.
- **`.gitignore`**: Ignores `bin/` and `secrets/` so private signing keys are never committed.

---

## 6. Database Design: Ledger, Idempotency & Auth

### 6.1 Wallet Database (`db/wallet/migrations/`)

1. **`accounts`, `transactions`, `entries`, `account_balances` (`000001` & `000002`)**:
   - Double-entry accounting where balances are derived via the `account_balances` view (`SUM` by `normal_balance`), never stored as a mutable column.
   - `DEFERRABLE INITIALLY DEFERRED` triggers verify zero-sum per currency (`SUM(debit) == SUM(credit)`) at `COMMIT`, and `forbid_ledger_changes` prevents `UPDATE`/`DELETE` on `transactions` and `entries`.
   - `000002` adds `kind` (`'wallet' | 'system'`), enforces `(kind = 'wallet') = (owner_id IS NOT NULL)`, seeds `'settlement'` accounts (`EUR`, `GBP`, `JPY`, `USD`), and creates `(account_id, id)` for fast cursor pagination.
   - `accounts.sql` includes `LockAccount` (`SELECT id FROM accounts WHERE id = $1 FOR UPDATE`) to serialize concurrent debits on the same account.
2. **`idempotency_keys` (`000003_idempotency_keys.up.sql`)**:
   - Primary key `(scope, key)` isolates keys per caller.
   - Stores SHA-256 `fingerprint` of `METHOD PATH + canonical JSON body`, `status` (`'in_progress' | 'completed'`), `response_code`, `response_body` (`bytea`), `locked_at` (for 1-minute lease takeover if a worker crashes), and `expires_at` (24-hour TTL, indexed for hourly cleanup).
   - Check constraint `CHECK ((status = 'completed') = (response_code IS NOT NULL AND response_body IS NOT NULL))` guarantees completed keys always hold a replayable response.

### 6.2 Auth Database (`db/auth/migrations/`)

1. **`users` (`000001_users.up.sql`)**:
   - Enables `citext` extension so `Alice@Example.com` and `alice@example.com` resolve to the same unique email.
   - Stores Argon2id hashes in PHC string format (`password_hash`), never plaintext passwords.
2. **`refresh_tokens` (`000002_refresh_tokens.up.sql`)**:
   - Stores `token_hash` (SHA-256 `bytea`, `UNIQUE`) instead of raw refresh tokens—so a database leak exposes zero usable tokens.
   - Tracks `family_id` (login session root), `parent_id` (the token it replaced), `rotated_at`, `revoked_at`, and `expires_at`.
   - `GetRefreshTokenForUpdate` locks the row (`FOR UPDATE`) so concurrent refresh requests serialize cleanly.

---

## 7. Platform Packages (`internal/platform`)

| Package | Key Components | Behavior & Guarantees |
| :--- | :--- | :--- |
| **`apperr`** | `ErrNotFound`, `ErrConflict`, `ErrUnauthenticated`, `ValidationError`, `RuleError` (`NewRule`) | Transport-agnostic errors. `ValidationError` collects multi-field errors (`v.Err()` avoids typed-nil interface traps); `RuleError` carries a stable machine code like `insufficient_funds`. |
| **`authn`** | `Verifier`, `NewVerifier`, `Require`, `UserID`, `KeyID` | Validates `EdDSA`-only JWTs (rejects `alg: none` and `HS256` key-confusion attacks), checks `kid`, `Issuer` (`payments-auth`), `Audience` (`payments-api`), `exp`, `iat` (`30s` leeway), injects `UserID` into context & `logging.With`. |
| **`config`** | `Env`, `Parse[T]` | Accumulates all missing/invalid env vars into one startup error. |
| **`httpx`** | `Chain`, `RequestID`, `AccessLog`, `Recover`, `DecodeJSON`, `WriteJSON`, `HandlerFunc`, `Error`, `NewError` | `classify(err)` maps `*requestError` → `400`/`413`, `*ValidationError` → `422 invalid_input`, `*RuleError` → `422 <rule.Code>`, `ErrNotFound` → `404`, `ErrConflict` → `409`, `ErrUnauthenticated` → `401`, others → `500`. |
| **`idempotency`** | `Store`, `Key`, `NewKey`, `Fingerprint`, `Response`, `Cleanup` | Ensures money-moving operations execute **at most once** per `(scope, key)`. Binds `work(tx)` and `UPDATE idempotency_keys SET status='completed'` inside the **same `ReadCommitted` transaction**, backed by `postgres.Retry`, a 1m abandoned-claim lease, and a 1h Redis cache. |
| **`logging`** | `New`, `With`, `contextHandler` | `slog` text/JSON formatting with automatic context attribute propagation (`request_id`, `user_id`). |
| **`postgres`** | `NewPool`, `Retry` | Tuned `pgxpool` with startup `Ping`; `Retry` retries `40001` (`serialization_failure`) and `40P01` (`deadlock_detected`) up to `MaxAttempts = 5` with exponential backoff + full jitter. |
| **`redis`** | `NewClient` | Fast-fail timeouts (`DialTimeout: 500ms`, `Read/WriteTimeout: 200ms`, `MaxRetries: -1`) because Redis is strictly an optimization cache—never a bottleneck. |

---

## 8. Auth Service (`internal/auth` & `cmd/auth`)

- **Password Hashing (`password.go`)**:
  - Uses **Argon2id** (`64 MiB` memory, `3` passes, `4` threads, 16-byte salt, 32-byte key) encoded in PHC string format so cost parameters can increase later without breaking existing users.
  - Bounds concurrent hashes with `hashSlots = make(chan struct{}, runtime.GOMAXPROCS(0))` (respecting `ctx.Done()`) so a login spike cannot exhaust RAM (`64 MiB × N`).
  - Compares derived keys with `subtle.ConstantTimeCompare`.
- **Token Signing (`tokens.go`)**:
  - Reads PKCS #8 Ed25519 private keys from PEM, signs short-lived JWT access tokens (`EdDSA`, `kid`, `jti`, `iss`, `aud`, `sub`, `iat`, `exp`), and issues 32-byte CSPRNG opaque refresh tokens stored as SHA-256 digests.
- **Session & Security Logic (`service.go`)**:
  - **`Register`**: Validates email via `net/mail.ParseAddress` and password length (`12..128` runes—length over brittle character rules), maps Postgres `23505` to `ErrEmailTaken` (`409`).
  - **`Login`**: When email is missing, still hashes against a startup-generated `dummyHash` so valid vs. non-existent emails take identical time (preventing user enumeration).
  - **`Refresh`**: Locks the token row (`FOR UPDATE`). If valid, marks `rotated_at` and issues a successor in the same `family_id`. **If an already-rotated token is reused**, it assumes theft, revokes the **entire `family_id`**, commits that revocation, logs a warning, and returns `ErrInvalidRefreshToken` (`401`).
  - **`Logout`**: Revokes the entire `family_id` for the given refresh token (`204 No Content`).
- **HTTP Endpoints (`http.go`)**:
  - `POST /v1/auth/register` (`201`)
  - `POST /v1/auth/login` (`200`, `Cache-Control: no-store`)
  - `POST /v1/auth/refresh` (`200`, `Cache-Control: no-store`)
  - `POST /v1/auth/logout` (`204`)
  - `GET /v1/auth/me` (`200`, protected by `verifier.Require`)

---

## 9. Wallet Service (`internal/wallet` & `cmd/wallet`)

- **Deposits & Transfers (`service.go`, `transfer.go`)**:
  - `POST /v1/wallets/{id}/deposits`: Debits `settlement` system account, credits customer wallet.
  - `POST /v1/transfers`: Moves money between two distinct same-currency wallets (`from` → `to`), returning `422 insufficient_funds` (`ErrInsufficientFunds`) if balance is too low.
  - **Deadlock-Free Concurrency (`transfer.go`)**: Locks both accounts via `LockAccount` (`FOR UPDATE`) in **deterministic UUID byte order** (`bytes.Compare(from[:], to[:])`). Because every concurrent transfer locks the lower UUID first, circular lock waits cannot occur.
- **Atomic Idempotency Wiring (`http.go`, `ledger.go`, `store.go`)**:
  - `Handler.idempotent` validates `Idempotency-Key`, computes request fingerprint, and passes `func(tx pgx.Tx)` into `idempotency.Store.Run`.
  - `h.svc.WithTx(tx)` creates a request-scoped `Service` and `Store` bound to `tx` so `s.inTx` joins the idempotency transaction instead of starting a nested one—guaranteeing the **money movement and `idempotency_keys` completion commit or roll back together**.
  - Standalone `s.inTx` calls use `pgx.ReadCommitted` (required so waiting transactions see freshly committed balances after acquiring a `FOR UPDATE` row lock) wrapped in `postgres.Retry`.
  - `caller(r)` currently returns `"anonymous"` until `authn.Verifier` is wired into `wallet` routes.

---

## 10. End-to-End Request Lifecycles

### 10.1 Idempotent Wallet-to-Wallet Transfer (`POST /v1/transfers`)

```mermaid
sequenceDiagram
    autonumber
    participant C as Client
    participant H as wallet.Handler
    participant I as idempotency.Store
    participant R as Redis Cache
    participant S as wallet.Service / Store
    participant PG as Postgres (wallet DB)

    C->>+H: POST /v1/transfers (Idempotency-Key, {from, to, amount, currency})
    H->>H: DecodeJSON + idempotency.NewKey (SHA-256 fingerprint)
    H->>+I: Run(ctx, key, work)
    I->>R: GET idempotency:scope:key
    alt Cache Hit (matching fingerprint)
        R-->>I: Cached Response (Replayed=true)
        I-->>H: Replay stored bytes + Idempotent-Replayed: true
    else Cache Miss or Redis Down
        I->>PG: claim() INSERT ON CONFLICT DO NOTHING / FOR UPDATE
        alt Already Completed in Postgres
            PG-->>I: Stored response_code + response_body
            I->>R: remember() warm Redis cache
            I-->>H: Replay stored bytes + Idempotent-Replayed: true
        else New Claim (in_progress)
            I->>PG: BeginTx(ReadCommitted) inside postgres.Retry
            I->>+S: work(tx) -> svc.WithTx(tx).Transfer(...)
            S->>PG: LockAccount(min(from,to)) then LockAccount(max(from,to)) FOR UPDATE
            S->>PG: GetAccountBalance(from) -> verify >= amount
            S->>PG: INSERT transaction + Debit(from) + Credit(to)
            S-->>-I: idempotency.JSON(201, transferResponse)
            I->>PG: UPDATE idempotency_keys SET status='completed', response=...
            I->>PG: COMMIT (fires check_transaction_balanced trigger)
            I->>R: remember() cache response for 1h
            I-->>-H: 201 Created
        end
    end
    H-->>-C: JSON Response
```

### 10.2 Refresh Token Rotation & Theft Detection (`POST /v1/auth/refresh`)

```mermaid
sequenceDiagram
    autonumber
    participant C as Client / Attacker
    participant S as auth.Service
    participant PG as Postgres (auth DB)

    C->>+S: Refresh(token)
    S->>PG: BEGIN + GetRefreshTokenForUpdate(sha256(token)) FOR UPDATE
    alt Expired or Revoked
        S-->>C: 401 ErrInvalidRefreshToken
    else Already Rotated (Reuse Detected!)
        S->>PG: RevokeFamily(family_id) + COMMIT
        S-->>C: 401 ErrInvalidRefreshToken (entire session family killed)
    else Active Token
        S->>PG: RotateRefreshToken(old.id) + CreateRefreshToken(successor) + COMMIT
        S-->>-C: 200 OK (new Access JWT + new Refresh Token)
    end
```

---

## 11. Design Choices: Why We Use What (Pros & Cons)

| Choice in This Project | Why We Chose It | Advantages | Disadvantages / Trade-offs |
| :--- | :--- | :--- | :--- |
| **Stdlib `net/http` (`ServeMux` + `httpx`)** | Native Go 1.22+ method & `{id}` routing. | Zero framework lock-in, small dependency tree, clean `http.Handler` middleware composition. | Small custom plumbing (`DecodeJSON`, `Chain`, `statusRecorder`). |
| **`pgx/v5` + `sqlc`** over ORMs | Exact control over `FOR UPDATE` row locks, triggers, views, and keyset queries. | Compile-time SQL type safety, near-raw-SQL speed, zero ORM surprises. | Requires `sqlc generate` after SQL changes. |
| **Double-entry ledger + view + `DEFERRABLE` triggers** | Financial accuracy & immutable audit trail. | Impossible for app bugs to create/lose money or alter past entries. | More rows inserted; massive accounts may later need balance snapshots. |
| **Deterministic UUID lock ordering (`LockAccount`)** | Concurrent transfers can overdraw or deadlock without serialization. | Prevents negative balances under concurrency *and* eliminates circular lock deadlocks. | Serializes concurrent transfers touching the same hot account. |
| **Postgres-first Idempotency + Redis Cache** | Redis alone is volatile; Postgres alone adds DB load on fast retries. | Exact-once execution inside the same SQL transaction as money movement; fast Redis replays with graceful fallback if Redis is down. | Requires hourly expired-key cleanup and a 1-minute lease assumption for crashed workers. |
| **Ed25519 (EdDSA) JWTs** over HS256 | Multi-service verification without sharing signing secrets. | Only `auth` holds the private key; `wallet`/`transfer` verify locally using the public key (zero network hop per request). | Cannot immediately revoke an already-issued access token before its short TTL (15m) expires. |
| **Argon2id + `hashSlots` semaphore** | GPU/ASIC resistance without OOM crashes under load. | Memory-hard hashing (64 MiB); bounded concurrency protects server RAM during login bursts. | ~50ms CPU/memory cost per login/register; concurrent logins queue behind `GOMAXPROCS(0)` slots. |
| **Rotating refresh tokens with family revocation** | Detect stolen refresh tokens automatically. | Reuse of any retired token immediately invalidates the entire session family. | A false-positive duplicate request from a buggy client without retry-backoff forces re-login. |

---

## 12. Go Deep Dive: Pass by Value vs. Pass by Pointer ("Reference")

> [!TIP]
> **The Golden Rule of Go:**  
> **Everything in Go is passed by value (copied).** Passing a pointer `*T` copies the 8-byte memory address so caller and callee point to the same underlying struct.

### 12.1 Four-Question Decision Checklist

1. **Does the function/method mutate the caller's struct?** → **Pointer (`*T`)** (`(*ValidationError).Add`, `(*Env).Invalid`, `DecodeJSON(w, r, &req)`).
2. **Does it own shared runtime state, locks, pools, or keys?** → **Always Pointer (`*T`)** (`*pgxpool.Pool`, `*goredis.Client`, `*wallet.Store`, `*wallet.Service`, `*auth.Service`, `*auth.Signer`, `*authn.Verifier`, `*idempotency.Store`, `*slog.Logger`, `*http.Request`).
3. **Is it a slice, map, channel, string, func, or interface?** → **Value (`T`, no `*`)** (`[]Entry`, `[]Posting`, `map[string]string`, `context.Context`, `http.ResponseWriter`, `error`, `pgx.Tx`). Note: `hashSlots = make(chan struct{}, ...)` is a channel, which is already a reference handle!
4. **Is it a pure data DTO / snapshot, or does it represent nullable/optional data?**
   - **DTO / Value Object → Value (`T`)**: `Account`, `Money`, `Transaction`, `Transfer`, `User`, `Tokens`, `idempotency.Key`, `idempotency.Response`, `auth.Params`, `Config`.
   - **Nullable DB column → Pointer (`*T`)**: `OwnerID *uuid.UUID`, `ParentID *uuid.UUID` (`nil` = SQL `NULL`).

> [!CAUTION]
> **The Typed-Nil Interface Trap (`apperr.go`):**  
> Never return a `nil` `*ValidationError` directly as an `error` interface! An interface holding `(type=*ValidationError, value=nil)` evaluates `err != nil` as **`true`**. Always return `v.Err()`, which returns untyped `nil` when empty.

---

## 13. Testing Strategy

| Test File | Kind | What It Verifies |
| :--- | :---: | :--- |
| `internal/platform/config/config_test.go` | 🟢 Unit | Accumulates all missing/invalid env vars into one `Env.Err()`. |
| `internal/platform/httpx/errors_test.go` | 🟢 Unit | Maps `apperr` (`404`, `409`, `401`, `422` `ValidationError` + `RuleError`) and masks `500` details. |
| `internal/platform/httpx/json_test.go` | 🟢 Unit | Strict JSON rules (empty, syntax, type, unknown fields, multi-value, >1 MiB `413`). |
| `internal/platform/httpx/middleware_test.go` | 🟢 Unit | `RequestID` sanitization, `AccessLog` JSON output, `Recover` panics, `Chain` order. |
| `internal/platform/postgres/retry_test.go` | 🟢 Unit | Retries `40001`/`40P01` up to `MaxAttempts = 5`; stops immediately on non-retryable errors. |
| `internal/auth/password_test.go` | 🟢 Unit | Argon2id PHC hashing, unique salts, verification, rejecting non-argon2id hashes. |
| `internal/auth/tokens_test.go` | 🟢 Unit | EdDSA JWT verification + rejects expired, swapped claims, wrong key, `alg: none`, `HS256` key confusion, wrong audience. |
| `internal/auth/service_test.go` | 🔵 Integration | Case-insensitive `citext` login, refresh token rotation, **reuse revocation of stolen family**, isolated sessions, logout. |
| `internal/platform/idempotency/idempotency_test.go` | 🔵 Integration | Exact-once execution, replay, `ErrKeyReused` on fingerprint mismatch, caller scope isolation, key release on failure, `ErrInProgress`. |
| `internal/wallet/store_test.go` | 🔵 Integration | Double-entry `PostTransaction`, derived balances, and **Postgres `23514` rollback on unbalanced entries**. |
| `internal/wallet/transfer_test.go` | 🔵 Integration | **Concurrency stress tests**: 10 simultaneous $5 transfers on a $10 wallet (never overdraws); 200 random concurrent transfers conserving total money. |
| `internal/wallet/http_test.go` | 🔵 Integration | End-to-end HTTP tests for wallets, deposits, transfers, pagination, and **20-request concurrent retry storm** with same `Idempotency-Key`. |

*Integration tests skip gracefully when `WALLET_TEST_DATABASE_URL` / `AUTH_TEST_DATABASE_URL` are unset.*

---

## 14. Living Document Changelog

- **v2.0:** Added full **`auth` service** (`cmd/auth`, `internal/auth`, Argon2id + Ed25519 JWTs + rotating refresh token reuse detection), **`platform/authn`**, **`platform/idempotency` + `platform/redis`** (migration `000003_idempotency_keys`), **`postgres.Retry`**, **`wallet` transfers** (`POST /v1/transfers` with deadlock-safe ordered `FOR UPDATE` locking + `RuleError`), updated PowerShell commands, Mermaid diagrams, trade-offs, and test matrix.
- **v1.1:** Added Windows PowerShell Operations & Testing Playbook, preview/PDF tips, colored Markdown alerts, and color-styled Mermaid diagrams.
- **v1.0:** Initial baseline documenting workspace layout, Docker infra, double-entry ledger schema/triggers, `internal/platform`, `internal/wallet`, `cmd/wallet`, trade-offs, and Go value-vs-pointer guide.
