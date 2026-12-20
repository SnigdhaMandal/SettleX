BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(7);
SELECT set_config('request.jwt.claims', json_build_object('wallet_address', repeat('G',56), 'iat', 1900000000)::text, true);

INSERT INTO public.expenses (id, title, total_amount, split_mode, paid_by_member_id,
                             members, shares, created_by_wallet, member_wallets)
VALUES ('e0000000-0000-0000-0000-000000000358', 'Dinner', '10', 'equal', 'a',
        jsonb_build_array(jsonb_build_object('id','a','name','Alice','walletAddress',repeat('G',56)),
                          jsonb_build_object('id','b','name','Bob','walletAddress','G'||repeat('B',55))),
        jsonb_build_array(jsonb_build_object('memberId','b','name','Bob','amount','5','paid',false,
                                             'walletAddress','G'||repeat('B',55))),
        repeat('G',56), ARRAY[repeat('G',56),'G'||repeat('B',55)]);

SELECT set_config('request.jwt.claims', json_build_object('wallet_address','G'||repeat('B',55))::text, true);
UPDATE public.expenses SET accepted_wallets=member_wallets WHERE id='e0000000-0000-0000-0000-000000000358';
SELECT throws_ok($$SELECT public.update_expense(id,version,'No','','10','equal','a',members)
                  FROM public.expenses WHERE id='e0000000-0000-0000-0000-000000000358'$$,
    'Only the expense creator can edit this expense', 'Another member cannot edit');

SELECT set_config('request.jwt.claims', json_build_object('wallet_address',repeat('G',56))::text, true);
SELECT ok((SELECT title='Lunch' AND cardinality(accepted_wallets)=2
           FROM public.update_expense('e0000000-0000-0000-0000-000000000358',1,'Lunch','','10','equal','a',
               (SELECT members FROM public.expenses WHERE id='e0000000-0000-0000-0000-000000000358'))),
          'Title-only corrections preserve consent');

SELECT is((SELECT count(*) FROM public.update_expense('e0000000-0000-0000-0000-000000000358',1,'Stale','','10','equal','a',
               (SELECT members FROM public.expenses WHERE id='e0000000-0000-0000-0000-000000000358'))),
          0::bigint, 'A stale version cannot overwrite a newer edit');

SELECT ok((SELECT accepted_wallets=ARRAY[created_by_wallet] AND version=3 AND total_amount='11'
           FROM public.update_expense('e0000000-0000-0000-0000-000000000358',2,'Lunch','','11','custom','a',
               jsonb_build_array(
                   jsonb_build_object('id','a','name','Alice','walletAddress',repeat('G',56),'weight',1),
                   jsonb_build_object('id','b','name','Bob','walletAddress','G'||repeat('B',55),'weight',2),
                   jsonb_build_object('id','c','name','Cam','walletAddress','G'||repeat('C',55),'weight',3)))),
          'Changing the amount, members and split resets acceptance');
SELECT is((SELECT shares->0->>'amount' FROM public.expenses WHERE id='e0000000-0000-0000-0000-000000000358'),
          '3.6666667', 'Largest remainder receives the extra stroop');
SELECT is((SELECT shares->1->>'amount' FROM public.expenses WHERE id='e0000000-0000-0000-0000-000000000358'),
          '5.5000000', 'New member has the correct share');

INSERT INTO public.payments(tx_hash,expense_id,member_id,paid_by_wallet)
VALUES (repeat('c',64),'e0000000-0000-0000-0000-000000000358','b','G'||repeat('B',55));
SELECT throws_ok($$SELECT public.update_expense(id,version,'Too late','','12','equal','a',members)
                  FROM public.expenses WHERE id='e0000000-0000-0000-0000-000000000358'$$,
    'Cannot edit an expense with a recorded or pending payment', 'First payment freezes the expense');
SELECT * FROM finish();
ROLLBACK;
