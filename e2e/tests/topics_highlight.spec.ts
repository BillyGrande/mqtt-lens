// The option that highlights the topics that get messages in the tree (ml-v7e.1, criterion 11).
// Real Keycloak, real EMQX, real Chromium, through e2e/stack.exs: each message comes from the
// broker. The test never changes the DOM.
// test/mqtt_lens_web/live/topics_live_highlight_test.exs has the contract of the events.
//
// `watchRows` reads the computed style of each row of the tree in each frame. So the tests check
// what the user sees: which rows light up, with which colors and for how long.
import { test, expect, type Cookie, type Page } from "@playwright/test";
import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { createInterface } from "node:readline";

const root = join(__dirname, "..", "..");
const home = "http://localhost:4000/";
const on = "[phx-click='highlight_on']";
const off = "[phx-click='highlight_off']";
const scroll = "telemetry/dev/scroll";
const scrollRows = Array.from({ length: 20 }, (_, i) => `${scroll}/t${i}`).sort();
// Longer than one interval of the Dispatcher, one interval of the tree and one animation.
const quietMs = 2_500;

type Item = { topicAttribute: string };

// One time that a row looked different from a normal row.
type Lit = {
  node: string;
  // The different looks, in their order. A fade has many of them, a steady color has one.
  looks: string[];
  start: number;
  last: number;
  ended: boolean;
  animations: number;
  inlineStyle: string | null;
};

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
    // One message for each of `scrollRows`, with no resync.
    async fill() {
      expect(await command("fill", "fill 20"), "fill must cause no resync").toBe(0);
    },
    async resync() {
      expect(await command("resync", "resync")).toBeGreaterThan(0);
    },
    // One message to a new topic. Returns the topic.
    async newTopic() {
      topics += 1;
      await command("topic", `topic ${topics}`);
      return `${scroll}/new-${topics}`;
    },
    // One message of the XSS corpus.
    async publish(index: number) {
      child.stdin.write(`${index}\n`);
      expect(await next()).toEqual({ published: index });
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

// Runs in the page before its first script. It only reads the page.
function watchRows() {
  const lit: Lit[] = [];
  const open = new Map<string, Lit>();
  let normal: string | undefined;
  (window as any).e2eLit = lit;

  const look = (row: Element) => {
    const style = getComputedStyle(row);
    return [
      style.backgroundColor,
      style.backgroundImage,
      style.boxShadow,
      style.outline,
      style.color,
      style.opacity,
    ].join(" | ");
  };

  const frame = () => {
    const now = performance.now();
    const seen = new Set<string>();
    for (const row of document.querySelectorAll("#topic-tree .tree-row")) {
      const shown = look(row);
      // The option is off on a new page, so the first row is a normal row.
      normal ??= shown;
      if (shown === normal) continue;

      const node = (row.closest("[data-tree-node]") as HTMLElement).dataset.treeNode!;
      seen.add(node);
      let entry = open.get(node);
      if (!entry) {
        entry = {
          node,
          looks: [],
          start: now,
          last: now,
          ended: false,
          animations: 0,
          inlineStyle: null,
        };
        open.set(node, entry);
        lit.push(entry);
      }
      if (entry.looks.at(-1) !== shown) entry.looks.push(shown);
      entry.last = now;
      entry.animations = Math.max(entry.animations, row.getAnimations().length);
      entry.inlineStyle ??= row.getAttribute("style");
    }
    for (const [node, entry] of open) {
      if (seen.has(node)) continue;
      entry.ended = true;
      open.delete(node);
    }
    requestAnimationFrame(frame);
  };
  requestAnimationFrame(frame);

  document.addEventListener("securitypolicyviolation", (event) =>
    (window as any).e2eReport(`CSP: ${event.violatedDirective} ${event.blockedURI}`),
  );
}

let stack: ReturnType<typeof startStack>;
// The hostile topic names of the corpus, with their index in the stack.
let hostile: { index: number; topic: string }[];
let problems: string[];
// The cookies of the one login of this file.
let cookies: Cookie[];

test.beforeAll(async ({ browser }) => {
  stack = startStack();
  const { ready } = (await stack.next()) as { ready: Item[] };
  hostile = ready
    .map((item, index) => ({ index, topic: item.topicAttribute }))
    .filter(({ topic }) => topic.startsWith("telemetry/dev/"));
  await stack.fill();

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

test.beforeEach(async ({ page }) => {
  problems = [];
  page.on("pageerror", (error) => problems.push(`page error: ${error.message}`));
  page.on("console", (message) => {
    if (message.type() === "error" || /content security policy/i.test(message.text()))
      problems.push(`console ${message.type()}: ${message.text()}`);
  });
  page.on("dialog", async (dialog) => {
    problems.push(`dialog: ${dialog.message()}`);
    await dialog.dismiss();
  });
  await page.exposeFunction("e2eReport", (problem: string) => void problems.push(problem));
  await page.addInitScript(watchRows);
  await page.context().addCookies(cookies);
});

test.afterEach(() => expect(problems).toEqual([]));

async function openPage(page: Page) {
  await page.goto("/");
  await expectReady(page);
}

async function expectReady(page: Page) {
  await expect(page.locator("[data-phx-main].phx-connected")).toBeVisible();
  await expect(page.locator("#topic-tree")).toContainText("telemetry");
  await expectButton(page, on, "Highlight updates");
}

// Opens or closes a node. Only for a node with no special character.
async function toggleNode(page: Page, node: string, expanded: boolean) {
  const button = page.locator(`[data-tree-node="${node}"] > .tree-row > button.tree-toggle`);
  await button.click();
  await expect(button).toHaveAttribute("aria-expanded", String(expanded));
}

async function openNodes(page: Page, ...nodes: string[]) {
  for (const node of nodes) await toggleNode(page, node, true);
}

// The one button of the option is `button`, with this text.
async function expectButton(page: Page, button: string, text: string) {
  await expect(page.locator(`${on}, ${off}`)).toHaveCount(1);
  await expect(page.locator(button)).toHaveText(text);
}

async function turnOn(page: Page) {
  await page.locator(on).click();
  await expectButton(page, off, "Stop highlight");
}

const allLit = (page: Page): Promise<Lit[]> => page.evaluate(() => (window as any).e2eLit);

// Each row that lit up since the last call, one time. Waits until these are the rows `nodes`
// and until all of them are normal again. Then no other row may light up.
async function expectLit(page: Page, nodes: string[]): Promise<Lit[]> {
  const ended = async () => {
    const lit = await allLit(page);
    return lit.every((entry) => entry.ended) ? [...new Set(lit.map((e) => e.node))].sort() : null;
  };
  await expect.poll(ended).toEqual([...nodes].sort());
  await page.waitForTimeout(quietMs);
  expect(await ended()).toEqual([...nodes].sort());
  return page.evaluate(() => (window as any).e2eLit.splice(0));
}

async function expectNothingLit(page: Page) {
  await page.waitForTimeout(quietMs);
  expect(await allLit(page)).toEqual([]);
}

function expectAboutOneSecond(entry: Lit) {
  const duration = entry.last - entry.start;
  // The end of a fade can look like a normal row before the animation ends.
  expect(duration).toBeGreaterThan(500);
  expect(duration).toBeLessThan(1_500);
}

test("a new message lights up its row for about one second, and no other row", async ({ page }) => {
  await openPage(page);
  await openNodes(page, "telemetry", "telemetry/dev", scroll);
  await turnOn(page);

  const [entry, ...others] = await expectLit(page, [await stack.newTopic()]);
  expect(others, "one message lights up its row one time").toEqual([]);
  expectAboutOneSecond(entry);
  expect(entry.looks.length, "the color fades").toBeGreaterThan(3);
  expect(entry.animations, "one Web Animation on the row").toBe(1);
  expect(entry.inlineStyle, "no inline style").toBeNull();

  await stack.fill();
  await expectLit(page, scrollRows);

  // The topics below a closed branch light up the branch.
  await toggleNode(page, scroll, false);
  await stack.newTopic();
  await expectLit(page, [scroll]);
});

test("with the option off no row lights up", async ({ page }) => {
  await openPage(page);
  await openNodes(page, "telemetry", "telemetry/dev", scroll);
  const topic = await stack.newTopic();
  await expect(page.locator(`[data-tree-node="${topic}"]`)).toBeVisible();
  await stack.fill();
  await stack.resync();
  await expectNothingLit(page);

  // Self-check: the same page lights up a row after a click.
  await turnOn(page);
  await expectLit(page, [await stack.newTopic()]);

  await page.locator(off).click();
  await expectButton(page, on, "Highlight updates");
  await stack.newTopic();
  await stack.fill();
  await expectNothingLit(page);

  // The option does not stay after a reload.
  await turnOn(page);
  await page.reload();
  await expectReady(page);
  await stack.fill();
  await expectNothingLit(page);
});

test("with reduced motion the row has one steady color for the same time", async ({ page }) => {
  await page.emulateMedia({ reducedMotion: "reduce" });
  await openPage(page);
  await openNodes(page, "telemetry", "telemetry/dev", scroll);
  await turnOn(page);

  const [entry, ...others] = await expectLit(page, [await stack.newTopic()]);
  expect(others).toEqual([]);
  expectAboutOneSecond(entry);
  expect(entry.looks, "one color, with no fade").toHaveLength(1);
  expect(entry.inlineStyle, "no inline style").toBeNull();
});

test("the button works with the keyboard and keeps the focus", async ({ page }) => {
  await openPage(page);

  // A click with the mouse, and then messages that change the page.
  await turnOn(page);
  await expect(page.locator(off)).toBeFocused();
  await stack.newTopic();
  await expectLit(page, ["telemetry"]);
  await expect(page.locator(off)).toBeFocused();

  // The focus did not move, so the keys go to the same button.
  await page.keyboard.press("Enter");
  await expectButton(page, on, "Highlight updates");
  await expect(page.locator(on)).toBeFocused();
  await stack.newTopic();
  await expectNothingLit(page);
  await page.keyboard.press("Space");
  await expectButton(page, off, "Stop highlight");
  await expect(page.locator(off)).toBeFocused();
  await stack.newTopic();
  await expectLit(page, ["telemetry"]);
});

test("a topic name with quotes, brackets or HTML text lights up its row", async ({ page }) => {
  await openPage(page);
  await openNodes(page, "telemetry", "telemetry/dev");

  // Only "telemetry" and "telemetry/dev" are open, so the row is the third level.
  const nodes = [
    ...new Set(hostile.map(({ topic }) => topic.split("/").slice(0, 3).join("/"))),
  ].sort();
  // Self-check: the corpus has these characters.
  for (const text of ['"', "'", "<", ">", "["])
    expect(nodes.some((node) => node.includes(text)), `a name with ${text}`).toBe(true);

  // First all rows come into the tree, so that no row moves while an other one is lit.
  const missing = async () => {
    const rows = await page
      .locator("#topic-tree [data-tree-node]")
      .evaluateAll((all) => all.map((row) => (row as HTMLElement).dataset.treeNode));
    return nodes.filter((node) => !rows.includes(node));
  };
  for (const { index } of hostile) await stack.publish(index);
  await expect.poll(missing).toEqual([]);
  await expectNothingLit(page);

  await turnOn(page);
  for (const { index } of hostile) await stack.publish(index);
  await expectLit(page, nodes);
});
