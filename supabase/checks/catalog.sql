-- Stable catalog output for diffing two databases. Ignore internal OIDs and
-- physical column positions (upgrades can append columns in a different order).
SELECT relname, relrowsecurity, relacl FROM pg_class
WHERE relnamespace = 'public'::regnamespace AND relkind = 'r' ORDER BY relname;

SELECT table_name, column_name, udt_name, is_nullable, column_default
FROM information_schema.columns WHERE table_schema = 'public' ORDER BY 1, 2;

SELECT conrelid::regclass::text, pg_get_constraintdef(oid) FROM pg_constraint
WHERE connamespace = 'public'::regnamespace ORDER BY 1, 2;

SELECT indexdef FROM pg_indexes WHERE schemaname = 'public' ORDER BY 1;
SELECT * FROM pg_policies WHERE schemaname = 'public' ORDER BY tablename, policyname;

SELECT pg_get_functiondef(oid), proacl FROM pg_proc
WHERE pronamespace = 'public'::regnamespace AND prokind = 'f' ORDER BY 1;

SELECT pg_get_triggerdef(oid), tgenabled FROM pg_trigger
WHERE NOT tgisinternal AND tgrelid IN (
    SELECT oid FROM pg_class WHERE relnamespace = 'public'::regnamespace
) ORDER BY 1;
