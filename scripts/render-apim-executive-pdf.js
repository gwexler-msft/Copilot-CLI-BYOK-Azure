'use strict';

const crypto = require('node:crypto');
const fs = require('node:fs');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { spawn } = require('node:child_process');

const REPOSITORY_ROOT = path.resolve(__dirname, '..');
const NETWORK_URL_PATTERN = /^(?:https?|wss?):/iu;
const PRINT_OPTIONS = Object.freeze({
  landscape: true,
  displayHeaderFooter: false,
  printBackground: true,
  scale: 1,
  paperWidth: 11,
  paperHeight: 8.5,
  marginTop: 0.35,
  marginBottom: 0.35,
  marginLeft: 0.35,
  marginRight: 0.35,
  pageRanges: '',
  preferCSSPageSize: false,
  omitBackground: false,
  generateTaggedPDF: false,
  generateDocumentOutline: false,
  transferMode: 'ReturnAsBase64'
});

function usage(message) {
  if (message) console.error(message);
  console.error('Usage: node render-apim-executive-pdf.js --browser-executable <path> --html <path> --output <path>');
  process.exitCode = 2;
}

function parseArguments(argv) {
  const values = Object.create(null);
  for (let index = 0; index < argv.length; index += 1) {
    const name = argv[index];
    if (!['--browser-executable', '--html', '--output'].includes(name)) {
      throw new Error(`Unknown argument: ${name}`);
    }
    if (index + 1 >= argv.length || argv[index + 1].startsWith('--')) {
      throw new Error(`Missing value for ${name}.`);
    }
    const key = name.slice(2);
    if (values[key] !== undefined) throw new Error(`Duplicate argument: ${name}`);
    values[key] = argv[index + 1];
    index += 1;
  }
  for (const name of ['--browser-executable', '--html', '--output']) {
    if (values[name.slice(2)] === undefined) throw new Error(`Missing required argument: ${name}`);
  }
  return values;
}

function isInsideRepository(candidate) {
  const relative = path.relative(REPOSITORY_ROOT, candidate);
  return relative === '' || (!relative.startsWith(`..${path.sep}`) && relative !== '..' && !path.isAbsolute(relative));
}

function requireExistingFile(value, label) {
  const resolved = path.resolve(value);
  let stat;
  try {
    stat = fs.statSync(resolved);
  } catch (error) {
    throw new Error(`${label} does not exist: ${resolved} (${error.code || error.message})`);
  }
  if (!stat.isFile()) throw new Error(`${label} is not a file: ${resolved}`);
  return resolved;
}

function requireOutputPath(value) {
  const resolved = path.resolve(value);
  if (isInsideRepository(resolved)) throw new Error(`PDF output must remain outside the repository: ${resolved}`);
  if (fs.existsSync(resolved)) throw new Error(`PDF output already exists; choose an immutable new filename: ${resolved}`);
  const parent = path.dirname(resolved);
  if (!fs.existsSync(parent) || !fs.statSync(parent).isDirectory()) {
    throw new Error(`PDF output directory does not exist: ${parent}`);
  }
  return resolved;
}

function sha256(bytes) {
  return crypto.createHash('sha256').update(bytes).digest('hex');
}

function delay(milliseconds) {
  return new Promise(resolve => setTimeout(resolve, milliseconds));
}

async function waitForExit(browser, timeoutMs) {
  if (browser.exitCode !== null) return true;
  return new Promise(resolve => {
    const timer = setTimeout(() => resolve(false), timeoutMs);
    browser.once('exit', () => {
      clearTimeout(timer);
      resolve(true);
    });
  });
}

async function removeDirectoryWithRetry(directory) {
  for (let attempt = 0; attempt < 20; attempt += 1) {
    try {
      fs.rmSync(directory, { recursive: true, force: true });
      return;
    } catch (error) {
      if (!['EPERM', 'EBUSY'].includes(error.code) || attempt === 19) throw error;
      await delay(100);
    }
  }
}

