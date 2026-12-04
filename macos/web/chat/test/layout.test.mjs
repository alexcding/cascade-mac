// Where the composer sits: the session chat overlay's side margins (TranscriptChatOverlay: 24pt
// either side) inside Synara's centred chat column, in Synara's grey tray with its status row
// (permissions, model, context) under the card, at the foot of the page, and the transcript's
// viewport ending at the composer's bottom edge.
//
// happy-dom lays nothing out, so the page it draws is laid out by headless Chrome, with the
// built stylesheet, at a full-window width and at a narrow pane's (500px, the narrowest window
// headless Chrome opens). Without Chrome only the structure is checked.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { after, before, test } from "node:test";

import { context, fixture, loadPage, pageDir, providers, unload, waitFor } from "./harness.mjs";

const CHROME = process.env.CHROME_PATH ?? "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const SIDE = 24;
const COLUMN = 736; // Synara's --app-chat-max-width default, 46rem

let html;
before(async () => {
  const page = await loadPage();
  page.push("context", context);
  page.push("providers", providers);
  page.push("thread", { kind: "snapshot", snapshot: fixture.done });
  await waitFor(() => document.querySelector("[data-chat-composer-form]"), "the composer");
  html = document.documentElement.outerHTML;
});
after(async () => {
  await unload();
});

test("the composer floats on a dock under the transcript, its status row in its tray", () => {
  const root = document.querySelector("[data-chat-root]");
  const dock = root.querySelector(":scope > [data-chat-composer-dock]");
  assert.ok(dock, "the dock is the root's child");
  const slot = dock.querySelector(":scope > [data-chat-composer-slot]");
  assert.ok(slot, "the composer is in the dock");
  assert.match(slot.className, /\bbottom-full\b/);
  assert.match(slot.className, /app-density-chat-gutter-x/);
  const tray = slot.querySelector("[data-chat-composer-form][data-composer-tray-host] [data-composer-tray]");
  assert.ok(tray, "the composer's tray");
  const row = tray.querySelector(":scope > [data-chat-composer-status-row]");
  assert.ok(row, "the status row is in the tray");
  assert.equal(row.previousElementSibling?.hasAttribute("data-chat-composer-surface"), true, "under the input");
  assert.ok(row.querySelector('[aria-label="Change model and reasoning"]'), "the model picker sits in the row");
});

/** Lays the drawn page out in Chrome at `width`×`height` and measures it. */
function measure(width, height) {
  const dir = mkdtempSync(join(tmpdir(), "chat-layout-"));
  try {
    const probe = `<script>
      const root = document.querySelector("[data-chat-root]").getBoundingClientRect();
      const frame = document.querySelector("[data-chat-composer-form]").firstElementChild.getBoundingClientRect();
      const tray = document.querySelector("[data-composer-tray]").getBoundingClientRect();
      const surface = document.querySelector("[data-chat-composer-surface]").getBoundingClientRect();
      const row = document.querySelector("[data-chat-composer-status-row]").getBoundingClientRect();
      const pane = document.querySelector("[data-chat-root]").firstElementChild.getBoundingClientRect();
      document.body.setAttribute("data-measured", JSON.stringify({
        bottom: root.bottom - frame.bottom, left: frame.left - root.left, right: root.right - frame.right,
        trayBottom: root.bottom - tray.bottom, trayLeft: tray.left - frame.left, trayRight: frame.right - tray.right,
        surfaceBottom: surface.bottom, rowTop: row.top, rowBottom: tray.bottom - row.bottom,
        rowLeft: row.left - tray.left, rowRight: tray.right - row.right,
        width: frame.width, transcriptBottom: pane.bottom, composerBottom: frame.bottom,
      }));
    </script>`;
    const page = html
      .replace(/<script\b[^>]*>[\s\S]*?<\/script>/g, "")
      .replace(/<meta http-equiv="Content-Security-Policy"[^>]*>/, "")
      .replace("<head>", `<head><base href="${pathToFileURL(pageDir).href}/"><link rel="stylesheet" href="ChatPage.css">`)
      .replace("</body>", `${probe}</body>`);
    const file = join(dir, "page.html");
    writeFileSync(file, page);
    const dom = execFileSync(
      CHROME,
      ["--headless=new", "--disable-gpu", "--allow-file-access-from-files", `--window-size=${width},${height}`, "--dump-dom", pathToFileURL(file).href],
      { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 60_000 },
    );
    const json = /data-measured="([^"]*)"/.exec(dom)?.[1];
    assert.ok(json, "the page was measured");
    return JSON.parse(json.replaceAll("&quot;", '"'));
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

const chrome = existsSync(CHROME) ? false : "needs Chrome to lay the page out";

/** The tray spans the composer's column 6px above the page's foot (ChatView's gap under it),
 *  its status row right under the input, inside the tray's 4px padding. */
function assertTray(m) {
  assert.ok(Math.abs(m.trayBottom - 6) <= 1, `the tray ends 6px above the page's foot: ${m.trayBottom}`);
  assert.ok(Math.abs(m.trayLeft) <= 1 && Math.abs(m.trayRight) <= 1, "the tray spans the composer's column");
  assert.ok(m.rowTop >= m.surfaceBottom - 1 && m.rowTop - m.surfaceBottom <= 1, "the row is right under the input");
  assert.ok(m.rowBottom >= 0 && m.rowBottom <= 6, `the row ends the tray: ${m.rowBottom}`);
  assert.ok(m.rowLeft >= 0 && m.rowLeft <= 6 && m.rowRight >= 0 && m.rowRight <= 6, "the row spans the tray");
}

test("full window: the column is centred at its max width, in its tray", { skip: chrome }, () => {
  const m = measure(1400, 900);
  assertTray(m);
  assert.equal(Math.round(m.width), COLUMN);
  assert.ok(Math.abs(m.left - m.right) <= 1, `centred: ${m.left} vs ${m.right}`);
  assert.ok(Math.abs(m.transcriptBottom - m.composerBottom) <= 1, "the transcript ends at the composer's bottom");
});

test("narrow pane: 24px either side, in its tray", { skip: chrome }, () => {
  const m = measure(500, 800);
  assertTray(m);
  assert.equal(Math.round(m.left), SIDE);
  assert.equal(Math.round(m.right), SIDE);
  assert.ok(Math.abs(m.transcriptBottom - m.composerBottom) <= 1, "the transcript ends at the composer's bottom");
});
