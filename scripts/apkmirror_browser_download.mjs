#!/usr/bin/env node
import { chromium } from "playwright";
import { readFile, stat } from "node:fs/promises";

const [mode, url, refererOrOutput, outputOrCookies, cookiesOrUserAgent, userAgentMaybe] = process.argv.slice(2);
const htmlMode = mode === "html";
const referer = htmlMode ? url : refererOrOutput;
const output = htmlMode ? refererOrOutput : outputOrCookies;
const cookiesPath = htmlMode ? outputOrCookies : cookiesOrUserAgent;
const userAgentPath = htmlMode ? cookiesOrUserAgent : userAgentMaybe;
if (!["html", "download"].includes(mode) || !url || !output || (!htmlMode && !referer)) {
  console.error("usage: apkmirror_browser_download.mjs html URL OUTPUT [COOKIES_FILE] [USER_AGENT_FILE]");
  console.error("   or: apkmirror_browser_download.mjs download URL REFERER OUTPUT [COOKIES_FILE] [USER_AGENT_FILE]");
  process.exit(2);
}

const readOptional = async (path) => {
  if (!path) return "";
  try { return (await readFile(path, "utf8")).trim(); } catch { return ""; }
};

let browser;
try {
  const [cookieHeader, userAgent] = await Promise.all([
    readOptional(cookiesPath),
    readOptional(userAgentPath),
  ]);
  browser = await chromium.launch({ headless: true, args: ["--no-sandbox"] });
  const context = await browser.newContext({
    acceptDownloads: true,
    ...(userAgent ? { userAgent } : {}),
  });

  if (cookieHeader) {
    const cookies = cookieHeader.split(";").map((part) => part.trim()).filter(Boolean)
      .map((part) => {
        const separator = part.indexOf("=");
        if (separator <= 0) return null;
        return {
          name: part.slice(0, separator).trim(),
          value: part.slice(separator + 1).trim(),
          domain: ".apkmirror.com",
          path: "/",
          secure: true,
          sameSite: "Lax",
        };
      }).filter(Boolean);
    if (cookies.length) await context.addCookies(cookies);
  }

  const page = await context.newPage();
  page.setDefaultNavigationTimeout(90000);
  const waitForClearance = async () => {
    const state = await page.waitForFunction(() => {
      const title = (document.title || "").toLowerCase();
      const body = (document.body?.innerText || "").toLowerCase().slice(0, 2400);
      if (/you are unable to access|sorry, you have been blocked|website owner to let them know/.test(title + " " + body)) return "blocked";
      if (/just a moment|attention required|checking your browser|checking if the site connection is secure|verify you are human|performing security verification|cf-chl-|cf-turnstile/.test(title + " " + body)) return false;
      return (document.body?.innerText || "").trim().length > 80 ? "clear" : false;
    }, null, { timeout: 90000, polling: 1000 });
    const result = await state.jsonValue();
    if (result === "blocked") {
      const title = await page.title().catch(() => "");
      const body = await page.locator("body").innerText({ timeout: 3000 }).catch(() => "");
      throw new Error(`APKMirror explicitly blocked this browser session; title=${JSON.stringify(title)}, body=${JSON.stringify(body.slice(0, 500))}`);
    }
  };
  const dismissConsent = async () => {
    for (const selector of ["#onetrust-accept-btn-handler", "button:has-text('Accept')", "button:has-text('Agree')"]) {
      const button = page.locator(selector).first();
      if (await button.isVisible().catch(() => false)) {
        await button.click({ timeout: 3000 }).catch(() => {});
        break;
      }
    }
  };

  if (htmlMode) {
    console.log("APKMirror browser fallback: warming a browser session on the homepage.");
    await page.goto("https://www.apkmirror.com/", { waitUntil: "domcontentloaded" });
    await waitForClearance();
    await dismissConsent();
    console.log("APKMirror browser fallback: opening the requested page in the warmed session.");
    await page.goto(url, { waitUntil: "domcontentloaded" });
    await waitForClearance();
    const html = await page.content();
    if (/attention required|cf-chl-|cf-turnstile|checking if the site connection is secure|checking your browser|just a moment\\.\\.\\.|you are unable to access|sorry, you have been blocked|website owner to let them know/i.test(html)) {
      throw new Error("Chromium still received an APKMirror challenge or access-denied page.");
    }
    await (await import("node:fs/promises")).writeFile(output, html, "utf8");
    const info = await stat(output);
    if (!info.size) throw new Error("Browser returned an empty HTML page.");
    console.log(`APKMirror browser page saved: ${info.size} bytes.`);
  } else {
    console.log("APKMirror browser fallback: warming a browser session on the APK detail page.");
    await page.goto(referer, { waitUntil: "domcontentloaded" });
    await waitForClearance();
    await dismissConsent();
    console.log("APKMirror browser fallback: opening the final download URL.");
    const downloadPromise = page.waitForEvent("download", { timeout: 90000 });
    const navigationPromise = page.goto(url, { waitUntil: "domcontentloaded", referer })
      .catch((error) => {
        // Chromium commonly aborts the navigation once the response becomes a download.
        if (!String(error?.message || error).includes("net::ERR_ABORTED")) throw error;
        return null;
      });
    const [download] = await Promise.all([downloadPromise, navigationPromise]);
    const failure = await download.failure();
    if (failure) throw new Error(`Browser download failed: ${failure}`);
    await download.saveAs(output);
    const info = await stat(output);
    if (!info.isFile() || info.size === 0) throw new Error("Browser produced an empty download.");
    console.log(`APKMirror browser download saved: ${info.size} bytes (${download.suggestedFilename()}).`);
  }
  await context.close();
} catch (error) {
  console.error(`APKMirror browser fallback failed: ${error?.message || error}`);
  process.exitCode = 1;
} finally {
  if (browser) await browser.close().catch(() => {});
}