function requestJson(port, requestPath) {
  return new Promise((resolve, reject) => {
    const request = http.request({
      hostname: '127.0.0.1',
      port,
      path: requestPath,
      method: 'PUT',
      timeout: 10000
    }, response => {
      const chunks = [];
      response.on('data', chunk => chunks.push(chunk));
      response.on('end', () => {
        const text = Buffer.concat(chunks).toString('utf8');
        if (response.statusCode < 200 || response.statusCode >= 300) {
          reject(new Error(`Chromium DevTools returned ${response.statusCode}: ${text}`));
          return;
        }
        try {
          resolve(JSON.parse(text));
        } catch (error) {
          reject(new Error(`Chromium DevTools returned invalid JSON: ${error.message}`));
        }
      });
    });
    request.on('timeout', () => request.destroy(new Error('Chromium DevTools request timed out.')));
    request.on('error', reject);
    request.end();
  });
}

class DevToolsClient {
  constructor(url) {
    this.url = url;
    this.nextId = 1;
    this.pending = new Map();
    this.listeners = new Map();
    this.socket = null;
  }

  async connect() {
    this.socket = new WebSocket(this.url);
    await new Promise((resolve, reject) => {
      const timeout = setTimeout(() => reject(new Error('Timed out connecting to Chromium DevTools.')), 10000);
      this.socket.addEventListener('open', () => {
        clearTimeout(timeout);
        resolve();
      }, { once: true });
      this.socket.addEventListener('error', () => {
        clearTimeout(timeout);
        reject(new Error('Chromium DevTools WebSocket connection failed.'));
      }, { once: true });
    });
    this.socket.addEventListener('message', event => this.onMessage(event.data));
    this.socket.addEventListener('close', () => {
      const error = new Error('Chromium DevTools WebSocket closed unexpectedly.');
      for (const { reject } of this.pending.values()) reject(error);
      this.pending.clear();
    });
  }

  onMessage(data) {
    let message;
    try {
      message = JSON.parse(String(data));
    } catch {
      return;
    }
    if (message.id) {
      const pending = this.pending.get(message.id);
      if (!pending) return;
      this.pending.delete(message.id);
      clearTimeout(pending.timeout);
      if (message.error) pending.reject(new Error(`${pending.method}: ${message.error.message || JSON.stringify(message.error)}`));
      else pending.resolve(message.result || {});
      return;
    }
    if (!message.method) return;
    for (const listener of this.listeners.get(message.method) || []) listener(message.params || {});
  }

  send(method, params = {}) {
    const id = this.nextId;
    this.nextId += 1;
    return new Promise((resolve, reject) => {
      const timeout = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`${method}: DevTools command timed out.`));
      }, 30000);
      this.pending.set(id, { resolve, reject, timeout, method });
      try {
        this.socket.send(JSON.stringify({ id, method, params }));
      } catch (error) {
        clearTimeout(timeout);
        this.pending.delete(id);
        reject(error);
      }
    });
  }

  on(method, listener) {
    const listeners = this.listeners.get(method) || [];
    listeners.push(listener);
    this.listeners.set(method, listeners);
    return () => {
      const current = this.listeners.get(method) || [];
      this.listeners.set(method, current.filter(candidate => candidate !== listener));
    };
  }

  waitFor(method, timeoutMs = 30000) {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        remove();
        reject(new Error(`${method}: timed out waiting for DevTools event.`));
      }, timeoutMs);
      const remove = this.on(method, params => {
        clearTimeout(timer);
        remove();
        resolve(params);
      });
    });
  }

  close() {
    if (this.socket && this.socket.readyState === WebSocket.OPEN) this.socket.close();
  }
}

