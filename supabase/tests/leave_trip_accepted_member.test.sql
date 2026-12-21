-- ============================================================================
-- SettleX Database pgTAP Test Suite (Issue #354)
-- Verifies that accepted members can leave a trip or expense when they have
-- no open debts, are blocked when they have open debts, and cannot bypass
-- via direct UPDATE on accepted_wallets.
-- ============================================================================

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgtap;

SELECT plan(10);

INSERT INTO public.users (wallet_address, display_name)
VALUES
    ('GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'Alice'),
    ('GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'Bob'),
    ('GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'Charlie');

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);

-- Trip with an unpaid expense where Charlie owes Bob 30 XLM
INSERT INTO public.trips (
    id, name, members, expense_ids, created_by_wallet, member_wallets, accepted_wallets
) VALUES (
    'c0000000-0000-0000-0000-000000000001',
    'Leave Trip Test',
    '[{"id":"m-alice","name":"Alice","walletAddress":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
      {"id":"m-bob","name":"Bob","walletAddress":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
      {"id":"m-charlie","name":"Charlie","walletAddress":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}]'::jsonb,
    ARRAY[]::TEXT[],
    'GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
    ARRAY[
        'GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        'GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    ],
    ARRAY['GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA']
);

INSERT INTO public.expenses (
    id, title, total_amount, currency, split_mode, paid_by_member_id,
    members, shares, created_by_wallet, member_wallets, accepted_wallets
) VALUES (
    'd0000000-0000-0000-0000-000000000001',
    'Dinner',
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
    'c0000000-0000-0000-0000-000000000001'::uuid,
    'd0000000-0000-0000-0000-000000000001'::uuid
);

-- Bob and Charlie accept the trip (which also auto-accepts the linked expense)
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT public.accept_invitation('trip', 'c0000000-0000-0000-0000-000000000001');

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT public.accept_invitation('trip', 'c0000000-0000-0000-0000-000000000001');

-- 1. Direct UPDATE removing accepted_wallets outside leave_trip/decline_invitation is still blocked
SELECT throws_ok(
    $$ UPDATE public.trips
       SET accepted_wallets = pg_catalog.array_remove(accepted_wallets, 'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA')
       WHERE id = 'c0000000-0000-0000-0000-000000000001' $$,
    'A wallet may only accept its own pending trip invitation',
    'Direct accepted_wallets removal on trips is blocked outside RPC'
);

SELECT throws_ok(
    $$ UPDATE public.expenses
       SET accepted_wallets = pg_catalog.array_remove(accepted_wallets, 'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA')
       WHERE id = 'd0000000-0000-0000-0000-000000000001' $$,
    'A wallet may only accept its own pending expense invitation',
    'Direct accepted_wallets removal on expenses is blocked outside RPC'
);

-- 2. Accepted member with open debt cannot leave the trip or expense
SELECT throws_ok(
    $$ SELECT public.leave_trip('c0000000-0000-0000-0000-000000000001'::uuid) $$,
    'Cannot leave trip with open debts',
    'Accepted member with open trip debt cannot leave trip'
);

SELECT throws_ok(
    $$ SELECT public.decline_invitation('expense', 'd0000000-0000-0000-0000-000000000001'::uuid) $$,
    'Cannot leave expense with an unpaid share',
    'Accepted member with unpaid share cannot leave expense'
);

-- 3. After Charlie settles his net debt (30 XLM to Bob), Charlie can leave the trip
SELECT set_config('request.jwt.claims', '{"role":"service_role"}', true);
SELECT public.record_trip_settlement(
    'c0000000-0000-0000-0000-000000000001'::uuid,
    'm-charlie',
    'm-bob',
    '30.0000000',
    '7777777777777777777777777777777777777777777777777777777777777777',
    'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT lives_ok(
    $$ SELECT public.leave_trip('c0000000-0000-0000-0000-000000000001'::uuid) $$,
    'Accepted member with zero net debt can leave trip'
);

SELECT results_eq(
    $$ SELECT 'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' = ANY(accepted_wallets),
              'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' = ANY(declined_wallets)
       FROM public.trips WHERE id = 'c0000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (false, true) $$,
    'Leaving trip removes wallet from accepted_wallets and adds to declined_wallets'
);

-- 4. Accepted member whose expense share is paid can leave the expense via decline_invitation
SELECT set_config('request.jwt.claims', '{"role":"service_role"}', true);
SELECT public.mark_share_paid_verified(
    'd0000000-0000-0000-0000-000000000001'::uuid,
    'm-charlie',
    '8888888888888888888888888888888888888888888888888888888888888888',
    'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT lives_ok(
    $$ SELECT public.decline_invitation('expense', 'd0000000-0000-0000-0000-000000000001'::uuid) $$,
    'Accepted member with paid share can leave expense via decline_invitation'
);

SELECT results_eq(
    $$ SELECT 'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' = ANY(accepted_wallets),
              'GCHARLIEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' = ANY(declined_wallets)
       FROM public.expenses WHERE id = 'd0000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (false, true) $$,
    'Leaving expense removes wallet from accepted_wallets and adds to declined_wallets'
);

-- 5. Accepted trip member with no expenses (e.g. Bob on an empty trip) can leave immediately
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
INSERT INTO public.trips (
    id, name, members, expense_ids, created_by_wallet, member_wallets, accepted_wallets
) VALUES (
    'c0000000-0000-0000-0000-000000000002',
    'Empty Trip',
    '[{"id":"m-alice","name":"Alice","walletAddress":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
      {"id":"m-bob","name":"Bob","walletAddress":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}]'::jsonb,
    ARRAY[]::TEXT[],
    'GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
    ARRAY['GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'],
    ARRAY['GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA']
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT public.accept_invitation('trip', 'c0000000-0000-0000-0000-000000000002');

SELECT lives_ok(
    $$ SELECT public.leave_trip('c0000000-0000-0000-0000-000000000002'::uuid) $$,
    'Accepted member on trip with no debts can leave immediately'
);

-- 6. Trip creator is still refused from leaving
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT throws_ok(
    $$ SELECT public.leave_trip('c0000000-0000-0000-0000-000000000002'::uuid) $$,
    'Pending invitation not found',
    'Trip creator cannot leave own trip'
);

SELECT * FROM finish();
ROLLBACK;
