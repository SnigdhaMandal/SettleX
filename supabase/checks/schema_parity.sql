-- Exercise the PostgREST roles and named arguments on either clean CI database.
BEGIN;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.expenses, public.trips TO authenticated;

SET LOCAL ROLE service_role;
DO $$
BEGIN
    IF public.auth_consume_nonce(p_nonce => 'challenge', p_expires_at => now() + interval '1 minute') IS NOT TRUE THEN
        RAISE EXCEPTION 'Fresh nonce rejected';
    END IF;
    IF public.auth_consume_nonce('challenge', now() + interval '1 minute') IS NOT FALSE THEN
        RAISE EXCEPTION 'Expected exactly one nonce consumption';
    END IF;
    IF (SELECT allowed FROM public.auth_rate_limit(p_key => 'verify', p_limit => 1, p_window_ms => 60000)) IS NOT TRUE THEN
        RAISE EXCEPTION 'First verification throttled';
    END IF;
    IF (SELECT allowed FROM public.auth_rate_limit('verify', 1, 60000)) IS NOT FALSE THEN
        RAISE EXCEPTION 'Expected second verification to be throttled';
    END IF;
    PERFORM public.settlex_revoke_token(p_jti => 'old', p_wallet_address => 'alice', p_expires_at => now() + interval '1 hour');
    PERFORM public.settlex_revoke_wallet(p_wallet_address => 'bob');
    PERFORM public.settlex_revoke_wallet(p_wallet_address => 'charlie', p_ttl_seconds => 46800);
END $$;

SET LOCAL ROLE authenticated;
DO $$
DECLARE
    creator text := 'G' || repeat('A', 55);
    invitee text := 'G' || repeat('B', 55);
    people jsonb := jsonb_build_array(
        jsonb_build_object('id','a','name','Alice','walletAddress',creator),
        jsonb_build_object('id','b','name','Bob','walletAddress',invitee));
    expense uuid := gen_random_uuid();
    trip uuid := gen_random_uuid();
    linked uuid := gen_random_uuid();
BEGIN
    IF has_function_privilege('authenticated','public.auth_consume_nonce(text,timestamptz)','EXECUTE')
       OR has_function_privilege('anon','public.settlex_revoke_token(text,text,timestamptz)','EXECUTE')
       OR has_function_privilege('authenticated','public.settlex_revoke_wallet(text,integer)','EXECUTE') THEN
        RAISE EXCEPTION 'Client can invoke server-only RPCs';
    END IF;
    PERFORM set_config('request.jwt.claims','{"wallet_address":"alice","iat":1,"jti":"old"}',true);
    IF public.settlex_wallet() IS NOT NULL THEN RAISE EXCEPTION 'Token still valid'; END IF;
    PERFORM set_config('request.jwt.claims','{"wallet_address":"bob","iat":1,"jti":"another"}',true);
    IF public.settlex_wallet() IS NOT NULL THEN RAISE EXCEPTION 'Wallet still valid'; END IF;

    PERFORM set_config('request.jwt.claims', jsonb_build_object('wallet_address',creator)::text,true);
    INSERT INTO public.trips (id, name, members, created_by_wallet, member_wallets, updated_at)
    VALUES (trip, 'Trip', people, creator, ARRAY[creator,invitee], '2000-01-01');
    INSERT INTO public.expenses (id, title, total_amount, split_mode, paid_by_member_id,
        members, shares, created_by_wallet, member_wallets, updated_at)
    VALUES (expense, 'Lunch', '10', 'equal', 'a', people,
        jsonb_build_array(jsonb_build_object('memberId','b','name','Bob','walletAddress',invitee,'paid',false,'amount','5')),
        creator, ARRAY[creator,invitee], '2000-01-01');

    PERFORM set_config('request.jwt.claims', jsonb_build_object('wallet_address',invitee)::text,true);
    UPDATE public.expenses SET title = 'Denied' WHERE id = expense;
    IF FOUND THEN RAISE EXCEPTION 'Invitee edited expense'; END IF;
    DELETE FROM public.trips WHERE id = trip;
    IF FOUND THEN RAISE EXCEPTION 'Invitee deleted trip'; END IF;

    PERFORM set_config('request.jwt.claims', jsonb_build_object('wallet_address',creator)::text,true);
    UPDATE public.expenses SET title = 'Dinner' WHERE id = expense AND version = 1;
    UPDATE public.trips SET name = 'Weekend' WHERE id = trip AND version = 1;
    IF NOT EXISTS (SELECT FROM public.expenses WHERE id = expense AND version = 2 AND updated_at = now())
       OR NOT EXISTS (SELECT FROM public.trips WHERE id = trip AND version = 2 AND updated_at = now()) THEN
        RAISE EXCEPTION 'Creator edits or update triggers failed';
    END IF;
    PERFORM public.add_expense_to_trip(trip, expense);
    DELETE FROM public.expenses WHERE id = expense;
    IF NOT FOUND OR EXISTS (SELECT FROM public.trips WHERE id = trip AND expense::text = ANY(expense_ids)) THEN
        RAISE EXCEPTION 'Expense deletion or cleanup failed';
    END IF;
    INSERT INTO public.expenses (id, title, total_amount, split_mode, paid_by_member_id,
        members, shares, created_by_wallet, member_wallets)
    VALUES (linked, 'Breakfast', '10', 'equal', 'a', people,
        jsonb_build_array(jsonb_build_object('memberId','b','name','Bob','walletAddress',invitee,'paid',false,'amount','5')),
        creator, ARRAY[creator,invitee]);
    PERFORM public.add_expense_to_trip(trip, linked);
    DELETE FROM public.trips WHERE id = trip;
    IF EXISTS (SELECT FROM public.expenses WHERE id = linked) THEN
        RAISE EXCEPTION 'Linked expense survived trip deletion';
    END IF;
    IF NOT FOUND THEN RAISE EXCEPTION 'Trip deletion failed'; END IF;
END $$;
ROLLBACK;
