// The page and the message list do not move while the user reads (ml-40j.14). Real
// Keycloak, real EMQX, real Chromium, through e2e/stack.exs: each message comes from the
// broker and each resync from the Dispatcher. The test never changes the DOM.
// test/mqtt_lens_web/live/topics_live_scroll_test.exs has the contract of the events and of
// the selectors of the hold.
import { test, expect, type Cookie, type Page } from "@playwright/test";
import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { createInterface } from "node:readline";

const root = join(__dirname, "..", "..");
const home = "http://localhost:4000/";
const rows = "#message-list > [data-message]";
const release = "[phx-click='release']";
const detailTopic = "telemetry/dev/scroll/detail";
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

// The page is longer than this window.
test.use({ viewport: { width: 1200, height: 500 } });

test.beforeEach(async ({ page }) => {
  problems = [];
  page.on("pageerror", (error) => problems.push(`page error: ${error.message}`));
  page.on("console", (message) => {
    if (/content security policy/i.test(message.text())) problems.push(message.text());
  });

  await page.context().addCookies(cookies);
  await page.goto("/");
  await expect(page.locator("[data-phx-main].phx-connected")).toBeVisible();
  await expect(page.locator("#topic-tree")).toContainText("telemetry");
});

test.afterEach(() => expect(problems).toEqual([]));

type Position = {
  // The scroll position of the page and its length.
  page: number;
  length: number;
  // The top of the list in the window.
  listTop: number;
  // The height and the scroll position of the scroll area of the list. null: it has none.
  height: number | null;
  list: number | null;
  rows: number;
};

// Runs in the browser. The scroll area is #message-list or an element around it.
function installProbe() {
  const area = () => {
    let element: Element | null = document.querySelector("#message-list");
    for (; element && element !== document.body; element = element.parentElement) {
      if (/auto|scroll/.test(getComputedStyle(element).overflowY)) return element;
    }
    return null;
  };
  const position = () => {
    const list = area();
    return {
      page: Math.round(window.scrollY),
      length: document.documentElement.scrollHeight,
      listTop: Math.round((list ?? document.querySelector("#message-list")!).getBoundingClientRect().top),
      height: list && Math.round(list.getBoundingClientRect().height),
      list: list && Math.round(list.scrollTop),
      rows: document.querySelectorAll("#message-list > [data-message]").length,
    };
  };
  (window as any).probe = { area, position, samples: [], on: false };
  const sample = () => {
    const probe = (window as any).probe;
    if (probe.on) probe.samples.push(position());
    requestAnimationFrame(sample);
  };
  sample();
}

const position = (page: Page): Promise<Position> =>
  page.evaluate(() => (window as any).probe.position());

const scrollToEnd = (page: Page) =>
  page.evaluate(() => window.scrollTo({ top: document.documentElement.scrollHeight, behavior: "instant" }));

// Runs `change` and reads the position in each frame, so a short jump also counts.
async function during(page: Page, name: string, change: () => Promise<unknown>) {
  const before = await position(page);
  await page.evaluate(() => Object.assign((window as any).probe, { samples: [], on: true }));
  await change();
  // The page gets the last batch and the tree after the answer of the stack.
  await page.waitForTimeout(1_500);
  const samples: Position[] = await page.evaluate(() => {
    (window as any).probe.on = false;
    return (window as any).probe.samples;
  });
  const after = await position(page);
  const range = (key: "page" | "length" | "listTop" | "rows") => {
    const values = [before, ...samples, after].map((sample) => sample[key]);
    return [Math.min(...values), Math.max(...values)];
  };
  const seen = { page: range("page"), length: range("length"), listTop: range("listTop") };
  console.log(
    `${name}: scroll position ${before.page} -> ${after.page}, ` +
      `lowest and highest ${JSON.stringify({ ...seen, rows: range("rows") })}`,
  );
  return { before, seen };
}

// Nothing on the page moves while `change` runs. One pixel is for rounding.
async function expectStill(page: Page, name: string, change: () => Promise<unknown>) {
  const { before, seen } = await during(page, name, change);
  for (const key of ["page", "length", "listTop"] as const) {
    for (const value of seen[key])
      expect.soft(Math.abs(value - before[key]), `${name}: ${key} ${before[key]} -> ${value}`)
        .toBeLessThanOrEqual(1);
  }
}

async function openFullList(page: Page) {
  await page.evaluate(installProbe);
  await stack.fill(full);
  await expect(page.locator(rows)).toHaveCount(full);
}

