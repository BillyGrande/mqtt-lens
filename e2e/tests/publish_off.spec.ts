// Sending is off in the browser test, so the page has nothing about sending (ml-orl.8).
// startStack, password and logIn are copies of session_end.spec.ts.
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

// Sends an event as the LiveView client does, with no element for it on the page.
const forge = (page: Page, event: string, value: object) =>
  page.evaluate(
    ([event, value]) => {
      const socket = (window as any).liveSocket;
      const element = document.querySelector("#topic-tree");
      socket.execJS(element, JSON.stringify([["push", { event, value }]]));
    },
    [event, value] as const,
  );

test("with sending off, the page has no form, and a send event changes nothing", async ({ page }) => {
  test.setTimeout(240_000);
  const stack = startStack();
  try {
    await stack.next();
    await logIn(page);
    await page.evaluate(() => ((window as any).sameDocument = true));

    const nothing = async () => {
      await expect(page.locator("#publish")).toHaveCount(0);
      await expect(page.locator("[name=payload]")).toHaveCount(0);
      await expect(page.getByText("Log in again to send.")).toHaveCount(0);
      await expect(page.getByText("Not sent.")).toHaveCount(0);
    };
    await nothing();

    await forge(page, "prepare_publish", { topic: "telemetry/dev/publish", payload: "x" });
    await forge(page, "confirm_publish", { draft: "0".repeat(32) });
    await forge(page, "cancel_publish", {});

    // The page still answers the user, and it is the same page.
    await page.getByRole("button", { name: "Highlight updates" }).click();
    await expect(page.getByRole("button", { name: "Stop highlight" })).toBeVisible();
    // Longer than the time limit of a prepare (2 s) and its audit line (1 s).
    await page.waitForTimeout(4_000);
    await nothing();
    expect(await page.evaluate(() => (window as any).sameDocument)).toBe(true);
  } finally {
    await stack.stop();
  }
});
