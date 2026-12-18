import { recordTripSettlement } from "@/lib/settlement/tripSettlements";
import { requireAuthenticatedClient } from "@/lib/supabase/session";

jest.mock("@/lib/supabase/session", () => ({
  getAuthenticatedClient: jest.fn(async () => null),
  requireAuthenticatedClient: jest.fn(async () => ({})),
}));

describe("recordTripSettlement client helper (Issue #348)", () => {
  const WALLET = "GDQNY3PBOJOKYZSRMK2S7LHHGWZIUISD4QORETLMXEWXBI7KFZZMKTL3";
  const TRIP_ID = "11111111-1111-4111-8111-111111111111";
  const TX_HASH = "b".repeat(64);
  const originalFetch = global.fetch;

  afterEach(() => {
    global.fetch = originalFetch;
    jest.clearAllMocks();
  });

  it("posts settlement payload to /api/settlement/record and maps returned row", async () => {
    const fetchMock = jest.fn(async () => ({
      ok: true,
      status: 200,
      json: async () => ({
        settlement: {
          id: "22222222-2222-4222-8222-222222222222",
          trip_id: TRIP_ID,
          from_member_id: "m-bob",
          to_member_id: "m-alice",
          from_wallet: WALLET,
          to_wallet: "GAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAWHF",
          amount: "10.0000000",
          tx_hash: TX_HASH,
          created_at: "2026-01-01T00:00:00.000Z",
        },
      }),
    }));
    global.fetch = fetchMock as unknown as typeof fetch;

    const result = await recordTripSettlement(WALLET, {
      tripId: TRIP_ID,
      fromMemberId: "m-bob",
      toMemberId: "m-alice",
      amount: "10.0000000",
      txHash: TX_HASH.toUpperCase(),
    });

    expect(requireAuthenticatedClient).toHaveBeenCalledWith(WALLET);
    expect(fetchMock).toHaveBeenCalledWith(
      "/api/settlement/record",
      expect.objectContaining({
        method: "POST",
        credentials: "same-origin",
        body: JSON.stringify({
          tripId: TRIP_ID,
          fromMemberId: "m-bob",
          toMemberId: "m-alice",
          amount: "10.0000000",
          txHash: TX_HASH,
        }),
      }),
    );
    expect(result).toEqual({
      id: "22222222-2222-4222-8222-222222222222",
      tripId: TRIP_ID,
      fromMemberId: "m-bob",
      toMemberId: "m-alice",
      fromWallet: WALLET,
      toWallet: "GAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAWHF",
      amount: "10.0000000",
      txHash: TX_HASH,
      createdAt: "2026-01-01T00:00:00.000Z",
    });
  });

  it("throws the server error message when /api/settlement/record rejects", async () => {
    global.fetch = jest.fn(async () => ({
      ok: false,
      status: 422,
      json: async () => ({ error: "Settlement amount exceeds the outstanding debt" }),
    })) as unknown as typeof fetch;

    await expect(
      recordTripSettlement(WALLET, {
        tripId: TRIP_ID,
        fromMemberId: "m-bob",
        toMemberId: "m-alice",
        amount: "99999999",
        txHash: TX_HASH,
      }),
    ).rejects.toThrow("Settlement amount exceeds the outstanding debt");
  });
});