// Shows the topic of `stack.detail` in the detail, with a click on its message.
async function selectDetail(page: Page) {
  await stack.detail(1);
  await page
    .locator(rows)
    .filter({ hasText: detailTopic })
    .first()
    .locator("button")
    .click();
  await expect(page.locator("#detail-topic")).toHaveText(detailTopic);
}

// Moves the page, not the list, until the list is in the window.
const showList = (page: Page) =>
  page.evaluate(() => {
    const element = (window as any).probe.area() ?? document.querySelector("#message-list");
    element.scrollIntoView({ block: "nearest", behavior: "instant" });
  });

const rowIds = (page: Page) =>
  page.evaluate((s) => [...document.querySelectorAll(s)].map((row) => row.id), rows);

// Scrolls down in the list with the mouse wheel.
async function wheelInList(page: Page, pixels: number) {
  await showList(page);
  const point = await page.evaluate(() => {
    const element = (window as any).probe.area() ?? document.querySelector("#message-list");
    const box = element.getBoundingClientRect();
    const top = Math.max(box.top, 0);
    const bottom = Math.min(box.bottom, window.innerHeight);
    return { x: box.left + box.width / 2, y: (top + bottom) / 2 };
  });
  await page.mouse.move(point.x, point.y);
  await page.mouse.wheel(0, pixels);
}

async function expectScrollArea(page: Page) {
  expect((await position(page)).height, "the message list has its own scroll area").not.toBeNull();
}

async function holdList(page: Page) {
  await expectScrollArea(page);
  await wheelInList(page, 300);
  await expect(page.locator(release)).toBeVisible();
  // The end of a smooth scroll.
  await page.waitForTimeout(300);
  expect((await position(page)).list).toBeGreaterThan(0);
}

// A new message shows, the list does not go back into the hold, and the next scroll holds it.
async function expectLive(page: Page) {
  const topic = await stack.newTopic();
  await expect(page.locator(rows).first()).toContainText(topic);
  await page.waitForTimeout(1_000);
  await expect(page.locator(release)).toHaveCount(0);

  await stack.fill(full);
  await expect(page.locator(rows)).toHaveCount(full);
  await holdList(page);
}

test("a resync and a burst do not move the page (criterion 1)", async ({ page }) => {
  await openFullList(page);
  await scrollToEnd(page);

  await expectStill(page, "resync at the end of the page", () => stack.resync());
  await scrollToEnd(page);
  await expectStill(page, "burst at the end of the page", () => stack.fill(full));
  await scrollToEnd(page);
  await expectStill(page, "resync, burst, resync", async () => {
    await stack.resync();
    await stack.fill(full);
    await stack.resync();
  });
});

test("the length of the page does not depend on the messages (criterion 2)", async ({ page }) => {
  await page.evaluate(installProbe);
  const empty = await position(page);
  expect(empty.rows).toBe(0);

  await stack.fill(5);
  await expect(page.locator(rows)).toHaveCount(5);
  const some = await position(page);
  await stack.fill(full);
  await expect(page.locator(rows)).toHaveCount(full);
  const many = await position(page);
  console.log(`page length with 0, 5 and ${full} messages: ${empty.length}, ${some.length}, ${many.length}`);

  expect.soft([some.length, many.length]).toEqual([empty.length, empty.length]);
  await expectScrollArea(page);
  expect([some.height, many.height]).toEqual([empty.height, empty.height]);
  expect(empty.height).toBeGreaterThanOrEqual(150);
  // All messages are in the area, and the area is shorter than they are.
  const area = await page.evaluate(() => {
    const element = (window as any).probe.area();
    return { content: element.scrollHeight, shown: element.clientHeight };
  });
  expect(area.content).toBeGreaterThan(area.shown);
});

