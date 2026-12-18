import * as fs from "fs";
import * as path from "path";

describe("Direct share payment update lock in validate_expense_update (Issue #349)", () => {
  const rootDir = path.resolve(__dirname, "../../");
  const setupSql = fs.readFileSync(path.join(rootDir, "supabase-setup.sql"), "utf8");
  const migrationSql = fs.readFileSync(
    path.join(rootDir, "supabase/migrations/20261218010000_lock_direct_share_payment_updates.sql"),
    "utf8",
  );

  for (const [label, sql] of [
    ["supabase-setup.sql", setupSql],
    ["20261218010000_lock_direct_share_payment_updates.sql", migrationSql],
  ] as const) {
    describe(label, () => {
      const fnMatch = sql.match(
        /CREATE OR REPLACE FUNCTION public\.validate_expense_update\(\)[\s\S]*?\$\$;/i,
      );

      it("defines validate_expense_update with a pinned search_path", () => {
        expect(fnMatch).not.toBeNull();
        expect(fnMatch![0]).toMatch(/SET search_path = /i);
      });

      it("rejects direct member updates to shares/payment fields outside mark_share_paid", () => {
        const body = fnMatch![0];
        expect(body).toMatch(
          /IF NOT v_via_rpc THEN[\s\S]*?RAISE EXCEPTION 'Members cannot directly modify shares; use mark_share_paid';/i,
        );
      });

      it("makes paid status and txHash unchangeable once set for both creator and non-creator", () => {
        const body = fnMatch![0];
        const immutabilityMatches = body.match(
          /Cannot modify paid status or transaction hash of an already paid share/g,
        );
        expect(immutabilityMatches).not.toBeNull();
        expect(immutabilityMatches!.length).toBeGreaterThanOrEqual(2);
      });

      it("keeps global payments uniqueness check excluding only the share's own row from mark_share_paid", () => {
        const body = fnMatch![0];
        expect(body).toMatch(
          /FROM public\.payments[\s\S]*?WHERE tx_hash = v_new_share->>'txHash'[\s\S]*?AND \(expense_id <> NEW\.id OR member_id <> \(v_new_share->>'memberId'\)\)/i,
        );
      });
    });
  }
});
