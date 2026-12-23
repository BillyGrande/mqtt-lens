import { defineConfig, devices } from "@playwright/test";

// One test, one worker, no retries: the test uses one app and one broker.
// Chromium only (architecture/supply-chain.md, "Browser test dependencies").
export default defineConfig({
  testDir: "./tests",
  workers: 1,
  retries: 0,
  forbidOnly: !!process.env.CI,
  reporter: "list",
  timeout: 600_000,
  expect: { timeout: 20_000 },
  use: {
    baseURL: "http://localhost:4000",
    actionTimeout: 20_000,
    navigationTimeout: 60_000,
    screenshot: "only-on-failure",
  },
  projects: [{ name: "chromium", use: { ...devices["Desktop Chrome"] } }],
});
