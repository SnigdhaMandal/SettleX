import { POST } from "@/app/api/payment/mark-paid/route";
import { issueAccessToken } from "@/lib/auth/jwt";
import { SESSION_COOKIE_NAME } from "@/lib/auth/sessionCookie";
import { settlementMemo, shareMemo } from "@/lib/stellar/memo";

describe("POST /api/payment/mark-paid (Issue #350)", () => {
  const SECRET = "test-jwt-secret";
  const SERVICE_KEY = "test-service-role-key";
  const ANON_KEY = "test-anon-key";
  const SUPABASE_URL = "https://example.supabase.co";
  const EXPENSE_ID = "11111111-1111-4111-8111-111111111111";
  const DEBTOR_WALLET = "GDQNY3PBOJOKYZSRMK2S7LHHGWZIUISD4QORETLMXEWXBI7KFZZMKTL3";
  const CREDITOR_WALLET = "GAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAWHF";
  const OTHER_WALLET = "GBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB";
  const TX_HASH = "a".repeat(64);
  const originalFetch = global.fetch;

  function authCookie(wallet = DEBTOR_WALLET): string {
    const { token } = issueAccessToken({
      walletAddress: wallet,
      secret: SECRET,
      ttlSeconds: 3600,
    });
    return `${SESSION_COOKIE_NAME}=${token}`;
  }

  function validBody(overrides: Record<string, unknown> = {}) {
    return {
      expenseId: EXPENSE_ID,
      memberId: "m-bob",
      txHash: TX_HASH,
      ...overrides,
    };
  }

  function mockFetchFlow(options: {
    sharePaid?: boolean;
    createdByWallet?: string;
    horizonStatus?: number;
    horizonSuccessful?: boolean;
    horizonMemo?: string;
    operations?: Array<Record<string, unknown>>;
    rpcStatus?: number;
    rpcBody?: unknown;
  } = {}) {
    const {
      sharePaid = false,
      createdByWallet = CREDITOR_WALLET,
      horizonStatus = 200,
      horizonSuccessful = true,
      horizonMemo = shareMemo(EXPENSE_ID, "m-bob"),
      operations = [
        {
          type: "payment",
          from: DEBTOR_WALLET,
          to: CREDITOR_WALLET,
          amount: "25.0000000",
          asset_type: "native",
        },
      ],
      rpcStatus = 200,
      rpcBody = [
        {
          id: EXPENSE_ID,
          title: "Dinner",
          total_amount: "50.0000000",
          currency: "XLM",
          split_mode: "equal",
          paid_by_member_id: "m-alice",
          created_by_wallet: createdByWallet,
          members: [
            { id: "m-alice", name: "Alice", walletAddress: CREDITOR_WALLET },
            { id: "m-bob", name: "Bob", walletAddress: DEBTOR_WALLET },
          ],
          shares: [
            {
              memberId: "m-bob",
              name: "Bob",
              walletAddress: DEBTOR_WALLET,
              amount: "25.0000000",
              paid: true,
              claimed: false,
              verified: true,
              txHash: TX_HASH,
              paidBy: DEBTOR_WALLET,
              markedAt: "2026-01-01T00:00:00Z",
              manual: false,
            },
          ],
          settled: true,
          version: 2,
          member_wallets: [CREDITOR_WALLET, DEBTOR_WALLET],
          accepted_wallets: [CREDITOR_WALLET, DEBTOR_WALLET],
          declined_wallets: [],
          created_at: "2026-01-01T00:00:00.000Z",
        },
      ],
    } = options;

    const fetchMock = jest.fn(async (input: RequestInfo | URL, _init?: RequestInit) => {
      const url = typeof input === "string" ? input : input.toString();

      if (url.includes("/rest/v1/expenses")) {
        return {
          ok: true,
          status: 200,
          json: async () => [
            {
              id: EXPENSE_ID,
              paid_by_member_id: "m-alice",
              created_by_wallet: createdByWallet,
              members: [
                { id: "m-alice", name: "Alice", walletAddress: CREDITOR_WALLET },
                { id: "m-bob", name: "Bob", walletAddress: DEBTOR_WALLET },
              ],
              shares: [
                {
                  memberId: "m-bob",
                  name: "Bob",
                  walletAddress: DEBTOR_WALLET,
                  amount: "25.0000000",
                  paid: sharePaid,
                },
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
            source_account: DEBTOR_WALLET,
            created_at: "2026-01-01T00:00:00Z",
          }),
        } as Response;
      }

      if (url.includes("/rest/v1/rpc/mark_share_paid_verified")) {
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
    const req = new Request("http://localhost/api/payment/mark-paid", {
      method: "POST",
      body: JSON.stringify(validBody()),
    });

    const res = await POST(req);
    expect(res.status).toBe(401);
  });

  it("rejects cross-origin requests", async () => {
    const req = new Request("http://localhost/api/payment/mark-paid", {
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

  it("rejects callers who are neither the expense creditor nor the share owner", async () => {
    mockFetchFlow();
    const req = new Request("http://localhost/api/payment/mark-paid", {
      method: "POST",
      headers: {
        cookie: authCookie(OTHER_WALLET),
        "content-type": "application/json",
      },
      body: JSON.stringify(validBody()),
    });

    const res = await POST(req);
    expect(res.status).toBe(403);
  });

  it("rejects an expense creator who is not the creditor (Issue #352)", async () => {
    mockFetchFlow({ createdByWallet: OTHER_WALLET });
    const req = new Request("http://localhost/api/payment/mark-paid", {
      method: "POST",
      headers: {
        cookie: authCookie(OTHER_WALLET),
        "content-type": "application/json",
      },
      body: JSON.stringify(validBody()),
    });

    const res = await POST(req);
    expect(res.status).toBe(403);
  });

  it("allows the creditor to confirm a share even when another user created the expense (Issue #352)", async () => {
    const fetchMock = mockFetchFlow({ createdByWallet: OTHER_WALLET });
    const req = new Request("http://localhost/api/payment/mark-paid", {
      method: "POST",
      headers: {
        cookie: authCookie(CREDITOR_WALLET),
        "content-type": "application/json",
      },
      body: JSON.stringify(validBody()),
    });

    const res = await POST(req);
    expect(res.status).toBe(200);
    const rpcCall = fetchMock.mock.calls.find(([u]) =>
      String(u).includes("/rest/v1/rpc/mark_share_paid_verified"),
    );
    expect(rpcCall).toBeDefined();
    expect(JSON.parse(String(rpcCall![1]?.body))).toMatchObject({
      p_caller_wallet: CREDITOR_WALLET,
    });
  });

  it("rejects a random transaction hash not found on Stellar Horizon without marking paid", async () => {
    const fetchMock = mockFetchFlow({ horizonStatus: 404 });
    const req = new Request("http://localhost/api/payment/mark-paid", {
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
      fetchMock.mock.calls.some(([u]) => String(u).includes("/rest/v1/rpc/mark_share_paid_verified")),
    ).toBe(false);
  });

  it("rejects transactions that failed on the Stellar ledger", async () => {
    mockFetchFlow({ horizonSuccessful: false });
    const req = new Request("http://localhost/api/payment/mark-paid", {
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

  it("rejects transactions whose operations do not match the share amount and wallets", async () => {
    mockFetchFlow({
      operations: [
        {
          type: "payment",
          from: DEBTOR_WALLET,
          to: CREDITOR_WALLET,
          amount: "1.0000000",
          asset_type: "native",
        },
      ],
    });
    const req = new Request("http://localhost/api/payment/mark-paid", {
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

  it("rejects transactions with a mismatched SettleX memo", async () => {
    mockFetchFlow({ horizonMemo: settlementMemo("trip-1", DEBTOR_WALLET, CREDITOR_WALLET) });
    const req = new Request("http://localhost/api/payment/mark-paid", {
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

  it("verifies on Horizon and marks share paid via service_role RPC when valid", async () => {
    const fetchMock = mockFetchFlow();
    const req = new Request("http://localhost/api/payment/mark-paid", {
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
    expect(json.expense.shares[0]).toMatchObject({
      paid: true,
      verified: true,
      claimed: false,
      txHash: TX_HASH,
    });

    const rpcCall = fetchMock.mock.calls.find(([u]) =>
      String(u).includes("/rest/v1/rpc/mark_share_paid_verified"),
    );
    expect(rpcCall).toBeDefined();
    const [, rpcInit] = rpcCall!;
    expect((rpcInit?.headers as Record<string, string>).Authorization).toBe(`Bearer ${SERVICE_KEY}`);
    expect(JSON.parse(String(rpcInit?.body))).toEqual({
      p_expense_id: EXPENSE_ID,
      p_member_id: "m-bob",
      p_tx_hash: TX_HASH,
      p_caller_wallet: DEBTOR_WALLET,
    });
  });
});
