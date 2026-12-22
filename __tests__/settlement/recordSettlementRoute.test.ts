import { POST } from "@/app/api/settlement/record/route";
import { issueAccessToken } from "@/lib/auth/jwt";
import { SESSION_COOKIE_NAME } from "@/lib/auth/sessionCookie";
import { settlementMemo, shareMemo } from "@/lib/stellar/memo";

describe("POST /api/settlement/record (Issue #348)", () => {
  const SECRET = "test-jwt-secret";
  const SERVICE_KEY = "test-service-role-key";
  const ANON_KEY = "test-anon-key";
  const SUPABASE_URL = "https://example.supabase.co";
  const TRIP_ID = "11111111-1111-4111-8111-111111111111";
  const FROM_WALLET = "GDQNY3PBOJOKYZSRMK2S7LHHGWZIUISD4QORETLMXEWXBI7KFZZMKTL3";
  const TO_WALLET = "GAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAWHF";
  const OTHER_WALLET = "GBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB";
  const TX_HASH = "a".repeat(64);
  const originalFetch = global.fetch;

  function authCookie(wallet = FROM_WALLET): string {
    const { token } = issueAccessToken({
      walletAddress: wallet,
      secret: SECRET,
      ttlSeconds: 3600,
    });
    return `${SESSION_COOKIE_NAME}=${token}`;
  }

  function validBody(overrides: Record<string, unknown> = {}) {
    return {
      tripId: TRIP_ID,
      fromMemberId: "m-bob",
      toMemberId: "m-alice",
      amount: "10.0000000",
      txHash: TX_HASH,
      ...overrides,
    };
  }

  function mockFetchFlow(options: {
    tripSettled?: boolean;
    horizonStatus?: number;
    horizonSuccessful?: boolean;
    horizonMemo?: string;
    operations?: Array<Record<string, unknown>>;
    rpcStatus?: number;
    rpcBody?: unknown;
  } = {}) {
    const {
      tripSettled = false,
      horizonStatus = 200,
      horizonSuccessful = true,
      horizonMemo = settlementMemo(TRIP_ID, FROM_WALLET, TO_WALLET),
      operations = [
        {
          type: "payment",
          from: FROM_WALLET,
          to: TO_WALLET,
          amount: "10.0000000",
          asset_type: "native",
        },
      ],
      rpcStatus = 200,
      rpcBody = [
        {
          id: "22222222-2222-4222-8222-222222222222",
          trip_id: TRIP_ID,
          from_member_id: "m-bob",
          to_member_id: "m-alice",
          from_wallet: FROM_WALLET,
          to_wallet: TO_WALLET,
          amount: "10.0000000",
          tx_hash: TX_HASH,
          created_at: "2026-01-01T00:00:00.000Z",
        },
      ],
    } = options;

    const fetchMock = jest.fn(async (input: RequestInfo | URL, _init?: RequestInit) => {
      const url = typeof input === "string" ? input : input.toString();

      if (url.includes("/rest/v1/trips")) {
        return {
          ok: true,
          status: 200,
          json: async () => [
            {
              id: TRIP_ID,
              settled: tripSettled,
              members: [
                { id: "m-bob", name: "Bob", walletAddress: FROM_WALLET },
                { id: "m-alice", name: "Alice", walletAddress: TO_WALLET },
              ],
            },
          ],
        } as Response;
      }

      if (url.includes("/operations")) {
        return {
          ok: true,
          status: 200,
          json: async () => ({ _embedded: { records: operations } }),
        } as Response;
      }

      if (url.includes(`/transactions/${TX_HASH}`)) {
        if (horizonStatus !== 200) {
          return {
            ok: false,
            status: horizonStatus,
            json: async () => ({}),
          } as Response;
        }
        return {
          ok: true,
          status: 200,
          json: async () => ({
            successful: horizonSuccessful,
            ledger: 54321,
            memo: horizonMemo,
            source_account: FROM_WALLET,
            created_at: "2026-01-01T00:00:00Z",
          }),
        } as Response;
      }

      if (url.includes("/rest/v1/rpc/record_trip_settlement")) {
        return {
          ok: rpcStatus >= 200 && rpcStatus < 300,
          status: rpcStatus,
          json: async () => rpcBody,
        } as Response;
      }

      throw new Error(`Unexpected fetch URL: ${url}`);
    });

    global.fetch = fetchMock as unknown as typeof fetch;
    return fetchMock;
  }

  beforeEach(() => {
    process.env.SUPABASE_JWT_SECRET = SECRET;
    process.env.SUPABASE_SERVICE_ROLE_KEY = SERVICE_KEY;
    process.env.NEXT_PUBLIC_SUPABASE_URL = SUPABASE_URL;
    process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY = ANON_KEY;
  });

  afterEach(() => {
    global.fetch = originalFetch;
    delete process.env.SUPABASE_JWT_SECRET;
    delete process.env.SUPABASE_SERVICE_ROLE_KEY;
    jest.restoreAllMocks();
  });

  it("rejects unauthenticated requests without a session cookie", async () => {
    const req = new Request("http://localhost/api/settlement/record", {
      method: "POST",
      body: JSON.stringify(validBody()),
    });

    const res = await POST(req);
    expect(res.status).toBe(401);
  });

  it("rejects cross-origin requests", async () => {
    const req = new Request("http://localhost/api/settlement/record", {
      method: "POST",
      headers: {
        origin: "https://evil.example",
        cookie: authCookie(),
      },
      body: JSON.stringify(validBody()),
    });

    const res = await POST(req);
    expect(res.status).toBe(403);
  });

  it("rejects when a different wallet tries to record another member's settlement", async () => {
    mockFetchFlow();
    const req = new Request("http://localhost/api/settlement/record", {
      method: "POST",
      headers: {
        cookie: authCookie(OTHER_WALLET),
        "content-type": "application/json",
      },
      body: JSON.stringify(validBody()),
    });

    const res = await POST(req);
    expect(res.status).toBe(403);
    const json = await res.json();
    expect(json.error).toMatch(/Only the sender/);
  });

  it("rejects a transaction hash not found on Stellar Horizon", async () => {
    const fetchMock = mockFetchFlow({ horizonStatus: 404 });
    const req = new Request("http://localhost/api/settlement/record", {
      method: "POST",
      headers: {
        cookie: authCookie(),
        "content-type": "application/json",
      },
      body: JSON.stringify(validBody()),
    });

    const res = await POST(req);
    expect(res.status).toBe(404);
    const json = await res.json();
    expect(json.error).toMatch(/not found on Stellar Horizon/i);
    expect(
      fetchMock.mock.calls.some(([u]) => String(u).includes("/rest/v1/rpc/record_trip_settlement")),
    ).toBe(false);
  });

  it("rejects when Horizon transaction failed on ledger", async () => {
    mockFetchFlow({ horizonSuccessful: false });
    const req = new Request("http://localhost/api/settlement/record", {
      method: "POST",
      headers: {
        cookie: authCookie(),
        "content-type": "application/json",
      },
      body: JSON.stringify(validBody()),
    });

    const res = await POST(req);
    expect(res.status).toBe(422);
    const json = await res.json();
    expect(json.error).toMatch(/failed on the Stellar ledger/i);
  });

  it("rejects when Horizon operations do not contain a matching native XLM payment", async () => {
    mockFetchFlow({
      operations: [
        {
          type: "payment",
          from: FROM_WALLET,
          to: TO_WALLET,
          amount: "1.0000000",
          asset_type: "native",
        },
        {
          type: "payment",
          from: FROM_WALLET,
          to: FROM_WALLET,
          amount: "10.0000000",
          asset_type: "native",
        },
      ],
    });
    const req = new Request("http://localhost/api/settlement/record", {
      method: "POST",
      headers: {
        cookie: authCookie(),
        "content-type": "application/json",
      },
      body: JSON.stringify(validBody()),
    });

    const res = await POST(req);
    expect(res.status).toBe(422);
  });

  it("rejects a Horizon transaction carrying a non-matching SettleX memo", async () => {
    mockFetchFlow({ horizonMemo: shareMemo("exp-1", "m-bob") });
    const req = new Request("http://localhost/api/settlement/record", {
      method: "POST",
      headers: {
        cookie: authCookie(),
        "content-type": "application/json",
      },
      body: JSON.stringify(validBody()),
    });

    const res = await POST(req);
    expect(res.status).toBe(422);
    const json = await res.json();
    expect(json.error).toMatch(/memo does not match/i);
  });

  it("rejects when the SQL debt cap rejects an amount above what is owed", async () => {
    mockFetchFlow({
      rpcStatus: 400,
      rpcBody: { message: "Settlement amount exceeds the outstanding debt" },
    });
    const req = new Request("http://localhost/api/settlement/record", {
      method: "POST",
      headers: {
        cookie: authCookie(),
        "content-type": "application/json",
      },
      body: JSON.stringify(validBody()),
    });

    const res = await POST(req);
    expect(res.status).toBe(422);
    const json = await res.json();
    expect(json.error).toMatch(/exceeds the outstanding debt/i);
  });

  it("verifies on Horizon and records via service_role RPC when valid", async () => {
    const fetchMock = mockFetchFlow();
    const req = new Request("http://localhost/api/settlement/record", {
      method: "POST",
      headers: {
        cookie: authCookie(),
        "content-type": "application/json",
      },
      body: JSON.stringify(validBody({ txHash: TX_HASH.toUpperCase() })),
    });

    const res = await POST(req);
    expect(res.status).toBe(200);
    const json = await res.json();
    expect(json.settlement).toMatchObject({
      trip_id: TRIP_ID,
      from_member_id: "m-bob",
      to_member_id: "m-alice",
      amount: "10.0000000",
      tx_hash: TX_HASH,
    });

    const rpcCall = fetchMock.mock.calls.find(([u]) =>
      String(u).includes("/rest/v1/rpc/record_trip_settlement"),
    );
    expect(rpcCall).toBeDefined();
    const [, rpcInit] = rpcCall!;
    expect((rpcInit?.headers as Record<string, string>).Authorization).toBe(`Bearer ${SERVICE_KEY}`);
    expect(JSON.parse(String(rpcInit?.body))).toEqual({
      p_trip_id: TRIP_ID,
      p_from_member_id: "m-bob",
      p_to_member_id: "m-alice",
      p_amount: "10.0000000",
      p_tx_hash: TX_HASH,
      p_caller_wallet: FROM_WALLET,
    });
  });
});
