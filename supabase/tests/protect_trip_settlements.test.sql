BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(3);
SELECT set_config('request.jwt.claims', json_build_object('wallet_address', repeat('G',56), 'iat', 1900000000)::text, true);

INSERT INTO public.expenses (id, title, total_amount, split_mode, paid_by_member_id,
                             members, shares, created_by_wallet, member_wallets)
VALUES ('e0000000-0000-0000-0000-000000000357', 'Dinner', '10', 'equal', 'a',
        jsonb_build_array(jsonb_build_object('id','a','name','Alice','walletAddress',repeat('G',56)),
                          jsonb_build_object('id','b','name','Bob','walletAddress','G'||repeat('B',55))),
        jsonb_build_array(jsonb_build_object('memberId','b','name','Bob','amount','5','paid',false,
                                             'walletAddress','G'||repeat('B',55))),
        repeat('G',56), ARRAY[repeat('G',56),'G'||repeat('B',55)]);

INSERT INTO public.trips (id, name, members, created_by_wallet, member_wallets)
SELECT 'a0000000-0000-0000-0000-000000000357', 'Test', members, created_by_wallet, member_wallets
FROM public.expenses WHERE id = 'e0000000-0000-0000-0000-000000000357';
UPDATE public.trips SET expense_ids = ARRAY['e0000000-0000-0000-0000-000000000357']
WHERE id = 'a0000000-0000-0000-0000-000000000357';

INSERT INTO public.trip_settlements (trip_id, from_member_id, to_member_id, from_wallet, to_wallet, amount, tx_hash)
VALUES ('a0000000-0000-0000-0000-000000000357','b','a','G'||repeat('B',55),repeat('G',56),'4.9999999',repeat('a',64));
SELECT throws_ok($$DELETE FROM public.trips WHERE id='a0000000-0000-0000-0000-000000000357'$$,
    'This trip has recorded transfers. Archive it instead to keep the payment history.', 'Partial transfer prevents deletion');
UPDATE public.trips SET archived = true WHERE id='a0000000-0000-0000-0000-000000000357';
SELECT ok(EXISTS (SELECT 1 FROM public.trips t JOIN public.trip_settlements s ON t.id=s.trip_id
                  JOIN public.expenses e ON e.id::text=ANY(t.expense_ids)
                  WHERE t.archived AND s.tx_hash=repeat('a',64)), 'Archive preserves the expense and transfer');
UPDATE public.trips SET archived = false WHERE id='a0000000-0000-0000-0000-000000000357';
SELECT ok((SELECT NOT archived FROM public.trips WHERE id='a0000000-0000-0000-0000-000000000357'), 'Creator can restore');
SELECT * FROM finish();
ROLLBACK;
