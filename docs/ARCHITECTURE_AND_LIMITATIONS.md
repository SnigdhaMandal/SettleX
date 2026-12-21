# Architecture Assumptions and Known Limitations

## Architecture Summary

SettleX uses:

- Next.js + TypeScript frontend
- Next.js route handlers (`/api/auth/*`) for SEP-10 style wallet authentication
- Supabase for app data via authenticated Next.js REST proxy; visible-page
  expense/trip sync uses polling
- Stellar payment operations for value transfer
- Soroban settlement contract for immutable payment recording. It is the only
  contract: `record_payment` is a pure ledger write that makes no
  cross-contract call and moves no value. The former pool contract was never
  invoked by `record_payment` and was removed in Issue #178.

## Key Assumptions

- Users operate on Stellar testnet, not mainnet.
- Wallet extensions (Freighter, xBull, Lobstr) are available client-side.
- Supabase anon key is safe with proper RLS policies. It carries no identity of
  its own: RLS authorizes on the `wallet_address` claim of a JWT that
  `/api/auth/verify` signs with `SUPABASE_JWT_SECRET`, and that secret is only
  ever read server-side.
- `SUPABASE_JWT_SECRET` (and `AUTH_CHALLENGE_SECRET`, when set) are configured
  as server-only environment variables. Prefixing either with `NEXT_PUBLIC_`
  would let any visitor mint a token for any wallet.
- Contract IDs in env/docs are synchronized with deployed testnet contracts.

## Authentication Model

- A wallet proves key ownership by signing a server-issued challenge
  transaction built with sequence number 0, which the network can never accept.
- The challenge nonce is bound to the wallet and an expiry by an HMAC, so the
  handshake needs no shared session store. Single use is enforced separately in
  Postgres (`auth_nonces`) so the guard holds across serverless instances.
- The auth routes are rate limited through a shared Postgres window
  (`auth_rate_limits`), so the configured 30 requests/minute is the real limit
  rather than 30 per running instance.
- On success the server mints a Supabase JWT carrying `wallet_address`. Every
  RLS policy reads it through `public.settlex_wallet()`; requests without a
  valid token match no rows.
- The JWT is stored only in a `HttpOnly`, `SameSite=Lax` cookie and is never
  returned to client JavaScript or stored in `localStorage`. Supabase REST calls
  pass through `/api/supabase/*`, which validates the cookie and forwards the
  JWT to PostgREST. Session metadata (wallet and expiry) is held in memory for
  UI state; the cookie lasts 1 hour by default
  (`AUTH_SESSION_TTL_SECONDS`, capped at 12 hours). Renewing requires wallet
  confirmation (SEP-10 challenge signing), with a visible prompt before expiry.
- **No Silent Re-signing (SX-038):** SettleX explicitly rejects silent session re-signing.
  Automatic or silent cryptographic signing without active user intent is considered an anti-pattern
  in non-custodial Web3 security. When an active session token nears expiry, SettleX displays an in-app
  expiration warning banner (`SessionExpiryBanner`) and requires explicit user interaction and wallet
  confirmation (re-signing a SEP-0010 challenge via Freighter) to issue a new session token.
- Expense and trip changes are polled every five seconds while the page is
  visible. Supabase Realtime WebSockets require a JWT in browser JavaScript, so
  they are intentionally not used with the HttpOnly-cookie model. Polling is
  less immediate and generates periodic requests, in exchange for preventing
  JavaScript from extracting the bearer token. HttpOnly does not stop an active
  XSS from making authenticated requests through the page.
- Every token carries a `jti`. Signing out writes that id to
  `public.revoked_tokens`, and `settlex_wallet()` — the one function every RLS
  policy resolves identity through — returns NULL for a revoked token, so it
  matches no row on any table. "Sign out everywhere" writes a wallet-wide
  tombstone that denies every token issued at or before that moment.

## Trip Settlement Model (Issue #203)

- Direct share payments mark one share paid through `mark_share_paid`.
- Settle-up transfers pay a **net** amount, which does not line up with whole
  shares. Each one is recorded as its own `trip_settlements` row (from, to,
  amount, tx_hash) through the `record_trip_settlement` RPC. Only the sending
  member can record it, and a transaction hash can back either one settlement
  or one share payment, never both.
- A member's trip balance is `owed - paid shares - settlements`
  (`lib/settlement/netBalance.ts`). Paying every suggested transfer brings
  every balance to zero, so the trip shows "All settled up".
