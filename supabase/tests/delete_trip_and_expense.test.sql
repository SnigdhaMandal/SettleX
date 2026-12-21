-- ============================================================================
-- SettleX Database pgTAP Test Suite (Issue #355)
-- Verifies:
--   1. Creator can delete an unpaid trip expense and it cleans up trip.expense_ids
--   2. Creator can delete a trip whose expenses are all unpaid (cascading expenses)
--   3. Direct UPDATE removing an expense ID from trip.expense_ids stays blocked
--   4. Paid expenses / trips with paid shares cannot be deleted
-- ============================================================================

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgtap;

SELECT plan(10);

INSERT INTO public.users (wallet_address, display_name)
VALUES
    ('GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'Alice'),
    ('GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'Bob');

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);

INSERT INTO public.trips (
    id, name, members, expense_ids, created_by_wallet, member_wallets, accepted_wallets
) VALUES (
    'e1000000-0000-0000-0000-000000000001',
    'Delete Cleanup Trip',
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
    'f1000000-0000-0000-0000-000000000001',
    'Unpaid Expense 1',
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

INSERT INTO public.expenses (
    id, title, total_amount, currency, split_mode, paid_by_member_id,
    members, shares, created_by_wallet, member_wallets, accepted_wallets
) VALUES (
    'f1000000-0000-0000-0000-000000000002',
    'Unpaid Expense 2',
    '60.0000000',
    'XLM',
    'equal',
    'm-alice',
    '[{"id":"m-alice","name":"Alice","walletAddress":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
      {"id":"m-bob","name":"Bob","walletAddress":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}]'::jsonb,
    '[{"memberId":"m-bob","name":"Bob","walletAddress":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","amount":"30.0000000","currency":"XLM","shareType":"equal","weight":1,"percentage":"50","paid":false,"txHash":null}]'::jsonb,
    'GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
    ARRAY['GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'],
    ARRAY['GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA']
);

SELECT public.add_expense_to_trip(
    'e1000000-0000-0000-0000-000000000001'::uuid,
    'f1000000-0000-0000-0000-000000000001'::uuid
);

SELECT public.add_expense_to_trip(
    'e1000000-0000-0000-0000-000000000001'::uuid,
    'f1000000-0000-0000-0000-000000000002'::uuid
);

-- 1. Direct edit removing an expense ID from trip is still blocked (even if GUC is forged)
SELECT set_config('settlex.via_expense_delete', 'on', true);
SELECT throws_ok(
    $$ UPDATE public.trips
       SET expense_ids = ARRAY['f1000000-0000-0000-0000-000000000002']
       WHERE id = 'e1000000-0000-0000-0000-000000000001' $$,
    'Cannot remove existing expenses from trip',
    'Direct UPDATE removing expense_ids is blocked even with forged GUC'
);
SELECT set_config('settlex.via_expense_delete', 'off', true);

-- 2. Non-creator cannot delete an expense
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT throws_ok(
    $$ DELETE FROM public.expenses WHERE id = 'f1000000-0000-0000-0000-000000000001' $$,
    'Not authorized to delete this expense',
    'Non-creator cannot delete trip expense'
);

-- 3. Creator can delete an unpaid trip expense, removing it from trip.expense_ids
SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT results_eq(
    $$ WITH d AS (
           DELETE FROM public.expenses WHERE id = 'f1000000-0000-0000-0000-000000000001' RETURNING 1
       ) SELECT count(*)::int FROM d $$,
    $$ VALUES (1) $$,
    'Creator can delete an unpaid trip expense'
);

SELECT results_eq(
    $$ SELECT expense_ids FROM public.trips WHERE id = 'e1000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (ARRAY['f1000000-0000-0000-0000-000000000002']::TEXT[]) $$,
    'Deleting unpaid trip expense removes its ID from trip.expense_ids'
);

-- 4. Creator can delete a trip whose remaining expenses are all unpaid, deleting both trip and expenses
SELECT results_eq(
    $$ WITH d AS (
           DELETE FROM public.trips WHERE id = 'e1000000-0000-0000-0000-000000000001' RETURNING 1
       ) SELECT count(*)::int FROM d $$,
    $$ VALUES (1) $$,
    'Creator can delete a trip whose expenses are all unpaid'
);

SELECT results_eq(
    $$ SELECT count(*)::int FROM public.trips WHERE id = 'e1000000-0000-0000-0000-000000000001' $$,
    $$ VALUES (0) $$,
    'Deleted trip no longer exists'
);

SELECT results_eq(
    $$ SELECT count(*)::int FROM public.expenses WHERE id = 'f1000000-0000-0000-0000-000000000002' $$,
    $$ VALUES (0) $$,
    'Deleting trip cascades deletion to its unpaid expenses'
);

-- 5. Paid trip expense and trip containing paid expense cannot be deleted
INSERT INTO public.trips (
    id, name, members, expense_ids, created_by_wallet, member_wallets, accepted_wallets
) VALUES (
    'e1000000-0000-0000-0000-000000000002',
    'Paid Trip',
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
    'f1000000-0000-0000-0000-000000000003',
    'Paid Expense',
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
    'e1000000-0000-0000-0000-000000000002'::uuid,
    'f1000000-0000-0000-0000-000000000003'::uuid
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT public.accept_invitation('trip', 'e1000000-0000-0000-0000-000000000002');

SELECT set_config('request.jwt.claims', '{"role":"service_role"}', true);
SELECT public.mark_share_paid_verified(
    'f1000000-0000-0000-0000-000000000003'::uuid,
    'm-bob',
    '9999999999999999999999999999999999999999999999999999999999999999',
    'GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GALICEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT throws_ok(
    $$ DELETE FROM public.expenses WHERE id = 'f1000000-0000-0000-0000-000000000003' $$,
    'Cannot delete a settled expense',
    'Creator cannot delete a settled/paid trip expense'
);

SELECT throws_ok(
    $$ DELETE FROM public.trips WHERE id = 'e1000000-0000-0000-0000-000000000002' $$,
    'Cannot delete a trip with paid shares or payments',
    'Creator cannot delete a trip containing paid expenses'
);

SELECT set_config('request.jwt.claims', '{"role":"authenticated","wallet_address":"GBOBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","iat":1700000000}', true);
SELECT throws_ok(
    $$ DELETE FROM public.trips WHERE id = 'e1000000-0000-0000-0000-000000000002' $$,
    'Only trip creator can delete trip',
    'Non-creator cannot delete trip'
);

SELECT * FROM finish();
ROLLBACK;
