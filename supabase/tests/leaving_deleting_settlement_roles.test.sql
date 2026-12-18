-- ============================================================================
-- SettleX Database pgTAP Test Suite (Issue #353)
-- Covers:
--   1. Leaving a trip / declining invitations (leave_trip, decline_invitation)
--   2. Deleting (pending records, append-only settlements, RLS & cascade delete)
--   3. Net settlement & settling a trip (record_trip_settlement, trips.settled)
--   4. Role matrix across creator, creditor, debtor, pending invitee & outsider
-- Run via Supabase CLI: supabase test db
-- ============================================================================

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgtap;

SELECT plan(52);

-- ─── SETUP USERS ──────────────────────────────────────────────────────────────
-- Roles in trip t1 & expense e1:
--   Alice   = Creator (and debtor on e1)
--   Bob     = Creditor (paid_by_member_id on e1)
--   Charlie = Debtor (owes Bob on e1)
--   Dave    = Pending invitee (in member_wallets, not accepted)
--   Eve     = Outsider (not in member_wallets)

INSERT INTO public.users (wallet_address, display_name)
VALUES
    ('GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'Alice'),
    ('GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'Bob'),
    ('GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'Charlie'),
    ('GDAVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'Dave'),
    ('GEVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'Eve');

-- ─── SETUP TRIP t1 AND EXPENSE e1 ─────────────────────────────────────────────

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);

INSERT INTO public.trips (
    id, name, members, expense_ids, created_by_wallet, member_wallets, accepted_wallets
) VALUES (
    'a0000000-0000-0000-0000-000000000001',
    'Alps Trip',
    '[{"id":"m-alice","name":"Alice","walletAddress":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
      {"id":"m-bob","name":"Bob","walletAddress":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
      {"id":"m-charlie","name":"Charlie","walletAddress":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
      {"id":"m-dave","name":"Dave","walletAddress":"GDAVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}]'::jsonb,
    ARRAY[]::TEXT[],
    'GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
    ARRAY[
        'GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        'GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        'GDAVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    ],
    ARRAY['GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA']
);

INSERT INTO public.expenses (
    id, title, total_amount, currency, split_mode, paid_by_member_id,
    members, shares, created_by_wallet, member_wallets, accepted_wallets
) VALUES (
    'b0000000-0000-0000-0000-000000000001',
    'Mountain Lodge',
    '90.0000000',
    'XLM',
    'equal',
    'm-bob',
    '[{"id":"m-alice","name":"Alice","walletAddress":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
      {"id":"m-bob","name":"Bob","walletAddress":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
      {"id":"m-charlie","name":"Charlie","walletAddress":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}]'::jsonb,
    '[{"memberId":"m-alice","name":"Alice","walletAddress":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","amount":"30.0000000","currency":"XLM","shareType":"equal","weight":1,"percentage":"33.33","paid":false,"txHash":null},
      {"memberId":"m-charlie","name":"Charlie","walletAddress":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","amount":"30.0000000","currency":"XLM","shareType":"equal","weight":1,"percentage":"33.33","paid":false,"txHash":null}]'::jsonb,
    'GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
    ARRAY[
        'GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        'GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    ],
    ARRAY['GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA']
);

SELECT public.add_expense_to_trip(
    'a0000000-0000-0000-0000-000000000001'::uuid,
    'b0000000-0000-0000-0000-000000000001'::uuid
);

-- Bob (creditor) and Charlie (debtor) accept t1; Dave remains pending, Eve is outsider.
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT public.accept_invitation('trip', 'a0000000-0000-0000-0000-000000000001');

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT public.accept_invitation('trip', 'a0000000-0000-0000-0000-000000000001');

-- ─── 1. LEAVING A TRIP & DECLINING INVITATIONS ────────────────────────────────

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);

INSERT INTO public.trips (
    id, name, members, expense_ids, created_by_wallet, member_wallets, accepted_wallets
) VALUES (
    'a0000000-0000-0000-0000-000000000002',
    'Leave Test Trip',
    '[{"id":"m-alice","name":"Alice","walletAddress":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
      {"id":"m-bob","name":"Bob","walletAddress":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
      {"id":"m-charlie","name":"Charlie","walletAddress":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
      {"id":"m-dave","name":"Dave","walletAddress":"GDAVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}]'::jsonb,
    ARRAY[]::TEXT[],
    'GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
    ARRAY[
        'GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        'GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        'GDAVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    ],
    ARRAY['GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA']
);

INSERT INTO public.expenses (
    id, title, total_amount, currency, split_mode, paid_by_member_id,
    members, shares, created_by_wallet, member_wallets, accepted_wallets
) VALUES (
    'b0000000-0000-0000-0000-000000000002',
    'Pending Invite Expense',
    '40.0000000',
    'XLM',
    'equal',
    'm-alice',
    '[{"id":"m-alice","name":"Alice","walletAddress":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
      {"id":"m-dave","name":"Dave","walletAddress":"GDAVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}]'::jsonb,
    '[{"memberId":"m-dave","name":"Dave","walletAddress":"GDAVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","amount":"20.0000000","currency":"XLM","shareType":"equal","weight":1,"percentage":"50","paid":false,"txHash":null}]'::jsonb,
    'GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
    ARRAY[
        'GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        'GDAVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    ],
    ARRAY['GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA']
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT public.accept_invitation('trip', 'a0000000-0000-0000-0000-000000000002');

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT public.accept_invitation('trip', 'a0000000-0000-0000-0000-000000000002');

-- 1a. Refused: Creator cannot leave their own trip
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT throws_ok(
    $$ SELECT public.leave_trip('a0000000-0000-0000-0000-000000000002'::uuid) $$,
    'Trip not found or creator cannot leave',
    'Leave: trip creator is refused from leaving own trip'
);

-- 1b. Refused: Outsider cannot leave a trip they do not belong to
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GEVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT throws_ok(
    $$ SELECT public.leave_trip('a0000000-0000-0000-0000-000000000002'::uuid) $$,
    'Trip not found or creator cannot leave',
    'Leave: outsider is refused from leaving trip'
);

-- 1c. Refused: Accepted member cannot use decline_invitation after accepting
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT throws_ok(
    $$ SELECT public.decline_invitation('trip', 'a0000000-0000-0000-0000-000000000002'::uuid) $$,
    'Pending trip invitation not found or already processed',
    'Decline: already-accepted member is refused by decline_invitation'
);

-- 1d. Allowed: Accepted member (debtor/member) can call leave_trip
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT lives_ok(
    $$ SELECT public.leave_trip('a0000000-0000-0000-0000-000000000002'::uuid) $$,
    'Leave: accepted trip member can leave trip'
);

SELECT results_eq(
    $$ SELECT 'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' = ANY(declined_wallets) FROM public.trips WHERE id = 'a0000000-0000-0000-0000-000000000002' $$,
    $$ VALUES (true) $$,
    'Leave: departed member wallet is recorded in declined_wallets'
);

-- 1e. Refused: Departed member cannot leave the same trip twice
SELECT throws_ok(
    $$ SELECT public.leave_trip('a0000000-0000-0000-0000-000000000002'::uuid) $$,
    'Trip not found or creator cannot leave',
    'Leave: already-departed member cannot leave trip again'
);

-- 1f. Allowed: Pending invitee can decline a pending trip invitation and a pending expense invitation
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GDAVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT lives_ok(
    $$ SELECT public.decline_invitation('trip', 'a0000000-0000-0000-0000-000000000002'::uuid) $$,
    'Decline: pending invitee can decline pending trip invitation'
);

SELECT lives_ok(
    $$ SELECT public.decline_invitation('expense', 'b0000000-0000-0000-0000-000000000002'::uuid) $$,
    'Decline: pending invitee can decline pending expense invitation'
);

-- 1g. Refused: Outsider cannot decline a pending expense invitation
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GEVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT throws_ok(
    $$ SELECT public.decline_invitation('expense', 'b0000000-0000-0000-0000-000000000002'::uuid) $$,
    'Pending expense invitation not found or already processed',
    'Decline: outsider is refused from declining expense invitation'
);

-- ─── 2. NET SETTLEMENT & SETTLING A TRIP ──────────────────────────────────────

-- 2a. Refused: authenticated role cannot invoke record_trip_settlement directly
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT throws_ok(
    $$ SELECT public.record_trip_settlement(
           'a0000000-0000-0000-0000-000000000001'::uuid,
           'm-charlie',
           'm-bob',
           '30.0000000',
           '1111111111111111111111111111111111111111111111111111111111111111',
           'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
       ) $$,
    '42501',
    NULL,
    'Settlement: authenticated role cannot call server-only record_trip_settlement'
);
RESET ROLE;

-- Remaining record_trip_settlement calls execute as service_role with explicit p_caller_wallet
SELECT set_config('request.jwt.claims', '{"role":"service_role"}', true);

-- 2b. Refused: Pending invitee (Dave) cannot record a settlement
SELECT throws_ok(
    $$ SELECT public.record_trip_settlement(
           'a0000000-0000-0000-0000-000000000001'::uuid,
           'm-charlie',
           'm-bob',
           '30.0000000',
           '1111111111111111111111111111111111111111111111111111111111111111',
           'GDAVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
       ) $$,
    'Accept the trip invitation before recording a settlement',
    'Settlement: pending invitee cannot record a settlement'
);

-- 2c. Refused: Outsider (Eve) cannot record a settlement
SELECT throws_ok(
    $$ SELECT public.record_trip_settlement(
           'a0000000-0000-0000-0000-000000000001'::uuid,
           'm-charlie',
           'm-bob',
           '30.0000000',
           '1111111111111111111111111111111111111111111111111111111111111111',
           'GEVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
       ) $$,
    'Accept the trip invitation before recording a settlement',
    'Settlement: outsider cannot record a settlement'
);

-- 2d. Refused: Creator (Alice) cannot record Charlie's settlement on Charlie's behalf
SELECT throws_ok(
    $$ SELECT public.record_trip_settlement(
           'a0000000-0000-0000-0000-000000000001'::uuid,
           'm-charlie',
           'm-bob',
           '30.0000000',
           '1111111111111111111111111111111111111111111111111111111111111111',
           'GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
       ) $$,
    'Only the sender can record this settlement',
    'Settlement: creator cannot record a settlement on behalf of debtor'
);

-- 2e. Refused: Creditor (Bob) has no debt to settle
SELECT throws_ok(
    $$ SELECT public.record_trip_settlement(
           'a0000000-0000-0000-0000-000000000001'::uuid,
           'm-bob',
           'm-charlie',
           '10.0000000',
           '1111111111111111111111111111111111111111111111111111111111111111',
           'GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
       ) $$,
    'Sender has no outstanding debt to settle in this trip',
    'Settlement: creditor with positive balance cannot record outgoing settlement'
);

-- 2f. Refused: Debtor (Charlie) cannot settle more than owed (31 > 30)
SELECT throws_ok(
    $$ SELECT public.record_trip_settlement(
           'a0000000-0000-0000-0000-000000000001'::uuid,
           'm-charlie',
           'm-bob',
           '31.0000000',
           '1111111111111111111111111111111111111111111111111111111111111111',
           'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
       ) $$,
    'Settlement amount exceeds the outstanding debt',
    'Settlement: debtor cannot exceed outstanding net debt'
);

-- 2g. Allowed: Debtor (Charlie) records exact 30.0000000 XLM net settlement to Creditor (Bob)
SELECT lives_ok(
    $$ SELECT public.record_trip_settlement(
           'a0000000-0000-0000-0000-000000000001'::uuid,
           'm-charlie',
           'm-bob',
           '30.0000000',
           '1111111111111111111111111111111111111111111111111111111111111111',
           'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
       ) $$,
    'Settlement: debtor can record valid net settlement up to owed balance'
);

-- 2h. Refused: Debtor (Charlie) cannot record a second settlement once net debt is zero
SELECT throws_ok(
    $$ SELECT public.record_trip_settlement(
           'a0000000-0000-0000-0000-000000000001'::uuid,
           'm-charlie',
           'm-bob',
           '1.0000000',
           '2222222222222222222222222222222222222222222222222222222222222222',
           'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
       ) $$,
    'Sender has no outstanding debt to settle in this trip',
    'Settlement: debtor with zero remaining net debt is refused'
);

-- 2i. Refused: Replaying settlement tx_hash in record_trip_settlement is blocked
SELECT throws_ok(
    $$ SELECT public.record_trip_settlement(
           'a0000000-0000-0000-0000-000000000001'::uuid,
           'm-alice',
           'm-bob',
           '30.0000000',
           '1111111111111111111111111111111111111111111111111111111111111111',
           'GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
       ) $$,
    'Settlement already recorded for this transaction',
    'Settlement: duplicate settlement tx_hash is refused'
);

-- 2j. Refused: Replaying settlement tx_hash via mark_share_paid is blocked
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT throws_ok(
    $$ SELECT public.mark_share_paid(
           'b0000000-0000-0000-0000-000000000001'::uuid,
           'm-alice',
           '1111111111111111111111111111111111111111111111111111111111111111'
       ) $$,
    'Transaction hash already used on another payment',
    'Settlement: settlement tx_hash cannot be replayed in mark_share_paid'
);

-- 2k. Refused: Settling trip t1 while linked expense e1 is unsettled is blocked
SELECT throws_ok(
    $$ UPDATE public.trips
       SET settled = true
       WHERE id = 'a0000000-0000-0000-0000-000000000001' $$,
    'Cannot settle trip while linked expenses remain unsettled',
    'Trip settle: refused when linked expense remains unsettled'
);

-- 2l. Allowed & Refused: A trip whose linked expense shares are verified & settled can be marked settled, and cannot be reopened
INSERT INTO public.trips (
    id, name, members, expense_ids, created_by_wallet, member_wallets, accepted_wallets
) VALUES (
    'a0000000-0000-0000-0000-000000000003',
    'Settled Trip',
    '[{"id":"m-alice","name":"Alice","walletAddress":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
      {"id":"m-bob","name":"Bob","walletAddress":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}]'::jsonb,
    ARRAY[]::TEXT[],
    'GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
    ARRAY['GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'],
    ARRAY['GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA']
);

INSERT INTO public.expenses (
    id, title, total_amount, currency, split_mode, paid_by_member_id,
    members, shares, created_by_wallet, member_wallets, accepted_wallets
) VALUES (
    'b0000000-0000-0000-0000-000000000003',
    'Train Ticket',
    '40.0000000',
    'XLM',
    'equal',
    'm-alice',
    '[{"id":"m-alice","name":"Alice","walletAddress":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
      {"id":"m-bob","name":"Bob","walletAddress":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}]'::jsonb,
    '[{"memberId":"m-bob","name":"Bob","walletAddress":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","amount":"20.0000000","currency":"XLM","shareType":"equal","weight":1,"percentage":"50","paid":false,"txHash":null}]'::jsonb,
    'GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
    ARRAY['GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'],
    ARRAY['GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA']
);

SELECT public.add_expense_to_trip(
    'a0000000-0000-0000-0000-000000000003'::uuid,
    'b0000000-0000-0000-0000-000000000003'::uuid
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT public.accept_invitation('trip', 'a0000000-0000-0000-0000-000000000003');

SELECT set_config('request.jwt.claims', '{"role":"service_role"}', true);
SELECT public.mark_share_paid_verified(
    'b0000000-0000-0000-0000-000000000003'::uuid,
    'm-bob',
    '3333333333333333333333333333333333333333333333333333333333333333',
    'GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT lives_ok(
    $$ UPDATE public.trips
       SET settled = true
       WHERE id = 'a0000000-0000-0000-0000-000000000003' $$,
    'Trip settle: allowed once all linked expenses are settled'
);

SELECT throws_ok(
    $$ UPDATE public.trips
       SET settled = false
       WHERE id = 'a0000000-0000-0000-0000-000000000003' $$,
    'Cannot reopen a settled trip',
    'Trip settle: reopening a settled trip is refused'
);

-- ─── 3. ROLES & RLS VISIBILITY / ACTION ISOLATION ─────────────────────────────

-- 3a. expenses SELECT RLS across all 5 roles
SET LOCAL ROLE authenticated;

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ SELECT count(*)::int FROM public.expenses WHERE id = 'b0000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (1) $$,
    'Roles (expenses SELECT): creator sees trip expense'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ SELECT count(*)::int FROM public.expenses WHERE id = 'b0000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (1) $$,
    'Roles (expenses SELECT): accepted creditor sees trip expense'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ SELECT count(*)::int FROM public.expenses WHERE id = 'b0000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (1) $$,
    'Roles (expenses SELECT): accepted debtor sees trip expense'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GDAVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ SELECT count(*)::int FROM public.expenses WHERE id = 'b0000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (0) $$,
    'Roles (expenses SELECT): pending invitee cannot see trip expense'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GEVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ SELECT count(*)::int FROM public.expenses WHERE id = 'b0000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (0) $$,
    'Roles (expenses SELECT): outsider cannot see trip expense'
);

-- 3b. trip_settlements SELECT RLS across all 5 roles
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ SELECT count(*)::int FROM public.trip_settlements WHERE trip_id = 'a0000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (1) $$,
    'Roles (trip_settlements SELECT): creator sees settlement'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ SELECT count(*)::int FROM public.trip_settlements WHERE trip_id = 'a0000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (1) $$,
    'Roles (trip_settlements SELECT): accepted creditor sees settlement'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ SELECT count(*)::int FROM public.trip_settlements WHERE trip_id = 'a0000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (1) $$,
    'Roles (trip_settlements SELECT): accepted debtor sees settlement'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GDAVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ SELECT count(*)::int FROM public.trip_settlements WHERE trip_id = 'a0000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (0) $$,
    'Roles (trip_settlements SELECT): pending invitee cannot see settlement'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GEVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ SELECT count(*)::int FROM public.trip_settlements WHERE trip_id = 'a0000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (0) $$,
    'Roles (trip_settlements SELECT): outsider cannot see settlement'
);

-- 3c. get_pending_invitations: pending invitee sees pending trip, outsider does not
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GDAVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ SELECT count(*)::int FROM public.get_pending_invitations() WHERE entity_id = 'a0000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (1) $$,
    'Roles (get_pending_invitations): pending invitee sees pending trip t1'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GEVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ SELECT count(*)::int FROM public.get_pending_invitations() WHERE entity_id = 'a0000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (0) $$,
    'Roles (get_pending_invitations): outsider sees no pending invitation for t1'
);

-- 3d. mark_share_paid across roles (pending invitee, outsider, non-owner debtor, share owner)
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GDAVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT throws_ok(
    $$ SELECT public.mark_share_paid(
           'b0000000-0000-0000-0000-000000000001'::uuid,
           'm-alice',
           '4444444444444444444444444444444444444444444444444444444444444444'
       ) $$,
    'Accept the expense invitation before recording a payment',
    'Roles (mark_share_paid): pending invitee is refused'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GEVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT throws_ok(
    $$ SELECT public.mark_share_paid(
           'b0000000-0000-0000-0000-000000000001'::uuid,
           'm-alice',
           '4444444444444444444444444444444444444444444444444444444444444444'
       ) $$,
    'Accept the expense invitation before recording a payment',
    'Roles (mark_share_paid): outsider is refused'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT throws_ok(
    $$ SELECT public.mark_share_paid(
           'b0000000-0000-0000-0000-000000000001'::uuid,
           'm-alice',
           '4444444444444444444444444444444444444444444444444444444444444444'
       ) $$,
    'Not authorized to mark this share as paid',
    'Roles (mark_share_paid): accepted non-owner debtor cannot mark another member share'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT lives_ok(
    $$ SELECT public.mark_share_paid(
           'b0000000-0000-0000-0000-000000000001'::uuid,
           'm-alice',
           '4444444444444444444444444444444444444444444444444444444444444444'
       ) $$,
    'Roles (mark_share_paid): debtor share owner can mark their own share'
);

-- ─── 4. DELETING (RLS REFUSALS, OWNER DELETES, CASCADE INTEGRITY) ─────────────

-- Insert pending_payment and pending_settlement owned by Charlie (debtor)
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
INSERT INTO public.pending_payments (tx_hash, expense_id, member_id, amount, status, payer_wallet, destination_wallet)
VALUES ('5555555555555555555555555555555555555555555555555555555555555555', 'b0000000-0000-0000-0000-000000000001', 'm-charlie', '30.0000000', 'submitted', 'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA');

INSERT INTO public.pending_settlements (tx_hash, trip_id, from_member_id, to_member_id, amount, status, from_wallet, to_wallet)
VALUES ('6666666666666666666666666666666666666666666666666666666666666666', 'a0000000-0000-0000-0000-000000000001', 'm-charlie', 'm-bob', '30.0000000', 'submitted', 'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA');

-- 4a. Refused: Other roles cannot delete Charlie's pending_payment or pending_settlement
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ WITH d AS (
           DELETE FROM public.pending_payments
           WHERE tx_hash = '5555555555555555555555555555555555555555555555555555555555555555'
           RETURNING 1
       ) SELECT count(*)::int FROM d $$,
    $$ VALUES (0) $$,
    'Delete: trip creator cannot delete debtor pending_payment'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ WITH d AS (
           DELETE FROM public.pending_settlements
           WHERE tx_hash = '6666666666666666666666666666666666666666666666666666666666666666'
           RETURNING 1
       ) SELECT count(*)::int FROM d $$,
    $$ VALUES (0) $$,
    'Delete: creditor cannot delete debtor pending_settlement'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GEVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ WITH d AS (
           DELETE FROM public.pending_payments
           WHERE tx_hash = '5555555555555555555555555555555555555555555555555555555555555555'
           RETURNING 1
       ) SELECT count(*)::int FROM d $$,
    $$ VALUES (0) $$,
    'Delete: outsider cannot delete debtor pending_payment'
);

-- 4b. Allowed: Debtor owner can delete their own pending_payment and pending_settlement
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ WITH d AS (
           DELETE FROM public.pending_payments
           WHERE tx_hash = '5555555555555555555555555555555555555555555555555555555555555555'
           RETURNING 1
       ) SELECT count(*)::int FROM d $$,
    $$ VALUES (1) $$,
    'Delete: debtor can delete their own pending_payment'
);

SELECT results_eq(
    $$ WITH d AS (
           DELETE FROM public.pending_settlements
           WHERE tx_hash = '6666666666666666666666666666666666666666666666666666666666666666'
           RETURNING 1
       ) SELECT count(*)::int FROM d $$,
    $$ VALUES (1) $$,
    'Delete: debtor can delete their own pending_settlement'
);

-- 4c. Refused: authenticated roles cannot delete from append-only trip_settlements
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT throws_ok(
    $$ DELETE FROM public.trip_settlements WHERE trip_id = 'a0000000-0000-0000-0000-000000000001' $$,
    '42501',
    NULL,
    'Delete: creator cannot delete from append-only trip_settlements'
);

-- 4d. Refused: non-creators cannot delete expenses or trips under RLS
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ WITH d AS (
           DELETE FROM public.expenses WHERE id = 'b0000000-0000-0000-0000-000000000001' RETURNING 1
       ) SELECT count(*)::int FROM d $$,
    $$ VALUES (0) $$,
    'Delete: creditor who is not creator cannot delete expense via RLS'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ WITH d AS (
           DELETE FROM public.trips WHERE id = 'a0000000-0000-0000-0000-000000000001' RETURNING 1
       ) SELECT count(*)::int FROM d $$,
    $$ VALUES (0) $$,
    'Delete: debtor cannot delete trip via RLS'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GDAVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ WITH d AS (
           DELETE FROM public.expenses WHERE id = 'b0000000-0000-0000-0000-000000000001' RETURNING 1
       ) SELECT count(*)::int FROM d $$,
    $$ VALUES (0) $$,
    'Delete: pending invitee cannot delete expense via RLS'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GEVEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ WITH d AS (
           DELETE FROM public.trips WHERE id = 'a0000000-0000-0000-0000-000000000001' RETURNING 1
       ) SELECT count(*)::int FROM d $$,
    $$ VALUES (0) $$,
    'Delete: outsider cannot delete trip via RLS'
);

RESET ROLE;

-- 4e. Allowed: Deleting an expense cascades to trip_expenses, and deleting a trip cascades to trip_expenses and trip_settlements
SELECT lives_ok(
    $$ DELETE FROM public.expenses WHERE id = 'b0000000-0000-0000-0000-000000000001' $$,
    'Delete: deleting expense succeeds in privileged/migration context'
);

SELECT results_eq(
    $$ SELECT count(*)::int FROM public.trip_expenses WHERE expense_id = 'b0000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (0) $$,
    'Delete: deleting expense cascades to trip_expenses join table'
);

SELECT lives_ok(
    $$ DELETE FROM public.trips WHERE id = 'a0000000-0000-0000-0000-000000000001' $$,
    'Delete: deleting trip succeeds in privileged/migration context'
);

SELECT results_eq(
    $$ SELECT count(*)::int FROM public.trip_settlements WHERE trip_id = 'a0000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (0) $$,
    'Delete: deleting trip cascades to trip_settlements'
);

SELECT * FROM finish();
ROLLBACK;
