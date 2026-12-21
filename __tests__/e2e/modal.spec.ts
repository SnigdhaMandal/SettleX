import { expect, test } from "@playwright/test";
import { Keypair } from "@stellar/stellar-sdk";

test.beforeEach(async ({ page }) => {
  const wallet = Keypair.random();
  const address = wallet.publicKey();
  const now = new Date().toISOString();
  const user = {
    id: crypto.randomUUID(),
    wallet_address: address,
    display_name: "Traveler",
    created_at: now,
    updated_at: now,
    last_login_at: now,
  };

  await page.addInitScript(({ address, secret }) => {
    window.__SETTLEX_E2E_WALLET_SECRET = secret;
    localStorage.setItem("settlex:publicKey", address);
    localStorage.setItem("settlex:walletId", "settlex-e2e-wallet");
  }, { address, secret: wallet.secret() });

  await page.route("**/api/auth/session", (route) => route.fulfill({
    json: { session: { walletAddress: address, expiresAt: Date.now() + 3_600_000 } },
  }));
  await page.route("**/api/supabase/rest/v1/**", (route) => route.fulfill({
    json: new URL(route.request().url()).pathname.endsWith("/users") ? user : [],
  }));
  await page.route("https://horizon-testnet.stellar.org/**", (route) =>
    route.fulfill({ json: { balances: [] } }),
  );
});

for (const { layout, width, height } of [
  { layout: "desktop", width: 1280, height: 900 },
  { layout: "mobile", width: 390, height: 844 },
]) {
  test.describe(layout, () => {
    test.use({ viewport: { width, height } });

    for (const { path, title, label } of [
      { path: "/trips", title: "New Trip", label: "Trip name" },
      { path: "/expenses", title: "New Expense", label: "Expense title" },
    ]) {
      test(`${title} stays interactive above the backdrop`, async ({ page }) => {
        await page.goto(path);
        const opener = page.getByRole("button", { name: title });
        await opener.click();

        const dialog = page.getByRole("dialog");
        const input = dialog.getByLabel(label);
        await input.click();
        await expect(input).toBeFocused();
        await input.fill("Weekend trip");
        await expect(dialog).toBeVisible();

        // Wait for the entry animation to settle before checking alignment.
        await expect(async () => {
          const box = await dialog.boundingBox();
          if (!box) throw new Error("Dialog closed during interaction");
          expect(box.x + box.width / 2).toBeCloseTo(width / 2, 0);
          if (layout === "desktop") {
            expect(box.y + box.height / 2).toBeCloseTo(height / 2, 0);
          } else {
            expect(box.y + box.height).toBeCloseTo(height, 0);
          }
        }).toPass({ timeout: 3000 });

        await page.keyboard.press("Escape");
        await expect(dialog).toBeHidden();
        await expect(opener).toBeFocused();
      });
    }
  });
}
