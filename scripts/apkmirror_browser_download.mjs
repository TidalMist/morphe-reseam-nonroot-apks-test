#!/usr/bin/env node
import { chromium } from "playwright";
import { readFile, stat } from "node:fs/promises";

const [url, referer, output, cookiesPath, userAgentPath] = process.argv.slice(2);
if (!url || !referer || !output) {
  console.error("usage: apkmirror_browser_download.mjs URL REFERER OUTPUT [COOKIES_FILE] [USER_AGENT_FILE]");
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
  page.setDefaultNavigationTimeout(60000);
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
  await context.close();
} catch (error) {
  console.error(`APKMirror browser fallback failed: ${error?.message || error}`);
  process.exitCode = 1;
} finally {
  if (browser) await browser.close().catch(() => {});
}