test("the list waits while the user reads, and one click shows new messages (criterion 3)", async ({
  page,
}) => {
  await openFullList(page);
  await selectDetail(page);
  await expect(page.locator(release)).toHaveCount(0);
  await showList(page);
  const live = await position(page);
  await holdList(page);
  const held = await position(page);
  expect.soft(held.listTop, "the text of the hold does not move the list").toBe(live.listTop);
  expect.soft(held.length, "the text of the hold does not change the page length").toBe(live.length);
  await expect(page.locator("[data-list-hold]")).toBeVisible();
  const ids = await rowIds(page);
  const topics = await page.locator("#topic-tree [data-tree-count]").first().innerText();

  await expectStill(page, "burst and resync in a hold", async () => {
    await stack.fill(full);
    await stack.resync();
    await stack.newTopic();
  });
  expect(await rowIds(page)).toEqual(ids);
  expect((await position(page)).list).toBe(held.list);

  // The tree and the detail are live.
  await expect(page.locator("#topic-tree [data-tree-count]").first()).toHaveText(
    String(Number(topics) + 1),
  );
  await stack.detail(3);
  await expect(page.locator("#detail-payload")).toHaveText("line 1\nline 2\nline 3");

  // A click hits the line that the user reads.
  const line = await page.evaluate(() => {
    const box = (window as any).probe.area().getBoundingClientRect();
    const middle = (Math.max(box.top, 0) + Math.min(box.bottom, window.innerHeight)) / 2;
    const row = [...document.querySelectorAll("#message-list > [data-message]")].find(
      (e) => e.getBoundingClientRect().bottom > middle,
    )!;
    return { id: row.id, topic: row.querySelector("[data-message-topic]")!.textContent!.trim() };
  });
  await page.locator(`[id="${line.id}"] button`).click();
  await expect(page.locator("#detail-topic")).toHaveText(line.topic);
  expect(await rowIds(page)).toEqual(ids);

  await page.locator(release).click();
  await expect(page.locator(release)).toHaveCount(0);
  await expect(page.locator("[data-list-hold]")).toHaveCount(0);
  await expect.poll(async () => (await position(page)).list).toBe(0);
  await expectLive(page);
});

test("Pause ends with a live list, also after a hold (criterion 3)", async ({ page }) => {
  await openFullList(page);
  await holdList(page);

  await page.getByRole("button", { name: "Pause", exact: true }).click();
  await expect(page.locator(release)).toHaveCount(0);
  await wheelInList(page, 300);
  await page.getByRole("button", { name: "Resume", exact: true }).click();
  await expect(page.locator(rows)).toHaveCount(0);

  await expectLive(page);
});

test("a detail that changes its size does not move the page (criterion 4)", async ({ page }) => {
  await openFullList(page);
  await selectDetail(page);
  await scrollToEnd(page);

  const show = async (lines: number) => {
    await stack.detail(lines);
    await expect(page.locator("#detail-payload")).toContainText(`line ${lines}`);
  };
  await expectStill(page, "detail with 1 line, then 200 lines", () => show(200));
  await scrollToEnd(page);
  await expectStill(page, "detail with 200 lines, then 1 line", () => show(1));
});

test("the keyboard scrolls the list (criterion 5)", async ({ page }) => {
  await openFullList(page);
  await expectScrollArea(page);
  const label = await page.evaluate(() => {
    const element = (window as any).probe.area();
    element.scrollIntoView({ block: "nearest" });
    element.focus();
    const id = element.getAttribute("aria-labelledby");
    return {
      focused: document.activeElement === element,
      tabIndex: element.tabIndex,
      text: id ? document.getElementById(id)?.textContent : element.getAttribute("aria-label"),
    };
  });
  expect(label).toEqual({ focused: true, tabIndex: 0, text: expect.stringMatching(/\p{L}{3}/u) });

  const before = await position(page);
  await page.keyboard.press("PageDown");
  await expect.poll(async () => (await position(page)).list).toBeGreaterThan(0);
  await expect(page.locator(release)).toBeVisible();
  expect((await position(page)).page).toBe(before.page);
});

test("a hold is one event and gets no messages (criterion 6)", async ({ page }) => {
  const sent: string[] = [];
  const received: string[] = [];
  page.on("websocket", (socket) => {
    socket.on("framesent", ({ payload }) => sent.push(String(payload)));
    socket.on("framereceived", ({ payload }) => received.push(String(payload)));
  });
  await page.reload();
  await expect(page.locator("[data-phx-main].phx-connected")).toBeVisible();
  await openFullList(page);
  // Self-check: the frames of the list have the topics.
  expect(received.some((frame) => frame.includes("telemetry/dev/scroll/t"))).toBe(true);
  await expectScrollArea(page);

  sent.length = 0;
  for (let step = 0; step < 40; step++) {
    await wheelInList(page, 40);
    await page.waitForTimeout(25);
  }
  await expect(page.locator(release)).toBeVisible();
  const events = sent.filter((frame) => frame.includes('"event"'));
  expect(events.filter((frame) => frame.includes('"hold"')), "one hold for one scroll").toHaveLength(1);
  expect(events, "no other event").toHaveLength(1);

  const elements = () => page.evaluate(() => document.querySelectorAll("*").length);
  const before = await elements();
  received.length = 0;
  await stack.fill(full);
  await stack.resync();
  await stack.fill(full);
  await page.waitForTimeout(1_000);
  expect(received.filter((frame) => frame.includes("telemetry/dev/scroll/t"))).toEqual([]);
  expect(await elements()).toBe(before);
});
