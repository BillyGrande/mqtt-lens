// The button that minimizes the message list and stops its updates (ml-40j.22, criterion 11).
// Real Keycloak, real EMQX, real Chromium, through e2e/stack.exs: each message comes from the
// broker. The test never changes the DOM.
// test/mqtt_lens_web/live/topics_live_minimize_test.exs has the contract of the events and of
// the selectors.
import { test, expect, type Cookie, type Page } from "@playwright/test";
import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { createInterface } from "node:readline";

const root = join(__dirname, "..", "..");
const home = "http://localhost:4000/";
const list = "#message-list";
const rows = "#message-list > [data-message]";
const minimize = "[phx-click='collapse_list']";
const show = "[phx-click='expand_list']";
const release = "[phx-click='release']";
const detailTopic = "telemetry/dev/scroll/detail";
// Each topic of `stack.fill` starts with this text. No other part of the page has it while
// the tree is closed.
const fillTopic = "telemetry/dev/scroll/t";
// The list shows at most 200 messages.
const full = 200;

// Starts e2e/stack.exs. `next` gives its next reply line.
function startStack() {
  const child = spawn("mix", ["run", "--no-start", "e2e/stack.exs"], {
    cwd: root,
    env: { ...process.env, MIX_ENV: "test" },
  });
  const replies: any[] = [];
  const output: string[] = [];
  let topics = 0;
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
  const command = async (name: string, line: string) => {
    child.stdin.write(`${line}\n`);
    const reply = await next();
    expect(reply.done).toBe(name);
    return reply.resyncs as number;
  };

  return {
    next,
    // New messages with no resync.
    async fill(count: number) {
      expect(await command("fill", `fill ${count}`), "fill must cause no resync").toBe(0);
    },
    async resync() {
      expect(await command("resync", "resync")).toBeGreaterThan(0);
    },
    detail: (lines: number) => command("detail", `detail ${lines}`),
    // One message to a new topic. Returns the topic.
    async newTopic() {
      topics += 1;
      await command("topic", `topic ${topics}`);
      return `telemetry/dev/scroll/new-${topics}`;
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

let stack: ReturnType<typeof startStack>;
let problems: string[];
// The frames that the page got from the server.
let received: string[];
// The cookies of the one login of this file.
let cookies: Cookie[];

test.beforeAll(async ({ browser }) => {
  stack = startStack();
  await stack.next();
  // The topics are there before a page opens, so the closed tree keeps its height.
  await stack.fill(20);
  await stack.detail(1);

  const context = await browser.newContext();
  const page = await context.newPage();
  await page.goto(home);
  await page.getByRole("button", { name: "Log in" }).click();
  await page.locator("#username").fill("dev-user");
  await page.locator("#password").fill(password("dev-user"));
  await page.locator("#kc-login").click();
  await page.waitForURL(home);
  cookies = await context.cookies();
  await context.close();
});

test.afterAll(async () => stack.stop());

// The page with an open list is longer than this window.
test.use({ viewport: { width: 1200, height: 500 } });

test.beforeEach(async ({ page }) => {
  problems = [];
  received = [];
  page.on("pageerror", (error) => problems.push(`page error: ${error.message}`));
  page.on("console", (message) => {
    if (/content security policy/i.test(message.text())) problems.push(message.text());
  });
  page.on("websocket", (socket) =>
    socket.on("framereceived", ({ payload }) => received.push(String(payload))),
  );

  await page.context().addCookies(cookies);
  await page.goto("/");
  await expect(page.locator("[data-phx-main].phx-connected")).toBeVisible();
  await expect(page.locator("#topic-tree")).toContainText("telemetry");
});

test.afterEach(() => expect(problems).toEqual([]));

const pageLength = (page: Page) => page.evaluate(() => document.documentElement.scrollHeight);
const listFrames = () => received.filter((frame) => frame.includes(fillTopic));

async function fillList(page: Page) {
  await stack.fill(full);
  await expect(page.locator(rows)).toHaveCount(full);
}

// The one button of the section is `button`, with this text, in the row of the title.
async function expectButton(page: Page, button: string, text: string) {
  await expect(page.locator(`${minimize}, ${show}`)).toHaveCount(1);
  await expect(page.locator(button)).toHaveText(text);
  const [title, box] = [
    (await page.locator("#message-list-title").boundingBox())!,
    (await page.locator(button).boundingBox())!,
  ];
  expect(box.y, "the button is in the row of the title").toBeLessThan(title.y + title.height);
  expect(title.y, "the button is in the row of the title").toBeLessThan(box.y + box.height);
}

async function expectMinimized(page: Page) {
  await expectButton(page, show, "Show");
  await expect(page.locator(list)).toHaveCount(0);
  await expect(page.locator("[data-message]")).toHaveCount(0);
  await expect(page.locator(`${release}, [data-list-hold]`)).toHaveCount(0);
}

// Scrolls down in the list with the mouse wheel, so that the server holds the list.
async function holdList(page: Page) {
  await page.locator(list).scrollIntoViewIfNeeded();
  await page.locator(list).hover();
  await page.mouse.wheel(0, 300);
  await expect(page.locator(release)).toBeVisible();
  expect(await page.locator(list).evaluate((e) => e.scrollTop)).toBeGreaterThan(0);
}

// A new message shows at the top, and the list is not held.
async function expectLive(page: Page) {
  const topic = await stack.newTopic();
  await expect(page.locator(rows).first()).toContainText(topic);
  await expect(page.locator(release)).toHaveCount(0);
  expect(await page.locator(list).evaluate((e) => e.scrollTop)).toBe(0);
}

test("Minimize removes the list and stops its messages, and Show gives a live list again", async ({
  page,
}) => {
  await fillList(page);
  await stack.detail(1);
  await page.locator(rows).filter({ hasText: detailTopic }).first().locator("button").click();
  await expect(page.locator("#detail-topic")).toHaveText(detailTopic);
  await expectButton(page, minimize, "Minimize");
  // Self-check: the frames of an open list have the topics.
  expect(listFrames().length).toBeGreaterThan(0);
  const open = await pageLength(page);

  // The messages come in during the click and after it.
  let filling = stack.fill(2_000);
  await page.locator(minimize).click();
  await expect(page.locator(show)).toBeVisible();
  // The socket keeps the order, so each frame from before the click is here now.
  received.length = 0;
  await filling;
  await expectMinimized(page);
  await expect(page.locator(show)).toBeInViewport();
  const minimized = await pageLength(page);
  console.log(`page length: open ${open}, minimized ${minimized}`);
  expect(minimized, "the page is shorter").toBeLessThan(open);

  const topics = Number(await page.locator("#topic-tree [data-tree-count]").first().innerText());
  await stack.fill(full);
  await stack.resync();
  await stack.newTopic();
  await stack.detail(3);
  // The tree and the detail are live.
  await expect(page.locator("#detail-payload")).toHaveText("line 1\nline 2\nline 3");
  await expect(page.locator("#topic-tree [data-tree-count]").first()).toHaveText(
    String(topics + 1),
  );
  // The page gets the last batch after the answer of the stack.
  await page.waitForTimeout(1_000);
  expect(listFrames(), "no entry comes to the browser").toEqual([]);
  await expectMinimized(page);

  // No message from before the click comes back.
  await page.locator(show).click();
  await expectButton(page, minimize, "Minimize");
  await expect(page.locator(list)).toBeVisible();
  await page.waitForTimeout(1_000);
  await expect(page.locator(rows)).toHaveCount(0);
  expect(await pageLength(page), "the page has its length again").toBe(open);

  await expectLive(page);
  await fillList(page);
  await holdList(page);
  await page.locator(release).click();
  await expect(page.locator(release)).toHaveCount(0);
  await expectLive(page);
});

test("Minimize ends a hold, and the next scroll down holds the new list", async ({ page }) => {
  await fillList(page);
  await holdList(page);
  await page.locator(minimize).click();
  await expectMinimized(page);

  // The messages come in during the click.
  const filling = stack.fill(2_000);
  await page.locator(show).click();
  await expect(page.locator(rows).first()).toBeVisible();
  await filling;
  await expect(page.locator(rows)).toHaveCount(full);
  await expect(page.locator(`${release}, [data-list-hold]`)).toHaveCount(0);

  await expectLive(page);
  await holdList(page);
  const ids = () => page.locator(rows).evaluateAll((all) => all.map((row) => row.id));
  const held = await ids();
  await stack.fill(full);
  await page.waitForTimeout(1_000);
  expect(await ids(), "the held list does not change").toEqual(held);
});

test("the button works with the keyboard and keeps the focus", async ({ page }) => {
  await fillList(page);

  // A click with the mouse, and then messages that change the page.
  await page.locator(minimize).click();
  await expectMinimized(page);
  await expect(page.locator(show)).toBeFocused();
  await stack.newTopic();
  await page.waitForTimeout(1_000);
  await expect(page.locator(show)).toBeFocused();
  await page.locator(show).click();
  await expect(page.locator(list)).toBeVisible();
  await expect(page.locator(minimize)).toBeFocused();
  await fillList(page);
  await expect(page.locator(minimize)).toBeFocused();

  // The focus did not move, so the keys go to the same button.
  await page.keyboard.press("Enter");
  await expectMinimized(page);
  await expect(page.locator(show)).toBeFocused();
  await page.keyboard.press("Space");
  await expect(page.locator(list)).toBeVisible();
  await expectButton(page, minimize, "Minimize");
  await expect(page.locator(minimize)).toBeFocused();
  await expectLive(page);
});
