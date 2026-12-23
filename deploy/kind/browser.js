// Login through Keycloak and a live topic, in Chromium. Run by scripts/ci/kind.sh.
// Environment: PLAYWRIGHT (the module), PROXY_PORT, IDP_PORT, USER_PASSWORD, KUBECONFIG_FILE,
// MODE ("live" or "login").
const { execFileSync } = require("node:child_process");
const { randomBytes } = require("node:crypto");
const { join } = require("node:path");
const { chromium, expect } = require(process.env.PLAYWRIGHT);

const app = "https://mqtt-lens.example.com";
const idp = "http://keycloak.idp.svc.cluster.local:8080";

function publish(topic) {
  const script = join(__dirname, "publish.sh");
  execFileSync("bash", [script, process.env.KUBECONFIG_FILE, topic, "kind-test"], {
    stdio: "inherit",
  });
}

async function submit(page, password) {
  await page.goto(`${app}/login`);
  await page.getByRole("button", { name: "Log in" }).click();
  await page.locator("#username").fill("reader");
  await page.locator("#password").fill(password);
  await page.locator("#kc-login").click();
}

async function expectNoSession(page) {
  await page.goto(`${app}/`);
  await expect(page).toHaveURL(`${app}/login`);
}

async function liveTopic(page) {
  const topic = `kind-${randomBytes(6).toString("hex")}`;
  const tree = page.locator("#topic-tree");
  // The app subscribes before this check: an other message shows first.
  await expect(async () => {
    publish("warmup");
    await expect(tree).toContainText("warmup", { timeout: 2000 });
  }).toPass({ timeout: 30000 });
  await expect(tree).not.toContainText(topic);

  // The role denies hidden/#. This message goes first, so it is done when the next one shows.
  publish(`hidden/${topic}`);
  publish(topic);
  await expect(tree).toContainText(topic, { timeout: 30000 });
  await expect(tree).not.toContainText("hidden");
  await expect(page.locator("#message-list")).not.toContainText("hidden");
  console.log("browser: the live topic shows and the denied topic does not");
}

async function main() {
  const resolve = [
    `MAP mqtt-lens.example.com:443 127.0.0.1:${process.env.PROXY_PORT}`,
    `MAP keycloak.idp.svc.cluster.local:8080 127.0.0.1:${process.env.IDP_PORT}`,
  ].join(", ");
  const browser = await chromium.launch({
    args: [`--host-resolver-rules=${resolve}`, `--unsafely-treat-insecure-origin-as-secure=${idp}`],
  });

  try {
    // The certificate of the proxy is self-signed and made for this run.
    const context = await browser.newContext({ ignoreHTTPSErrors: true });
    const page = await context.newPage();

    await expectNoSession(page);
    console.log("browser: no session gives the login page");

    await submit(page, `${process.env.USER_PASSWORD}-wrong`);
    await expect(page.getByText("Invalid username or password")).toBeVisible();
    await expectNoSession(page);
    console.log("browser: a wrong password gives no session");

    await submit(page, process.env.USER_PASSWORD);
    await page.waitForURL(`${app}/`);
    await expect(page.locator("[data-phx-main].phx-connected")).toBeVisible();
    await expect(page.getByText("Signed in as")).toBeVisible();
    console.log("browser: the login gives a session");

    if (process.env.MODE === "live") await liveTopic(page);
    console.log("browser: pass");
  } finally {
    await browser.close();
  }
}

main().catch((error) => {
  console.error(error.message);
  process.exit(1);
});
