import * as fs from "fs";
import * as path from "path";

describe("Creditor-only manual share confirmation (Issue #352)", () => {
  const rootDir = path.resolve(__dirname, "../../");
  const setupSql = fs.readFileSync(path.join(rootDir, "supabase-setup.sql"), "utf8");
  const migrationSql = fs.readFileSync(
    path.join(rootDir, "supabase/migrations/20261218040000_creditor_only_manual_confirmation.sql"),
    "utf8",
  );

  for (const [label, sql] of [
    ["supabase-setup.sql", setupSql],
    ["20261218040000_creditor_only_manual_confirmation.sql", migrationSql],
  ] as const) {
    describe(label, () => {
      for (const fnName of ["mark_share_paid", "mark_share_paid_verified"] as const) {
        it(`${fnName} authorizes the creditor (paid_by_member_id) rather than created_by_wallet for manual confirmation`, () => {
          const fnRegex = new RegExp(
            `CREATE OR REPLACE FUNCTION public\\.${fnName}\\([\\s\\S]*?\\$\\$;`,
            "i",
          );
          const fnMatch = sql.match(fnRegex);
          expect(fnMatch).not.toBeNull();
          const body = fnMatch![0];

          expect(body).toMatch(/SELECT[\s\S]*?paid_by_member_id[\s\S]*?FROM public\.expenses/i);
          expect(body).toMatch(/WHERE m->>'id'\s*=\s*v_paid_by_member_id/i);
          expect(body).toMatch(
            /IF v_creditor_wallet IS NOT NULL AND v_caller_wallet = v_creditor_wallet THEN/i,
          );
          expect(body).not.toMatch(/IF v_caller_wallet = v_creator_wallet THEN/i);
          expect(body).toMatch(/'\{paidBy\}'[\s\S]*?v_caller_wallet/i);
          expect(body).toMatch(/'\{manual\}'[\s\S]*?v_is_manual/i);
          expect(body).toMatch(/INSERT INTO public\.payments\s*\([^)]*paid_by_wallet,\s*manual\)/i);
        });
      }

      it("validate_expense_update permits the creditor via RPC while still blocking direct share updates", () => {
        const fnMatch = sql.match(
          /CREATE OR REPLACE FUNCTION public\.validate_expense_update\(\)[\s\S]*?\$\$;/i,
        );
        expect(fnMatch).not.toBeNull();
        const body = fnMatch![0];

        expect(body).toMatch(/m->>'id'\s*=\s*OLD\.paid_by_member_id/i);
        expect(body).toMatch(/v_via_rpc[\s\S]*?OLD\.paid_by_member_id/i);
        expect(body).toMatch(/RAISE EXCEPTION 'Cannot modify shares belonging to other members';/i);
        expect(body).toMatch(/RAISE EXCEPTION 'Members cannot directly modify shares; use mark_share_paid';/i);
      });
    });
  }
});