- Shares are never marked paid by a settlement. An unpaid share the netting
  covers shows "Settled via net transfer" (or "Offset by netting" when debts
  cancelled exactly) and offers no Pay button.
- Each settlement also gets one on-chain receipt for the exact net amount,
  under the contract `expense_id` `stl-<tx hash prefix>`.
- `trips.settled` is unchanged: the database still only allows settling a
  trip once every linked expense's shares are marked paid.

## Known Limitations

- Project is testnet-oriented; mainnet operational controls are not included.
- README still needs one explicit phone viewport screenshot for final checklist completeness.
- CI merge protection enforcement is a GitHub repository setting and must be enabled manually in repo settings.
- Wallet UX depends on extension behavior and user approval flow, including the
  one-per-session signature that establishes an authenticated session.
- **Serverless replay and rate-limit state — conditionally mitigated.** The
  durable mitigation is implemented by the `auth_nonces` and
  `auth_rate_limits` tables/RPCs in `supabase-setup.sql`, but it is active only
  when that schema is deployed and `SUPABASE_SERVICE_ROLE_KEY` is configured.
  Without both, the guards fall back to process memory: a captured challenge
  can be replayed against a sibling instance for the rest of the 60-second
  challenge TTL, and the effective limit becomes 30 requests/minute times the
  instance count. Treat the service-role key and current schema as required for
  every multi-instance/serverless deployment; the in-memory path is suitable
  only for local or single-process use.
- If the shared store is configured but unreachable, the replay guard fails
  closed: `/api/auth/verify` returns 503 rather than minting a token it cannot
  prove is single-use. The rate limiter deliberately falls back to its local
  window so a database outage does not block every sign-in. That fallback is
  weaker across instances. Client IP rate limiting uses platform-provided IPs
  (`request.ip` / `x-real-ip` or the last reverse proxy hop) alongside per-wallet
  rate limits on challenge and verify, but application-level throttling is not a
  substitute for an edge/WAF rate limit (e.g., Cloudflare WAF, AWS WAF, or Vercel
  Firewall) in front of the deployment to mitigate distributed floods.
- **Token revocation — conditionally mitigated.** Current schema and route code
  maintain `revoked_tokens` and `revoked_wallets`, and `settlex_wallet()` denies
  revoked JWTs. This depends on the same service-role configuration and current
  `supabase-setup.sql`; without them server-side sign-out returns 503 and a
  leaked bearer token remains valid until expiry. Keep
  `AUTH_SESSION_TTL_SECONDS` short enough for that residual risk.
- **RLS has no column-level protection by itself — mitigated by database
  triggers, but deployment-dependent.** The expense and trip UPDATE policies
  intentionally authorize a member at row level. The current schema adds
  `validate_expense_update`, `validate_trip_update`, and
  `validate_user_update` `BEFORE UPDATE` triggers: creator/identity fields are
  immutable, non-creators cannot change membership or split metadata, and a
  member can only mark their own share paid with a transaction hash. These
  checks exist only after the latest `supabase-setup.sql` has been applied;
  older deployments that have only the RLS policies still allow an authorized
  member to rewrite every column in the row. Schema version checks and RLS/
  trigger breach tests are therefore required before production use.
- Some screenshots in README are desktop captures; mobile screenshots should be added for evaluator clarity.
- **No Pool Contract or Pool Withdraw (SX-018):** Legacy architectural drafts envisioned
  an inter-contract withdrawal from a pool contract when `record_payment` was invoked. In reality,
  `record_payment` never called a pool contract, and the separate pool crate was removed in
  Issue #178. SettleX does not custody tokens or withdraw from a liquidity pool; payments are
  settled directly peer-to-peer on Horizon, and `record_payment` acts solely as an on-chain receipt log.
- No contract custodies or transfers XLM/tokens. The value transfer is the Horizon payment alone; the contract only records its hash.
- `record_payment` stores the provided `payer`, `amount` and `tx_hash` without
  verifying any of them against Horizon. With no attestor configured the record
  is **self-attested** — it proves a member wrote a string, nothing more — and
  every such record carries `attested: false` so consumers cannot mistake it for
  proof. Do not present self-attested records as evidence of payment; the
  Stellar transaction on the explorer is the evidence.
- Setting an attestor (`set_attestor`) makes a co-signature mandatory on every
  `record_payment`, and marks the resulting records `attested: true`. This is
  the on-chain half of real verification: the off-chain verifier that checks the
  Horizon transaction (payer, destination, amount, memo) before co-signing is
  **not implemented** — until it is deployed and configured, all records remain
  self-attested.