async function waitForDevToolsPort(portFile, browser, stderr) {
  const deadline = Date.now() + 15000;
  let lastReadError = '';
  while (Date.now() < deadline) {
    try {
      const contents = fs.readFileSync(portFile, 'utf8');
      const newline = contents.indexOf('\n');
      if (newline > 0) {
        const port = Number(contents.slice(0, newline).trim());
        const browserPath = contents.slice(newline + 1).trim();
        if (Number.isInteger(port) && port > 0 && browserPath.length > 0) return port;
      }
    } catch (error) {
      if (!['ENOENT', 'EBUSY', 'EPERM'].includes(error.code)) throw error;
      lastReadError = `${error.code}: ${error.message}`;
    }
    if (browser.exitCode !== null) {
      throw new Error(`Chromium exited before DevTools was ready (code ${browser.exitCode}). ${stderr.join('').trim()}`);
    }
    await delay(50);
  }
  const retryDetail = lastReadError ? ` Last transient read error: ${lastReadError}` : '';
  throw new Error(`Timed out waiting for a complete Chromium DevToolsActivePort file. ${stderr.join('').trim()}${retryDetail}`);
}

function assertNoNetworkRequests(networkRequests, phase) {
  if (networkRequests.length) {
    throw new Error(`The report attempted network access during ${phase}, which is prohibited for PDF rendering: ${networkRequests.join(', ')}`);
  }
}

function inspectPdf(bytes) {
  const prefix = bytes.subarray(0, 8).toString('latin1');
  const suffix = bytes.subarray(Math.max(0, bytes.length - 2048)).toString('latin1');
  if (!prefix.startsWith('%PDF-')) throw new Error('Chromium did not produce a PDF header.');
  if (!suffix.includes('%%EOF')) throw new Error('Chromium PDF is missing its EOF marker.');
  const source = bytes.toString('latin1');
  const pageCount = (source.match(/\/Type\s*\/Page(?!s)\b/gu) || []).length;
  if (pageCount < 1) throw new Error('Chromium PDF does not contain a page object.');
  const mediaBoxes = [...source.matchAll(/\/MediaBox\s*\[\s*([0-9.]+)\s+([0-9.]+)\s+([0-9.]+)\s+([0-9.]+)\s*\]/gu)]
    .map(match => ({ x0: Number(match[1]), y0: Number(match[2]), x1: Number(match[3]), y1: Number(match[4]) }));
  return {
    version: prefix.slice(1).trim(),
    bytes: bytes.length,
    pageCount,
    mediaBoxes: mediaBoxes.slice(0, pageCount),
    sha256: sha256(bytes)
  };
}

async function evaluateLayout(client) {
  const result = await client.send('Runtime.evaluate', {
    expression: `(() => {
      const round = value => Math.round(value * 100) / 100;
      const tableMetrics = selector => {
        const table = document.querySelector(selector);
        if (!table) return null;
        const style = getComputedStyle(table);
        const header = getComputedStyle(table.querySelector('thead'));
        return {
          widthPx: round(table.getBoundingClientRect().width),
          clientWidthPx: table.clientWidth,
          scrollWidthPx: table.scrollWidth,
          overflowPx: Math.max(0, table.scrollWidth - table.clientWidth),
          tableLayout: style.tableLayout,
          headerDisplay: header.display,
          columnWidths: Array.from(table.querySelectorAll('col'), column => getComputedStyle(column).width),
          rowCount: table.tBodies.length ? table.tBodies[0].rows.length : 0
        };
      };
      const model = tableMetrics('.model-table');
      const hierarchy = tableMetrics('.hierarchy-table');
      const overflowingCells = Array.from(document.querySelectorAll('.model-table td,.model-table th,.hierarchy-table td,.hierarchy-table th'))
        .filter(cell => cell.scrollWidth > cell.clientWidth + 1).length;
      return {
        printLayout: document.querySelector('meta[name="report-print-layout"]')?.content || null,
        viewportWidthPx: window.innerWidth,
        documentWidthPx: document.documentElement.scrollWidth,
        model,
        hierarchy,
        overflowingCellCount: overflowingCells,
        tableRowBreakInside: getComputedStyle(document.querySelector('.hierarchy-table tbody tr')).breakInside,
        sectionBreakInside: getComputedStyle(document.querySelector('#caller-hierarchy').closest('section')).breakInside
      };
    })()`,
    returnByValue: true,
    awaitPromise: true
  });
  if (result.exceptionDetails) throw new Error(`Could not evaluate PDF layout: ${result.exceptionDetails.text || 'runtime exception'}`);
  return result.result.value;
}

