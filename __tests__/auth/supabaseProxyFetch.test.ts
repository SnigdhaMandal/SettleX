import { requireAuthenticatedClient } from "@/lib/supabase/session";

jest.mock("@/lib/freighter", () => ({ signXDR: jest.fn() }));

it("forwards an expense POST through the same-origin proxy without a streamed body", async () => {
  const origin = "https://settlex.example";
  Object.defineProperty(globalThis, "window", { configurable: true, value: { location: { origin } } });
  const expense = {
    title: "Café ☕",
    total_amount: "12",
    split_mode: "equal",
    paid_by_member_id: "alice",
    created_by_wallet: "wallet",
  };
  const requests: Request[] = [];
  const fetchSpy = jest.spyOn(globalThis, "fetch")
    .mockResolvedValueOnce(Response.json({
      session: { walletAddress: "wallet", expiresAt: Date.now() + 60_000 },
    }))
    .mockImplementation(async (url, init) => {
      // Native Request rejects a ReadableStream without duplex, just like fetch.
      requests.push(new Request(url, init));
      return Response.json([expense], { status: 201 });
    });

  try {
    const client = await requireAuthenticatedClient("wallet");
    const { error } = await client.from("expenses").insert(expense).select("title");
    expect(error).toBeNull();
    expect(requests).toHaveLength(1);
    const [request] = requests;
    expect(request.url).toBe(`${origin}/api/supabase/rest/v1/expenses?select=title`);
    expect(request.method).toBe("POST");
    expect(request.headers.has("authorization")).toBe(false);
    expect(request.headers.has("apikey")).toBe(false);
    expect(await request.json()).toEqual(expense);
  } finally {
    fetchSpy.mockRestore();
    Reflect.deleteProperty(globalThis, "window");
  }
});