- `clear_paid` is an admin-gated escape hatch for the `ExpensePaid` flag. Without
  it, a bogus or mistaken record permanently blocks the legitimate one for that
  `(expense_id, member)` pair. It clears the flag only; the original entry stays
  in the trip's payment history so the audit trail is not rewritten.
- Each transaction hash is reserved across the entire settlement contract,
  including after `clear_paid`. Its persistent marker follows the payment's
  30-day renewal threshold and 365-day target. After an upgrade, run
  `extend_trip` through every page of every existing trip before resuming
  payment submissions. This backfills indexed receipts only. Older vector-only
  records need a separate migration. Until backfilled, historical hashes can
  be reused. Without an attestor, a member can reserve an unverified hash.
- `get_payments` and `is_paid` are pure reads. Their Soroban RPC simulations do
  not commit storage writes, so they do not extend TTLs. A keeper or participant
  must submit the permissionless `extend_trip(trip_id, payment_offset,
  expense_offset, limit)` function as a real transaction, repeating with its
  returned cursors until both are `None`. If data has already archived, the
  transaction must include the relevant archived footprint so Soroban can
  restore it before the TTL bump.

## Operational Constraints

- Any contract redeployment changes contract ID and requires env + README updates.
- Incorrect wallet/account setup can block end-to-end payment tests.
- Supabase configuration errors can affect sync behavior even if chain operations work.

## Dependency Security and Accepted Risks (SX-081)

- **Next.js 14.2.35 Upgrade**: Next.js is upgraded from `14.2.5` to `^14.2.35` (aligned with `eslint-config-next: ^14.2.35`). This directly patches the critical Next.js middleware authorization-bypass vulnerability (`x-middleware-subrequest`, GHSA-f82v-jwr5-mffw, fixed in 14.2.25) crucial for `middleware.ts` CSP nonce generation, as well as multiple cache-poisoning and DoS advisories. A future migration to Next.js 15+ is planned.
- **Transitive Security Overrides**: Sub-dependency patches were applied via `package.json` overrides for `postcss` (`^8.5.33`), `nanoid` (`^3.3.20`), `browserslist` (`^4.29.6`), `follow-redirects` (`^1.16.3`), and `source-map-js` (`^1.2.3`).
- **Accepted Risk — `toml` (via `@stellar/stellar-sdk`)**: Upstream `@stellar/stellar-sdk` depends on `toml` for parsing Stellar.toml federation files. SettleX does not parse untrusted user-supplied TOML documents, making this low operational risk until `@stellar/stellar-sdk` migrates upstream.
- **Accepted Risk — `zod`, `uuid`, `elliptic`, `stream-json` (via `@creit.tech/stellar-wallets-kit`)**: Transitive dependencies of `@creit.tech/stellar-wallets-kit` and its wallet adapters (`@reown/appkit`, `@hot-wallet/sdk`). Upstream breaking releases are incompatible with current multi-wallet integrations. None of the vulnerable vector paths are exposed to external untrusted web inputs.
- **Dependabot Automation (SX-081)**: Automated dependency tracking is configured via `.github/dependabot.yml` with daily package updates and security alerts.

## Recommended Future Improvements

- Add automated e2e tests (Playwright) with mobile viewport assertions.
- Add a script to validate README proof links are live.
- Add an automated checklist CI job that verifies required docs/sections exist.
- Move value transfer into the contract (for example a Stellar Asset Contract `transfer` inside `record_payment`) if economic guarantees are needed; until then the contract is a receipt log only.
- Build and deploy the off-chain verifier service that checks Horizon before
  co-signing, then point `set_attestor` at it. The contract-side hook already
  exists; only the service is missing.
- Consider requiring the payer to co-sign `record_payment` as a second source of
  truth. Not done here because the frontend signs with a single wallet, so it
  would break every payment until a co-signature flow is built.
- Add a deployment health check that verifies the shared auth RPCs, revocation
  tables, and column-validation triggers exist before serving production
  traffic.
- Sweep expired `auth_nonces` / `auth_rate_limits` rows on a schedule (pg_cron)
  as well as opportunistically inside the RPCs.
- Prefer narrowly scoped RPCs for member update operations so callers do not
  need broad row-level UPDATE permission; keep the validation triggers as
  defense in depth.
