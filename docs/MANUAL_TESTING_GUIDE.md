# Manual Testing Guide

End-to-end checks to run before shipping a build. Automated tests
(`npm test`, `cd contract && cargo test`) cover the pure logic; this covers the
wallet + chain + UI paths a unit test can't.

## Setup
- Wallet extension set to **Testnet**, account funded via
  [Friendbot](https://horizon-testnet.stellar.org/friendbot).
- App running: `npm run dev`.

## 1. Wallet connect (all supported wallets)
For **each** installed wallet (Freighter, xBull, Lobstr, Rabet):
- [ ] Connect opens the chooser and lists the wallet as **Available**.
- [ ] Selecting it returns your `G…` address; the header shows the truncated key + network.
  - Freighter, xBull, and Rabet detect network automatically.
  - LOBSTR prompts for explicit confirmation in the top banner: clicking "Confirm Testnet" marks network matched and enables payments.
- [ ] **Reload the page** — you stay connected, and the correct wallet is remembered (sign still routes to the right extension).
- [ ] Disconnect clears the session and resets any manual network confirmation.

## 2. Create & split an expense
- [ ] Create an expense, add members with Stellar addresses.
- [ ] Try **equal** and **custom weight** splits — shares recompute live and sum to the total.
- [ ] Validation blocks zero/negative amounts and malformed addresses.

## 2a. Edit an unpaid expense
- [ ] Split 10 XLM equally between two members and have the second member accept without paying.
- [ ] As the creator, change only the title. Reload and verify the second member's acceptance is preserved.
- [ ] Change the total to 12 XLM. Verify the second member now owes 6 XLM and must accept again.

## 3. Pay a share (the core flow)
- [ ] Click Pay → wallet prompts to sign → confirm.
- [ ] Status walks through building → signing → submitting → recording.
- [ ] On success you get a **real tx hash**; open it on Stellar Expert and confirm amount/destination.
- [ ] The share flips to **paid**; balance refreshes within a few seconds.
- [ ] **Reject** the signature → app shows "cancelled", no state change.
- [ ] If `NEXT_PUBLIC_CONTRACT_ID` is configured, pay the same share again → the on-chain duplicate-settlement check blocks it. Without a configured contract, this protection is not active; don't expect a repeat payment to be blocked.

## 3a. Contract receipt scope
- [ ] Open a `record_payment` transaction on Stellar Expert: it invokes only the settlement contract (no nested contract call) and moves no XLM. The XLM transfer is the separate Horizon payment.

## 3b. Settle a trip with a net transfer
- [ ] Split a 10 XLM trip expense equally between two members. Confirm the other member owes the payer 5 XLM.
- [ ] Settle the 5 XLM through the trip's net transfer flow and reload both the trip and the expense.
- [ ] Verify the trip balance is zero and the expense no longer offers to pay the same share again.

## 4. Cross-user sync (needs Supabase)
- [ ] Open the same trip in a second browser/user; an expense or payment update appears in the other within about five seconds while the page is visible.
- [ ] Hide the second browser tab, make a change, then return to it; it refreshes promptly without a manual reload.
- [ ] In DevTools, confirm `/api/auth/verify` does not return an access token in its JSON body and the session cookie is HttpOnly.
- [ ] Confirm Supabase REST requests go to the same-origin `/api/supabase/rest/v1/*` route, not directly to the Supabase URL.

## 4a. Preserve transfer history when archiving a trip
- [ ] As the trip creator, open a trip with a partial transfer and note its amount and transaction hash.
- [ ] Confirm deletion is blocked. Choose **Archive** and verify the trip disappears from the active list.
- [ ] Choose **Show archived trips**, then **Restore**. Reopen the trip from the active list and verify the expense, transfer amount and hash are unchanged.

## 5. PWA
- [ ] `npm run build && npm run start`, open in Chrome → install prompt appears; install works and launches standalone with the correct icon.
- [ ] DevTools → Application → Manifest: no errors; maskable icon present.
- [ ] Go offline and navigate → the offline fallback page shows (balances are **not** served stale).
- [ ] Lighthouse PWA audit passes.

## 6. Security headers
- [ ] Load any page, check response headers: `Content-Security-Policy` present with a per-request `nonce`, plus HSTS / X-Frame-Options / nosniff.
- [ ] No CSP violations in the console during normal use (connect wallet, pay, navigate).

## 7. Responsiveness
- [ ] Test at 360px, 768px, 1280px. No horizontal scroll; addresses/hashes truncate; tap targets ≥44px; sticky bars clear the iOS safe area.
