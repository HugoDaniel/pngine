import { startServer, launchChrome, openPage, sleep } from '/Users/hugo/Dev/animader/animader/spike/tests/chrome.mjs';

const server = await startServer('/Users/hugo/clock-export-probe/out');
const browser = await launchChrome({ headless: true, width: 1400, height: 900 });
try {
  const page = await openPage(browser.client, server.url + '/index.html', { width: 1400, height: 900 });
  page.on('Runtime.consoleAPICalled', (e) => {
    console.log('console', e.type, e.args?.map((a) => a.value ?? a.description).join(' '));
  });
  page.on('Runtime.exceptionThrown', (e) => console.log('exception', e.exceptionDetails?.exception?.description ?? e.exceptionDetails?.text));
  await sleep(6000);
  console.log('errors', page.errors);
  console.log('demo', await page.eval('typeof window.animaderDemo'));
  console.log('state', await page.eval('window.animaderDemo?.state ?? null'));
  console.log('body', await page.eval('document.body.innerText.slice(0, 800)'));
  console.log('status', await page.eval('document.getElementById("status")?.textContent'));
  console.log('errorEl', await page.eval('({hidden: document.getElementById("error")?.hidden, text: document.getElementById("error-message")?.textContent})'));
  const { data } = await page.send('Page.captureScreenshot', { format: 'png' });
  const { writeFileSync } = await import('node:fs');
  writeFileSync('/tmp/clock-release.png', Buffer.from(data, 'base64'));
  await page.close();
} finally {
  await browser.close();
  await server.close();
}
