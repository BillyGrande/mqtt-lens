// The browser test of TopicsLive (ml-dek.8; architecture/testing.md, "Browser test").
// Real Keycloak, real EMQX, real Chromium. The corpus and the expected views come from
// test/support/mqtt_lens_web/xss_corpus.ex through e2e/stack.exs.
import { test, expect, type Page } from "@playwright/test";
import { spawn, type ChildProcessWithoutNullStreams } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { createInterface } from "node:readline";

const root = join(__dirname, "..", "..");

type Item = {
  name: string;
  topic: string;
  // The value of phx-value-topic for this topic.
  topicAttribute: string;
  shownTopic: string;
  text: string;
  json: string | null;
  hex: string;
  cut: boolean;
};

class Stack {
  private replies: any[] = [];
  private waiting: ((error?: Error) => void) | null = null;
  private exited: string | null = null;
  private output: string[] = [];

  private constructor(private child: ChildProcessWithoutNullStreams) {
    createInterface({ input: child.stdout }).on("line", (line) => {
      if (line.startsWith("E2E ")) {
        this.replies.push(JSON.parse(line.slice(4)));
        this.waiting?.();
      } else {
        this.output.push(line);
      }
    });
    child.stderr.on("data", (data) => this.output.push(String(data)));
    child.on("exit", (code) => {
      this.exited = `e2e/stack.exs stopped (exit ${code})`;
      this.waiting?.();
    });
  }

  static start(): Stack {
    return new Stack(
      spawn("mix", ["run", "--no-start", "e2e/stack.exs"], {
        cwd: root,
        env: { ...process.env, MIX_ENV: "test" },
      }),
    );
  }

  async reply(): Promise<any> {
    while (this.replies.length === 0) {
      if (this.exited) throw new Error(`${this.exited}\n${this.output.slice(-40).join("\n")}`);
      await new Promise<void>((resolve) => (this.waiting = () => resolve()));
      this.waiting = null;
    }
    return this.replies.shift();
  }

  async publish(index: number): Promise<void> {
    this.child.stdin.write(`${index}\n`);
    expect(await this.reply()).toEqual({ published: index });
  }

  async stop(): Promise<void> {
    if (this.exited) return;
    const done = new Promise((resolve) => this.child.once("exit", resolve));
    this.child.stdin.end();
    await done;
  }
}

function password(username: string): string {
  const realm = JSON.parse(readFileSync(join(root, "deploy/keycloak/realm-example.json"), "utf8"));
  return realm.users.find((user: any) => user.username === username).credentials[0].value;
}

// All signs of a script that ran, of a CSP violation and of a console error. The
// listeners are in place before the first script of each page.
async function watch(page: Page): Promise<string[]> {
  const problems: string[] = [];

  page.on("dialog", async (dialog) => {
    problems.push(`dialog: ${dialog.type()} ${dialog.message()}`);
    await dialog.dismiss();
  });
  page.on("console", (message) => {
    if (message.type() === "error" || /content security policy/i.test(message.text()))
      problems.push(`console ${message.type()}: ${message.text()} (${message.location().url})`);
  });
  page.on("pageerror", (error) => problems.push(`page error: ${error.message}`));

  await page.exposeBinding("e2eReport", (_source, problem: string) => {
    problems.push(problem);
  });
  await page.addInitScript(() => {
    const report = (text: string) => (window as any).e2eReport(text);
    // The marker: each payload of the corpus that runs calls alert().
    for (const name of ["alert", "confirm", "prompt"]) {
      (window as any)[name] = () => {
        (window as any).xssMarker = true;
        report(`marker: ${name}() ran`);
      };
    }
    document.addEventListener("securitypolicyviolation", (event) => {
      report(`securitypolicyviolation: ${event.violatedDirective} ${event.blockedURI}`);
    });
  });

  return problems;
}

async function expectNoScript(page: Page, problems: string[], context: string) {
  const found = await page.evaluate(() => {
    const selector =
      "script:not([src]), iframe, object, embed, img, svg, a[href^='javascript:' i]";
    const elements = [...document.querySelectorAll(selector)].map((e) => e.outerHTML);
    const handlers = [...document.querySelectorAll("*")]
      .filter((e) => e.getAttributeNames().some((name) => name.startsWith("on")))
      .map((e) => e.outerHTML);
    return { elements, handlers, marker: (window as any).xssMarker === true };
  });
  expect.soft(found, context).toEqual({ elements: [], handlers: [], marker: false });
  expect(problems, context).toEqual([]);
}

