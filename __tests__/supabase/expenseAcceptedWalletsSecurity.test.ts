import * as fs from "fs";
import * as path from "path";

describe("Trip-linked expense accepted_wallets protection (Issue #351)", () => {
  const rootDir = path.resolve(__dirname, "../../");
  const setupSql = fs.readFileSync(path.join(rootDir, "supabase-setup.sql"), "utf8");
  const migrationSql = fs.readFileSync(
    path.join(rootDir, "supabase/migrations/20261218030000_expense_accepted_wallets_trip_sync.sql"),
    "utf8",
  );

  for (const [label, sql] of [
    ["supabase-setup.sql", setupSql],
    ["20261218030000_expense_accepted_wallets_trip_sync.sql", migrationSql],
  ] as const) {
    describe(label, () => {
      const validateFn = sql.match(
        /CREATE OR REPLACE FUNCTION public\.validate_expense_update\(\)[\s\S]*?\$\$;/i,
      );
      const syncFn = sql.match(
        /CREATE OR REPLACE FUNCTION public\.sync_trip_expenses_accepted_wallets\(\)[\s\S]*?\$\$;/i,
      );

      it("does not skip accepted_wallets checks for accepted trip members", () => {
        expect(validateFn).not.toBeNull();
        const body = validateFn![0];
        expect(body).not.toMatch(/AND NOT EXISTS \(\s*SELECT 1 FROM public\.trips t/i);
      });

      it("only allows a member to add or remove their own wallet unless running inside the trip sync trigger", () => {
        const body = validateFn![0];
        expect(body).toMatch(/pg_catalog\.array_append\(OLD\.accepted_wallets,\s*v_caller\)/i);
        expect(body).toMatch(/pg_catalog\.array_append\(NEW\.accepted_wallets,\s*v_caller\)/i);
        expect(body).toMatch(/settlex\.via_trip_sync/i);
        expect(body).toMatch(/pg_catalog\.pg_trigger_depth\(\)\s*>=\s*2/i);
      });

      it("marks sync_trip_expenses_accepted_wallets as trusted nested trigger execution and cleans up the GUC", () => {
        expect(syncFn).not.toBeNull();
        const body = syncFn![0];
        expect(body).toMatch(/SECURITY DEFINER/i);
        expect(body).toMatch(/SET search_path = ''/i);
        expect(body).toMatch(/set_config\('settlex\.via_trip_sync',\s*'on',\s*true\)/i);
        expect(body).toMatch(/set_config\('settlex\.via_trip_sync',\s*'off',\s*true\)/i);
      });
    });
  }
});
