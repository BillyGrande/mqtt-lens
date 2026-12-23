// The /live socket and the end of a session in the browser (ml-40j.9, criterion 4;
// features/sessions.md). Real Keycloak, real EMQX, real Chromium, through e2e/stack.exs.
// A refused WebSocket writes a console error in Chromium, so this test does not fail on
// console errors (topics_xss.spec.ts does). It fails on page errors and CSP violations.
import { test, expect, type Page } from "@playwright/test";
import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { createInterface } from "node:readline";

const root = join(__dirname, "..", "..");
const home = "http://localhost:4000/";
const loginPage = "http://localhost:4000/login";
const connected = "[data-phx-main].phx-connected";

// Starts e2e/stack.exs. `next` gives its next reply line.
function startStack() {
  const child = spawn("mix", ["run", "--no-start", "e2e/stack.exs"], {
    cwd: root,
    env: { ...process.env, MIX_ENV: "test" },
  });
  const replies: any[] = [];
  const output: string[] = [];
  let exited: number | null | undefined;
  createInterface({ input: child.stdout }).on("line", (line) => {
    if (line.startsWith("E2E ")) replies.push(JSON.parse(line.slice(4)));
    else output.push(line);
  });
  child.stderr.on("data", (data) => output.push(String(data)));
  const done = new Promise<void>((resolve) =>
    child.on("exit", (code) => {
      exited = code;
      resolve();
    }),
  );

  const next = async () => {
    await expect
      .poll(() => replies.length > 0 || exited !== undefined, { timeout: 120_000 })
      .toBe(true);
    if (replies.length === 0)
      throw new Error(`e2e/stack.exs stopped (exit ${exited})\n${output.slice(-40).join("\n")}`);
    return replies.shift();
  };

  return {
    next,
    async command(name: "wipe" | "end" | "down" | "up") {
      child.stdin.write(`${name}\n`);
      expect(await next()).toEqual({ done: name });
    },
    async stop() {
      child.stdin.end();
      await done;
    },
  };
}

function password(username: string): string {
  const realm = JSON.parse(readFileSync(join(root, "deploy/keycloak/realm-example.json"), "utf8"));
  return realm.users.find((user: any) => user.username === username).credentials[0].value;
}

async function logIn(page: Page) {
  await page.goto("/");
  // Keycloak can still have the browser session of the previous login.
  if (page.url() !== home) {
    await page.getByRole("button", { name: "Log in" }).click();
    await page.waitForURL((url) => url.pathname !== "/auth/login" && url.pathname !== "/login");
    if (page.url() !== home) {
      await page.locator("#username").fill("dev-user");
      await page.locator("#password").fill(password("dev-user"));
      await page.locator("#kc-login").click();
    }
    await page.waitForURL(home);
  }
  await expect(page.locator(connected)).toBeVisible();
}

// A mark that a page load removes.
const mark = (page: Page) => page.evaluate(() => ((window as any).sameDocument = true));
const sameDocument = (page: Page) => page.evaluate(() => (window as any).sameDocument === true);
const disconnect = (page: Page) =>
  page.evaluate(() => new Promise<void>((done) => (window as any).liveSocket.disconnect(done)));
const reconnect = (page: Page) => page.evaluate(() => (window as any).liveSocket.connect());

test("the page goes to /login only when its session ended", async ({ page }) => {
  const problems: string[] = [];
  page.on("pageerror", (error) => problems.push(`page error: ${error.message}`));
  page.on("console", (message) => {
    if (/content security policy/i.test(message.text())) problems.push(message.text());
  });
  let sockets = 0;
  page.on("websocket", (ws) => {
    if (ws.url().includes("/live/websocket")) sockets += 1;
  });

  const stack = startStack();

  try {
    await stack.next();
    await logIn(page);

    await test.step("a valid session connects again and stays on /", async () => {
      await mark(page);
      await disconnect(page);
      await reconnect(page);
      await expect(page.locator(connected)).toBeVisible();
      expect(page.url()).toBe(home);
    });

    await test.step("a server that is down for some seconds moves no page", async () => {
      await stack.command("down");
      await expect(page.locator(connected)).toHaveCount(0);
      await page.waitForTimeout(8_000);
      expect(page.url()).toBe(home);
      await stack.command("up");
      await expect(page.locator(connected)).toBeVisible({ timeout: 30_000 });
      expect(page.url()).toBe(home);
      expect(await sameDocument(page)).toBe(true);
    });

    await test.step("a page with an old CSRF token loads again and connects", async () => {
      await mark(page);
      await disconnect(page);
      await page.evaluate(() => {
        (window as any).liveSocket.getSocket().params = () => ({ _csrf_token: "old" });
      });
      await reconnect(page);
      await expect.poll(() => sameDocument(page).catch(() => true), { timeout: 60_000 }).toBe(false);
      await expect(page.locator(connected)).toBeVisible();
      expect(page.url()).toBe(home);
    });

    await test.step("an ended session with no broadcast goes to /login and stops", async () => {
      await disconnect(page);
      await stack.command("wipe");
      await reconnect(page);
      await page.waitForURL(loginPage, { timeout: 20_000 });
      const before = sockets;
      await page.waitForTimeout(10_000);
      expect(sockets).toBe(before);
    });

    await test.step("the end of the session with an open socket goes to /login", async () => {
      await logIn(page);
      await stack.command("end");
      await page.waitForURL(loginPage, { timeout: 30_000 });
    });

    expect(problems).toEqual([]);
  } finally {
    await stack.stop();
  }
});
