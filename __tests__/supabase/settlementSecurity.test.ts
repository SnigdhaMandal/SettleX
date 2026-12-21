import * as fs from "fs";
import * as path from "path";

describe("Settlement SQL debt cap and server-only restriction (Issue #348)", () => {
  const rootDir = path.resolve(__dirname, "../../");
  const setupSql = fs.readFileSync(path.join(rootDir, "supabase-setup.sql"), "utf8");
  const migrationSql = fs.readFileSync(
    path.join(rootDir, "supabase/migrations/20261218000000_settlement_debt_cap_and_server_only.sql"),
    "utf8",
  );

  for (const [label, sql] of [
    ["supabase-setup.sql", setupSql],
    ["20261218000000_settlement_debt_cap_and_server_only.sql", migrationSql],
  ] as const) {
    describe(label, () => {
      it("revokes record_trip_settlement from authenticated and grants only to service_role", () => {
        expect(sql).toMatch(
          /REVOKE ALL ON FUNCTION public\.record_trip_settlement\(UUID,\s*TEXT,\s*TEXT,\s*TEXT,\s*TEXT,\s*TEXT\) FROM PUBLIC, anon, authenticated;\s*GRANT EXECUTE ON FUNCTION public\.record_trip_settlement\(UUID,\s*TEXT,\s*TEXT,\s*TEXT,\s*TEXT,\s*TEXT\) TO service_role;/i,
        );
        expect(sql).not.toMatch(
          /GRANT EXECUTE ON FUNCTION public\.record_trip_settlement[^;]*\bTO\b[^;]*\bauthenticated\b/i,
        );
      });

      it("drops the legacy 5-argument overload before defining the 6-argument function", () => {
        expect(sql).toMatch(
          /DROP FUNCTION IF EXISTS public\.record_trip_settlement\(UUID,\s*TEXT,\s*TEXT,\s*TEXT,\s*TEXT\);/i,
        );
      });

      it("locks the trip row FOR UPDATE and caps settlement amount at outstanding debt", () => {
        expect(sql).toMatch(/SELECT \* INTO v_trip FROM public\.trips WHERE id = p_trip_id FOR UPDATE;/i);
        expect(sql).toMatch(/LEAST\(-v_from_balance,\s*v_to_balance\)/i);
        expect(sql).toMatch(/Settlement amount exceeds the outstanding debt/i);
      });
    });
  }
});
