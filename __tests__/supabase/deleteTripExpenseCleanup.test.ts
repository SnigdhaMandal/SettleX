import * as fs from "fs";
import * as path from "path";

describe("Trip and trip-expense deletion cleanup (Issue #355)", () => {
  const rootDir = path.resolve(__dirname, "../../");
  const setupSql = fs.readFileSync(path.join(rootDir, "supabase-setup.sql"), "utf8");
  const migrationSql = fs.readFileSync(
    path.join(rootDir, "supabase/migrations/20261218040000_fix_trip_and_expense_delete_cleanup.sql"),
    "utf8",
  );
  const pgtapSql = fs.readFileSync(
    path.join(rootDir, "supabase/tests/delete_trip_and_expense.test.sql"),
    "utf8",
  );

  for (const [label, sql] of [
    ["supabase-setup.sql", setupSql],
    ["20261218040000_fix_trip_and_expense_delete_cleanup.sql", migrationSql],
  ] as const) {
    describe(label, () => {
      it("marks cleanup_expense_delete as trusted via settlex.via_expense_delete and resets it", () => {
        const fnMatch = sql.match(
          /CREATE OR REPLACE FUNCTION public\.cleanup_expense_delete\(\)[\s\S]*?\$\$;/i,
        );
        expect(fnMatch).not.toBeNull();
        const body = fnMatch![0];

        expect(body).toMatch(/set_config\('settlex\.via_expense_delete',\s*'on',\s*true\)/i);
        expect(body).toMatch(/set_config\('settlex\.via_expense_delete',\s*'off',\s*true\)/i);
        expect(body).toMatch(/settlex\.deleting_trip_id/i);
      });

      it("sets and cleans up settlex.deleting_trip_id in validate_and_cleanup_trip_delete", () => {
        const fnMatch = sql.match(
          /CREATE OR REPLACE FUNCTION public\.validate_and_cleanup_trip_delete\(\)[\s\S]*?\$\$;/i,
        );
        expect(fnMatch).not.toBeNull();
        const body = fnMatch![0];

        expect(body).toMatch(/set_config\('settlex\.deleting_trip_id',\s*OLD\.id::TEXT,\s*true\)/i);
        expect(body).toMatch(/set_config\('settlex\.deleting_trip_id',\s*'',\s*true\)/i);
      });

      it("allows expense_ids removal in validate_trip_update only for nested delete cleanup of deleted expenses", () => {
        const fnMatch = sql.match(
          /CREATE OR REPLACE FUNCTION public\.validate_trip_update\(\)[\s\S]*?\$\$;/i,
        );
        expect(fnMatch).not.toBeNull();
        const body = fnMatch![0];

        expect(body).toMatch(/settlex\.via_expense_delete/i);
        expect(body).toMatch(/pg_catalog\.pg_trigger_depth\(\)\s*>=\s*2/i);
        expect(body).toMatch(/NEW\.expense_ids\s*<@\s*OLD\.expense_ids/i);
        expect(body).toMatch(/FROM public\.expenses e WHERE e\.id::TEXT = eid/i);
        expect(body).toMatch(/RAISE EXCEPTION 'Cannot remove existing expenses from trip';/i);
      });
    });
  }

  it("includes pgTAP coverage for deleting unpaid trip expenses, deleting trips, and blocking direct removals", () => {
    expect(pgtapSql).toMatch(/SELECT plan\(10\);/i);
    expect(pgtapSql).toMatch(/Cannot remove existing expenses from trip/i);
    expect(pgtapSql).toMatch(/Creator can delete an unpaid trip expense/i);
    expect(pgtapSql).toMatch(/Creator can delete a trip whose expenses are all unpaid/i);
    expect(pgtapSql).toMatch(/SELECT \* FROM finish\(\);/i);
  });
});
