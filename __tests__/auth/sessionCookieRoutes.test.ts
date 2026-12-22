import { GET } from "@/app/api/auth/session/route";
import { issueAccessToken } from "@/lib/auth/jwt";
import { SESSION_COOKIE_NAME } from "@/lib/auth/sessionCookie";

describe("GET /api/auth/session", () => {
  const secret = "test-jwt-secret";
  const walletAddress = "GDQNY3PBOJOKYZSRMK2S7LHHGWZIUISD4QORETLMXEWXBI7KFZZMKTL3";

  beforeEach(() => {
    process.env.SUPABASE_JWT_SECRET = secret;
    jest.spyOn(global, "fetch").mockResolvedValue(Response.json(false));
  });

  afterEach(() => {
    jest.restoreAllMocks();
    delete process.env.SUPABASE_JWT_SECRET;
  });

  it("returns only verified identity and expiry metadata", async () => {
    const { token, expiresAt } = issueAccessToken({
      walletAddress,
      secret,
      ttlSeconds: 3600,
    });
    const response = await GET(new Request("http://localhost/api/auth/session", {
      headers: { cookie: `${SESSION_COOKIE_NAME}=${token}` },
    }));
    const json = await response.json();

    expect(response.status).toBe(200);
    expect(json).toEqual({
      session: {
        walletAddress,
        expiresAt: Date.parse(expiresAt),
      },
    });
    expect(JSON.stringify(json)).not.toContain(token);
    expect(response.headers.get("Cache-Control")).toBe("no-store");
  });

  it("checks token and wallet revocation and clears a revoked cookie", async () => {
    const now = Date.now();
    const { token, jti } = issueAccessToken({ walletAddress, secret, ttlSeconds: 3600, now });
    jest.mocked(fetch).mockResolvedValueOnce(Response.json(true));
    const response = await GET(new Request("http://localhost/api/auth/session", {
      headers: { cookie: `${SESSION_COOKIE_NAME}=${token}` },
    }));

    expect(fetch).toHaveBeenCalledWith(expect.stringMatching(/\/rpc\/settlex_token_revoked$/),
      expect.objectContaining({ body: JSON.stringify({
        p_jti: jti, p_wallet_address: walletAddress, p_issued_at: Math.floor(now / 1000),
      }) }));
    expect(await response.json()).toEqual({ session: null });
    expect(response.headers.get("set-cookie")).toContain("Max-Age=0");
  });

  it("withholds identity without deleting the cookie when the check fails", async () => {
    const { token } = issueAccessToken({ walletAddress, secret, ttlSeconds: 3600 });
    jest.mocked(fetch).mockRejectedValueOnce(new Error("offline"));
    const response = await GET(new Request("http://localhost/api/auth/session", {
      headers: { cookie: `${SESSION_COOKIE_NAME}=${token}` },
    }));
    expect(response.status).toBe(503);
    expect(response.headers.has("set-cookie")).toBe(false);
    expect(await response.json()).not.toHaveProperty("session");
  });

  it("clears an invalid session cookie and reports no session", async () => {
    const response = await GET(new Request("http://localhost/api/auth/session", {
      headers: { cookie: `${SESSION_COOKIE_NAME}=invalid.token.value` },
    }));

    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ session: null });
    expect(response.headers.get("set-cookie")).toContain(`${SESSION_COOKIE_NAME}=`);
  });
});
