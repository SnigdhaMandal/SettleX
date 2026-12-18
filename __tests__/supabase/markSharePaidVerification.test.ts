import * as fs from "fs";
import * as path from "path";

describe("mark_share_paid verification SQL safeguards (Issue #350)", () => {
  const rootDir = path.resolve(__dirname, "../../");
  const setupSql = fs.readFileSync(path.join(rootDir, "supabase-setup.sql"), "utf8");
  const migrationSql = fs.readFileSync(
    path.join(rootDir, "supabase/migrations/20261218020000_mark_share_paid_verification.sql"),
    "utf8",
  );

  for (const [label, sql] of [
    ["supabase-setup.sql", setupSql],
    ["20261218020000_mark_share_paid_verification.sql", migrationSql],
  ] as const) {
    describe(label, () => {
      it("marks direct mark_share_paid calls as claimed and unverified (paid = false)", () => {
        const fnMatch = sql.match(
          /CREATE OR REPLACE FUNCTION public\.mark_share_paid\([\s\S]*?\$\$;/i,
        );
        expect(fnMatch).not.toBeNull();
        const body = fnMatch![0];
        expect(body).toMatch(/pg_catalog\.jsonb_set\([^)]*?'\{paid\}'[^)]*?'false'::jsonb/i);
        expect(body).toMatch(/'\{claimed\}'[^)]*?'true'::jsonb/i);
        expect(body).toMatch(/'\{verified\}'[^)]*?'false'::jsonb/i);
      });

      it("restricts mark_share_paid_verified to service_role and marks shares paid and verified", () => {
        const fnMatch = sql.match(
          /CREATE OR REPLACE FUNCTION public\.mark_share_paid_verified\([\s\S]*?\$\$;/i,
        );
        expect(fnMatch).not.toBeNull();
        const body = fnMatch![0];
        expect(body).toMatch(/pg_catalog\.jsonb_set\([^)]*?'\{paid\}'[^)]*?'true'::jsonb/i);
        expect(body).toMatch(/'\{claimed\}'[^)]*?'false'::jsonb/i);
        expect(body).toMatch(/'\{verified\}'[^)]*?'true'::jsonb/i);
        expect(sql).toMatch(
          /REVOKE ALL ON FUNCTION public\.mark_share_paid_verified\(UUID,\s*TEXT,\s*TEXT,\s*TEXT\) FROM PUBLIC, anon, authenticated;\s*GRANT EXECUTE ON FUNCTION public\.mark_share_paid_verified\(UUID,\s*TEXT,\s*TEXT,\s*TEXT\) TO service_role;/i,
        );
      });
    });
  }
});