// Opens tree nodes until the button of the topic is there, then clicks it.
async function selectTopic(page: Page, item: Item) {
  await expect(async () => {
    const handle = await page.evaluateHandle(
      (value) =>
        [...document.querySelectorAll("#topic-tree button.tree-topic")].find(
          (button) => button.getAttribute("phx-value-topic") === value,
        ) ?? document.querySelector("#topic-tree button.tree-toggle[aria-expanded='false']"),
      item.topicAttribute,
    );
    const button = handle.asElement();
    expect(button, `no tree button for ${item.name}`).not.toBeNull();
    const isTopic = await button!.evaluate((e) => (e as Element).classList.contains("tree-topic"));
    await button!.click({ timeout: 2_000 });
    expect(isTopic, `the tree does not show ${item.name} yet`).toBe(true);
  }).toPass({ timeout: 30_000, intervals: [50, 100, 250] });

  await expectText(page, "#detail-topic", item.shownTopic);
}

async function expectText(page: Page, selector: string, text: string) {
  await expect
    .poll(() => page.evaluate((s) => document.querySelector(s)?.textContent ?? null, selector), {
      message: selector,
    })
    .toBe(text);
}

async function expectView(page: Page, label: string, data: string | null) {
  const button = page.getByRole("button", { name: label, exact: true });
  await button.click();
  await expect(button).toHaveAttribute("aria-pressed", "true");

  if (data === null) {
    await expect(page.locator("#detail-view-error")).toBeVisible();
    await expect(page.locator("#detail-payload")).toHaveCount(0);
  } else {
    await expect(page.locator("#detail-payload")).toBeVisible();
    await expectText(page, "#detail-payload", data);
  }
}

test("the XSS corpus runs no script and breaks no CSP rule in TopicsLive", async ({ page }) => {
  const problems = await watch(page);
  const stack = Stack.start();

  try {
    const items: Item[] = (await stack.reply()).ready;
    expect(items.length).toBeGreaterThan(30);

    await test.step("log in through the Keycloak login page", async () => {
      await page.goto("/");
      await page.getByRole("button", { name: "Log in" }).click();
      await page.locator("#username").fill("dev-user");
      await page.locator("#password").fill(password("dev-user"));
      await page.locator("#kc-login").click();
      await page.waitForURL("http://localhost:4000/");
      await expect(page.locator("[data-phx-main].phx-connected")).toBeVisible();
      await expect(page.locator("#topic-tree")).toContainText("No topics.");
    });

    await test.step("publish the corpus to the open page", async () => {
      for (const [index] of items.entries()) await stack.publish(index);
      await expect(page.locator("#message-list [data-message]")).toHaveCount(items.length);
      await expectNoScript(page, problems, "after the publish of the corpus");
    });

    for (const [index, item] of items.entries()) {
      await test.step(item.name, async () => {
        await selectTopic(page, item);
        await expectText(page, "#detail-count", "Messages received: 1");

        // The view of the previous item stays selected, so click each view.
        await expectView(page, "JSON", item.json);
        await expectNoScript(page, problems, `${item.name}: JSON view`);
        await expectView(page, "Hex", item.hex);
        await expectNoScript(page, problems, `${item.name}: hex view`);
        await expectView(page, "Text", item.text);
        await expect(page.locator("#detail-truncated")).toHaveCount(item.cut ? 1 : 0);
        await expectNoScript(page, problems, `${item.name}: text view`);

        // A live update of the selected topic.
        await stack.publish(index);
        await expectText(page, "#detail-count", "Messages received: 2");
        await expectText(page, "#message-list [data-message]:first-child [data-message-topic]", item.shownTopic);
        await expectText(page, "#detail-payload", item.text);
        await expectNoScript(page, problems, `${item.name}: after a live update`);
      });
    }
  } finally {
    await stack.stop();
  }
});
