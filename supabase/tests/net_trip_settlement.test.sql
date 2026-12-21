BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(3);
SELECT set_config('request.jwt.claims', json_build_object('wallet_address', repeat('G',56), 'iat', 1900000000)::text, true);

INSERT INTO public.expenses (id, title, total_amount, split_mode, paid_by_member_id,
                             members, shares, created_by_wallet, member_wallets)
VALUES ('e0000000-0000-0000-0000-000000000356', 'Dinner', '10', 'equal', 'a',
        jsonb_build_array(jsonb_build_object('id','a','name','Alice','walletAddress',repeat('G',56)),
                          jsonb_build_object('id','b','name','Bob','walletAddress','G'||repeat('B',55))),
        jsonb_build_array(jsonb_build_object('memberId','b','name','Bob','amount','5','paid',false,
                                             'walletAddress','G'||repeat('B',55))),
        repeat('G',56), ARRAY[repeat('G',56),'G'||repeat('B',55)]);

INSERT INTO public.trips (id, name, members, created_by_wallet, member_wallets)
SELECT 'a0000000-0000-0000-0000-000000000356', 'Test', members, created_by_wallet, member_wallets
FROM public.expenses WHERE id = 'e0000000-0000-0000-0000-000000000356';
UPDATE public.trips SET expense_ids = ARRAY['e0000000-0000-0000-0000-000000000356']
WHERE id = 'a0000000-0000-0000-0000-000000000356';

INSERT INTO public.trip_settlements (trip_id, from_member_id, to_member_id, from_wallet, to_wallet, amount, tx_hash)
VALUES ('a0000000-0000-0000-0000-000000000356','b','a','G'||repeat('B',55),repeat('G',56),'4.9999999',repeat('a',64));
SELECT throws_ok($$UPDATE public.trips SET settled=true WHERE id='a0000000-0000-0000-0000-000000000356'$$,
    'Cannot settle trip while linked expenses remain unsettled', 'One stroop outstanding blocks closure');
INSERT INTO public.trip_settlements (trip_id, from_member_id, to_member_id, from_wallet, to_wallet, amount, tx_hash)
VALUES ('a0000000-0000-0000-0000-000000000356','b','a','G'||repeat('B',55),repeat('G',56),'0.0000001',repeat('b',64));
UPDATE public.trips SET settled=true WHERE id='a0000000-0000-0000-0000-000000000356';
SELECT ok((SELECT settled FROM public.trips WHERE id='a0000000-0000-0000-0000-000000000356'), 'Trip closes');
SELECT ok((SELECT settled AND NOT (shares->0->>'paid')::boolean FROM public.expenses
           WHERE id='e0000000-0000-0000-0000-000000000356'), 'Expense closes without a fake direct payment');
SELECT * FROM finish();
ROLLBACK;
