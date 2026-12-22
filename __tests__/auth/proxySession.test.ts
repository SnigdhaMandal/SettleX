import { getAuthenticatedClient, hasProvenSession, onSessionChange } from "@/lib/supabase/session";

jest.mock("@/lib/freighter", () => ({ signXDR: jest.fn() }));
jest.mock("@supabase/supabase-js", () => ({
  createClient: jest.fn(() => ({ removeAllChannels: jest.fn() })),
}));

it("invalidates the current session once and ignores a late 401 after signing in again", async () => {
  const walletAddress = "wallet";
  const url = `${process.env.NEXT_PUBLIC_SUPABASE_URL}/rest/v1/users`;
  const lookup = () => Response.json({ session: { walletAddress, expiresAt: Date.now() + 60000 } });
  const requests = jest.spyOn(global, "fetch").mockResolvedValueOnce(lookup());
  const listener = jest.fn();
  const unsubscribe = onSessionChange(listener);
  Object.defineProperty(global, "window", {
    configurable: true,
    value: { location: { origin: "http://localhost" } },
  });
  try {
    await getAuthenticatedClient(walletAddress, { interactive: false });
    const { createClient } = require("@supabase/supabase-js");
    const proxyFetch = createClient.mock.calls[0][2].global.fetch;
    requests.mockResolvedValueOnce(new Response(null, { status: 503 }));
    await proxyFetch(url);
    expect(hasProvenSession(walletAddress)).toBe(true);

    let release!: (response: Response) => void;
    requests.mockReturnValueOnce(new Promise<Response>((resolve) => { release = resolve; }));
    const delayed = proxyFetch(url);
    requests.mockResolvedValueOnce(new Response(null, { status: 401 }));
    expect((await proxyFetch(url)).status).toBe(401);
    expect(hasProvenSession(walletAddress)).toBe(false);
    expect(listener).toHaveBeenCalledWith(walletAddress);

    requests.mockResolvedValueOnce(lookup());
    await getAuthenticatedClient(walletAddress, { interactive: false });
    release(new Response(null, { status: 401 }));
    await delayed;
    expect(hasProvenSession(walletAddress)).toBe(true);
    expect(listener).toHaveBeenCalledTimes(1);
  } finally {
    unsubscribe();
    requests.mockRestore();
    Reflect.deleteProperty(global, "window");
  }
});
