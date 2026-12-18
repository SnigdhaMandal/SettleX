import * as fs from "fs";
import * as path from "path";

describe("Accepted members leaving trips/expenses & open-debt guard (Issue #354)", () => {
  const rootDir = path.resolve(__dirname, "../../");
  const setupSql = fs.readFileSync(path.join(rootDir, "supabase-setup.sql"), "utf8");
  const migrationSql = fs.readFileSync(
    path.join(rootDir, "supabase/migrations/20261218040000_leave_trip_and_open_debts.sql"),
    "utf8",
  );
  const pgtapSql = fs.readFileSync(
    path.join(rootDir, "supabase/tests/leave_trip_accepted_member.test.sql"),
    "utf8",
  );

  for (const [label, sql] of [
    ["supabase-setup.sql", setupSql],
    ["20261218040000_leave_trip_and_open_debts.sql", migrationSql],
  ] as const) {
    describe(label, () => {
      it("allows accepted_wallets self-removal in validate_trip_update only via RPC and still validates declined_wallets", () => {
        const fnMatch = sql.match(
          /CREATE OR REPLACE FUNCTION public\.validate_trip_update\(\)[\s\S]*?\$\$;/i,
        );
        expect(fnMatch).not.toBeNull();
        const body = fnMatch![0];

        expect(body).toMatch(/settlex\.via_rpc/i);
        expect(body).toMatch(/v_via_rpc[\s\S]*?v_caller = ANY\(OLD\.accepted_wallets\)/i);
        expect(body).toMatch(/pg_catalog\.array_append\(NEW\.accepted_wallets,\s*v_caller\)/i);
        expect(body).toMatch(/IF NEW\.declined_wallets IS NOT DISTINCT FROM OLD\.declined_wallets THEN\s*RETURN NEW;\s*END IF;/i);
      });

      it("requires v_via_rpc in validate_expense_update for accepted_wallets self-removal", () => {
        const fnMatch = sql.match(
          /CREATE OR REPLACE FUNCTION public\.validate_expense_update\(\)[\s\S]*?\$\$;/i,
        );
        expect(fnMatch).not.toBeNull();
        const body = fnMatch![0];

        expect(body).toMatch(/v_via_rpc[\s\S]*?v_caller = ANY\(OLD\.accepted_wallets\)/i);
      });

      it("checks open debts/unpaid shares for accepted members and sets/cleans settlex.via_rpc in decline_invitation", () => {
        const fnMatch = sql.match(
          /CREATE OR REPLACE FUNCTION public\.decline_invitation\([\s\S]*?\$\$;/i,
        );
        expect(fnMatch).not.toBeNull();
        const body = fnMatch![0];

        expect(body).toMatch(/Cannot leave expense with an unpaid share/i);
        expect(body).toMatch(/Cannot leave trip with open debts/i);
        expect(body).toMatch(/set_config\('settlex\.via_rpc',\s*'on',\s*true\)/i);
        expect(body).toMatch(/set_config\('settlex\.via_rpc',\s*'off',\s*true\)/i);
      });
    });
  }

  it("includes pgTAP coverage for leaving trips with and without open debts", () => {
    expect(pgtapSql).toMatch(/SELECT plan\(10\);/i);
    expect(pgtapSql).toMatch(/Cannot leave trip with open debts/i);
    expect(pgtapSql).toMatch(/Accepted member with zero net debt can leave trip/i);
    expect(pgtapSql).toMatch(/SELECT \* FROM finish\(\);/i);
  });
});
