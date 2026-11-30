import * as fs from 'node:fs';
import * as path from 'node:path';
import { expect, test } from '../helpers/fixtures';
import { statePath } from '../helpers/env';
import { apiAs, setOrderStatus } from '../helpers/data';

/**
 * Takes the README screenshots from the seeded e2e stack (demo data only, fake companies and people).
 *   cd e2e && npm run screenshots        ->  ../docs/screenshots/*.png
 * Not part of the normal suite: it only runs through playwright.screenshots.config.ts.
 */
const OUT = path.resolve(__dirname, '..', '..', 'docs', 'screenshots');
test.beforeAll(() => fs.mkdirSync(OUT, { recursive: true }));
test.use({ viewport: { width: 1366, height: 820 } });

const shot = (page: import('@playwright/test').Page, name: string) => page.screenshot({ path: path.join(OUT, `${name}.png`) });

test.describe('guest', () => {
  test('login page', async ({ page }) => {
    await page.goto('/login');
    await expect(page.getByRole('button', { name: 'Sign in' })).toBeVisible();
    await shot(page, '01-login');
  });
});

test.describe('customer (Alice, Northwind Machinery)', () => {
  test.use({ storageState: statePath('customer') });

  test('catalog, order, quote and invoice', async ({ page }) => {
    await page.goto('/catalog');
    await expect(page.getByRole('table').first()).toBeVisible();
    await expect(page.getByRole('row').nth(2)).toBeVisible();
    await shot(page, '02-catalog');

    await page.goto('/orders/ORD-NWAAA-AAAA2');
    await expect(page.getByRole('heading', { level: 1 })).toContainText('ORD-NWAAA-AAAA2');
    await shot(page, '03-order-detail');

    await page.goto('/quotes/QUO-NWAAA-AAAA2');
    await expect(page.getByRole('heading', { level: 1 })).toContainText('QUO-NWAAA-AAAA2');
    await shot(page, '04-quote-detail');

    await page.goto('/invoices');
    await page.getByRole('link', { name: /INV-2026-/ }).first().click();
    await expect(page.getByRole('heading', { level: 1 })).toContainText('INV-2026-');
    await shot(page, '05-invoice-detail');
  });
});

test.describe('staff and admin back office', () => {
  test.describe('staff', () => {
    test.use({ storageState: statePath('staff') });
    test('dashboard', async ({ page }) => {
      await page.goto('/admin');
      await expect(page.getByRole('navigation', { name: 'Back office' })).toBeVisible();
      await page.waitForLoadState('networkidle');
      await shot(page, '06-admin-dashboard');
    });
  });

  test.describe('admin', () => {
    test.use({ storageState: statePath('admin') });
    test('audit log', async ({ page }) => {
      // A couple of real staff actions so the log is not nearly empty (the order is demo data; the shots above were already taken).
      const staff = await apiAs('staff');
      await setOrderStatus(staff, 'ORD-NWAAA-AAAA2', 'confirmed');
      await setOrderStatus(staff, 'ORD-NWAAA-AAAA2', 'shipped');
      await page.goto('/admin/audit-log');
      await expect(page.getByRole('table', { name: 'Audit log' })).toBeVisible();
      await page.waitForLoadState('networkidle');
      await shot(page, '07-audit-log');
    });
  });
});