function assertDeterministicLayout(layout) {
  if (layout.printLayout !== 'letter-landscape-fixed-table') throw new Error('Rendered HTML is missing deterministic print-layout metadata.');
  if (layout.overflowingCellCount !== 0 || !layout.model || !layout.hierarchy) {
    throw new Error(`Rendered table layout overflowed: ${JSON.stringify(layout)}`);
  }
  for (const [name, table] of Object.entries({ model: layout.model, hierarchy: layout.hierarchy })) {
    if (table.tableLayout !== 'fixed' || table.headerDisplay !== 'table-header-group' || table.overflowPx > 1) {
      throw new Error(`${name} table does not have the required deterministic print layout: ${JSON.stringify(table)}`);
    }
  }
  if (layout.documentWidthPx > layout.viewportWidthPx + 1) {
    throw new Error(`Rendered document exceeds the print viewport: ${JSON.stringify(layout)}`);
  }
}

async function renderPdf(browserExecutable, htmlPath, outputPath) {
  const profileRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'byok-executive-pdf-'));
  const portFile = path.join(profileRoot, 'DevToolsActivePort');
  const stderr = [];
  let browser;
  let client;
  let temporaryOutput = '';
  let metadata;
  try {
    const browserArguments = [
      '--headless=new',
      '--disable-background-networking',
      '--disable-component-update',
      '--disable-default-apps',
      '--disable-extensions',
      '--disable-features=AutofillServerCommunication,InterestFeedContentSuggestions,MediaRouter,OptimizationHints',
      '--disable-sync',
      '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1, EXCLUDE localhost',
      '--metrics-recording-only',
      '--no-first-run',
      '--no-default-browser-check',
      '--remote-debugging-address=127.0.0.1',
      '--remote-debugging-port=0',
      `--user-data-dir=${profileRoot}`,
      'about:blank'
    ];
    browser = spawn(browserExecutable, browserArguments, { windowsHide: true, stdio: ['ignore', 'ignore', 'pipe'] });
    browser.stderr.on('data', chunk => {
      stderr.push(chunk.toString('utf8'));
      if (stderr.join('').length > 65536) stderr.splice(0, stderr.length - 1);
    });
    const port = await waitForDevToolsPort(portFile, browser, stderr);
    const target = await requestJson(port, `/json/new?${encodeURIComponent('about:blank')}`);
    client = new DevToolsClient(target.webSocketDebuggerUrl);
    await client.connect();
    const networkRequests = [];
    client.on('Network.requestWillBeSent', request => {
      if (NETWORK_URL_PATTERN.test(request.request.url)) networkRequests.push(request.request.url);
    });
    await client.send('Network.enable');
    await client.send('Network.setBlockedURLs', { urls: ['http://*', 'https://*', 'ws://*', 'wss://*'] });
    await client.send('Page.enable');
    await client.send('Emulation.setEmulatedMedia', { media: 'print' });
    const printableWidthPx = Math.round((PRINT_OPTIONS.paperWidth - PRINT_OPTIONS.marginLeft - PRINT_OPTIONS.marginRight) * 96);
    await client.send('Emulation.setDeviceMetricsOverride', {
      width: printableWidthPx,
      height: Math.round((PRINT_OPTIONS.paperHeight - PRINT_OPTIONS.marginTop - PRINT_OPTIONS.marginBottom) * 96),
      deviceScaleFactor: 1,
      mobile: false
    });
    const loaded = client.waitFor('Page.loadEventFired');
    const navigation = await client.send('Page.navigate', { url: pathToFileURL(htmlPath).href });
    if (navigation.errorText) throw new Error(`Could not navigate to the report HTML: ${navigation.errorText}`);
    await loaded;
    await delay(100);
    const layout = await evaluateLayout(client);
    assertDeterministicLayout(layout);
    assertNoNetworkRequests(networkRequests, 'HTML loading and layout evaluation');
    const browserVersion = await client.send('Browser.getVersion');
    const result = await client.send('Page.printToPDF', PRINT_OPTIONS);
    await delay(50);
    assertNoNetworkRequests(networkRequests, 'PDF printing');
    if (typeof result.data !== 'string' || result.data.length === 0) throw new Error('Chromium returned an empty PDF.');
    const pdfBytes = Buffer.from(result.data, 'base64');
    const pdf = inspectPdf(pdfBytes);
    const expectedWidth = 792;
    const expectedHeight = 612;
    if (pdf.mediaBoxes.length && pdf.mediaBoxes.some(box => Math.abs((box.x1 - box.x0) - expectedWidth) > 0.5 || Math.abs((box.y1 - box.y0) - expectedHeight) > 0.5)) {
      throw new Error(`Chromium PDF page geometry is not Letter landscape: ${JSON.stringify(pdf.mediaBoxes)}`);
    }
    temporaryOutput = `${outputPath}.tmp-${crypto.randomUUID()}`;
    fs.writeFileSync(temporaryOutput, pdfBytes, { flag: 'wx' });
    metadata = {
      schemaVersion: 1,
      renderer: 'render-apim-executive-pdf.js',
      browser: {
        product: browserVersion.product,
        protocolVersion: browserVersion.protocolVersion,
        revision: browserVersion.revision,
        userAgent: browserVersion.userAgent,
        jsVersion: browserVersion.jsVersion
      },
      networkRequests: networkRequests.length,
      printOptions: { ...PRINT_OPTIONS, transferMode: 'ReturnAsBase64' },
      pages: pdf,
      layout
    };
  } finally {
    if (client) {
      try {
        await client.send('Browser.close');
      } catch {
        // The browser may already be stopping after a navigation or print failure.
      }
      client.close();
    }
    if (browser && browser.exitCode === null) {
      try {
        browser.kill('SIGTERM');
      } catch {
        // The browser may already have exited after Browser.close.
      }
      if (!await waitForExit(browser, 5000) && browser.exitCode === null) browser.kill('SIGKILL');
    }
    if (browser && browser.exitCode === null) await waitForExit(browser, 2000);
    try {
      await removeDirectoryWithRetry(profileRoot);
    } catch (error) {
      if (temporaryOutput) fs.rmSync(temporaryOutput, { force: true });
      throw error;
    }
  }
  try {
    fs.renameSync(temporaryOutput, outputPath);
  } catch (error) {
    fs.rmSync(temporaryOutput, { force: true });
    throw error;
  }
  return metadata;
}

async function main() {
  let values;
  try {
    values = parseArguments(process.argv.slice(2));
    const browserExecutable = requireExistingFile(values['browser-executable'], 'Browser executable');
    const htmlPath = requireExistingFile(values.html, 'HTML report');
    const outputPath = requireOutputPath(values.output);
    if (isInsideRepository(htmlPath)) throw new Error(`HTML report must remain outside the repository: ${htmlPath}`);
    const metadata = await renderPdf(browserExecutable, htmlPath, outputPath);
    process.stdout.write(`${JSON.stringify(metadata)}\n`);
  } catch (error) {
    console.error(error.message || String(error));
    process.exitCode = 1;
  }
}

module.exports = Object.freeze({
  PRINT_OPTIONS,
  assertDeterministicLayout,
  assertNoNetworkRequests,
  inspectPdf,
  parseArguments,
  renderPdf,
  requireOutputPath
});

if (require.main === module) {
  main();
}
