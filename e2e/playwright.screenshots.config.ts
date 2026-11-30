import { defineConfig } from '@playwright/test';
import base from './playwright.config';

// README screenshots only (npm run screenshots): same isolated stack and seeded demo data as the tests, different spec folder.
export default defineConfig({
  ...base,
  testMatch: ['screenshots/**/*.spec.ts'],
  testIgnore: [],
  retries: 0,
  reporter: [['list']],
});
