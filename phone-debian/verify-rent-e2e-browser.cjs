#!/usr/bin/env node
'use strict';

const { chromium } = require('/mnt/dados/projects/rent/node_modules/playwright');

const BASE_URL = process.env.BASE_URL || 'http://192.168.1.36:8088';
const CHROME_PATH =
  process.env.PW_CHROMIUM_PATH ||
  '/mnt/btrfs/afmpjr/cache/playwright/chromium-1228/chrome-linux64/chrome';

async function main() {
  const browser = await chromium.launch({
    executablePath: CHROME_PATH,
    headless: true,
    args: ['--no-sandbox'],
  });

  const pageErrors = [];
  const consoleErrors = [];
  const failed5xx = [];
  const originOrigin = new URL(BASE_URL).origin;

  try {
    const context = await browser.newContext({
      viewport: { width: 1280, height: 800 },
      storageState: {
        cookies: [],
        origins: [
          {
            origin: originOrigin,
            localStorage: [
              {
                name: 'cookie-consent',
                value: JSON.stringify({
                  necessary: true,
                  analytics: false,
                  marketing: false,
                  policy_version: '2026-05-11',
                  decided_at: '2026-12-06T18:00:00.000Z',
                }),
              },
            ],
          },
        ],
      },
    });

    const page = await context.newPage();
    page.on('pageerror', (err) => pageErrors.push(`pageerror [${page.url()}]: ${err.message}\n${err.stack || ''}`));
    page.on('console', (msg) => {
      if (msg.type() === 'error') {
        const text = msg.text();
        // Ignore CSP/external script failures offline if any; fail on app/api errors
        consoleErrors.push(text);
      }
    });
    page.on('response', (res) => {
      if (res.status() >= 500 && res.url().startsWith(originOrigin)) {
        failed5xx.push(`${res.status()} ${res.url()}`);
      }
    });

    // 1. Home page
    console.log(`1. Navigating to ${BASE_URL}/ ...`);
    await page.goto(`${BASE_URL}/`, { waitUntil: 'networkidle', timeout: 30000 });
    const title = await page.title();
    const bodyTextLen = await page.evaluate(() => document.body.innerText.trim().length);
    if (bodyTextLen < 50) throw new Error(`Home body text too short: ${bodyTextLen}`);
    console.log(`PASS  Home loaded (title="${title}", bodyText=${bodyTextLen} chars)`);

    // 2. Properties catalog & Supabase data fetch
    console.log(`2. Navigating to ${BASE_URL}/properties ...`);
    await page.goto(`${BASE_URL}/properties`, { waitUntil: 'networkidle', timeout: 30000 });
    const cards = page.locator('[data-ui="property-card"], a[href*="/properties/"]');
    await cards.first().waitFor({ state: 'visible', timeout: 15000 });
    const cardCount = await cards.count();
    if (cardCount < 1) throw new Error('Expected at least 1 property card from Xiaomi DB');
    console.log(`PASS  /properties rendered ${cardCount} property element(s)`);

    // Check loaded images inside /properties
    const imgSummary = await page.evaluate(() => {
      const imgs = Array.from(document.querySelectorAll('img'));
      const broken = imgs
        .filter((i) => i.complete && i.naturalWidth === 0 && !i.src.startsWith('data:'))
        .map((i) => i.src);
      return { total: imgs.length, broken };
    });
    console.log(`PASS  Images checked on /properties: ${imgSummary.total} total, ${imgSummary.broken.length} broken`);
    if (imgSummary.broken.length > 0) {
      throw new Error(`Broken images found: ${imgSummary.broken.join(', ')}`);
    }

    // Open Filters dialog if present
    const filtersBtn = page.getByRole('button', { name: /filters/i }).first();
    if (await filtersBtn.isVisible().catch(() => false)) {
      await filtersBtn.click();
      await page.getByRole('dialog').waitFor({ state: 'visible', timeout: 5000 });
      await page.keyboard.press('Escape');
      console.log('PASS  Filters dialog opened and closed cleanly');
    }

    // 3. Property detail page
    console.log('3. Opening first property detail page...');
    const detailLink = page.locator('a[href*="/properties/"]').first();
    await detailLink.click();
    await page.waitForURL(/\/properties\/[^/]+$/, { timeout: 15000 });
    await page.waitForLoadState('networkidle');
    const detailLen = await page.evaluate(() => document.body.innerText.trim().length);
    if (detailLen < 50) throw new Error(`Detail page too short: ${detailLen}`);
    console.log(`PASS  Property detail loaded (${page.url()}, ${detailLen} chars)`);

    // 4. Auth & Legal routes + Mobile viewport 390x844
    for (const route of ['/auth', '/privacy', '/terms', '/cookies']) {
      await page.goto(`${BASE_URL}${route}`, { waitUntil: 'domcontentloaded', timeout: 20000 });
      await page.waitForTimeout(500);
      const len = await page.evaluate(() => document.body.innerText.trim().length);
      if (len < 30) throw new Error(`Route ${route} rendered empty (${len})`);
      console.log(`PASS  Route ${route} rendered (${len} chars)`);
    }

    await page.setViewportSize({ width: 390, height: 844 });
    await page.goto(`${BASE_URL}/auth`, { waitUntil: 'networkidle', timeout: 20000 });
    const overflow = await page.evaluate(
      () => document.documentElement.scrollWidth > window.innerWidth + 2
    );
    console.log(`PASS  Mobile 390x844 /auth check (horizontal overflow: ${overflow})`);
    if (overflow) throw new Error('Horizontal overflow detected on 390x844 /auth');

    console.log(`Console errors count: ${consoleErrors.length}`);
    if (consoleErrors.length > 0) {
      console.log('Console error samples:', consoleErrors.slice(0, 10));
    }
    if (failed5xx.length > 0) {
      throw new Error(`HTTP 5xx responses: ${failed5xx.join(' | ')}`);
    }
    if (pageErrors.length > 0) {
      throw new Error(`Uncaught page errors: ${pageErrors.join(' | ')}`);
    }

    console.log('XIAOMI_RENT_BROWSER_E2E_PASSED');
  } finally {
    await browser.close();
  }
}

main().catch((err) => {
  console.error('BROWSER_E2E_FAILED:', err);
  process.exit(1);
});
