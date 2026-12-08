import assert from 'node:assert/strict';
import test from 'node:test';
import { mkdtemp, readFile, readdir, rm, symlink, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { createHash, randomUUID } from 'node:crypto';
import { fileURLToPath, pathToFileURL } from 'node:url';
import * as oauth from 'openid-client';
import lockfile from 'proper-lockfile';
import { generateKeyPair, jwtVerify, SignJWT } from 'jose';
import { acquireToken, configKey, createLoginRequest, credentialFailureMessage, enrollUser, loadKeyring, parseConfig, persistTokens, validateAccessClaims, validateCallbackRequest, withStoredSession } from './token.mjs';

const config = parseConfig({ issuer: 'https://identity.example.test/oauth2/fixture', clientId: 'fixture-client',
  audience: 'api://fixture-gateway', requiredScope: 'cli.invoke', subject: 'fixture-user', redirectUri: 'http://127.0.0.1:8765/callback' });
const { privateKey, publicKey } = await generateKeyPair('RS256');
const now = () => Math.floor(Date.now() / 1000);
const claims = changes => ({ iss: config.issuer, aud: config.audience, cid: config.clientId, sub: config.subject,
  uid: config.subject, scp: ['cli.invoke'], exp: now() + 3600, ...changes });
const sign = (changes = {}) => new SignJWT(claims(changes)).setProtectedHeader({ alg: 'RS256' }).sign(privateKey);
const verify = token => jwtVerify(token, publicKey, { algorithms: ['RS256'], issuer: config.issuer, audience: config.audience });

test('native keystore loading reports platform-local repair guidance without exposing loader errors', async () => {
  const keyring = { Entry: class {} };
  assert.equal(await loadKeyring(async () => keyring), keyring);
  for (const importModule of [
    async () => { throw new Error('private-native-loader-details'); },
    async () => ({}),
  ]) {
    await assert.rejects(loadKeyring(importModule), error => {
      const message = credentialFailureMessage(error);
      assert.ok(message.includes(`${process.platform}/${process.arch}`));
      assert.match(message, /npm ci --include=optional --ignore-scripts --no-fund/);
      assert.match(message, /another OS or Node architecture/);
      assert.match(message, /No credential was returned/);
      assert.ok(!message.includes('private-native-loader-details'));
      return true;
    });
  }
});

test('enrollment rejects a missing native keystore before network access, browser sign-in or config changes', async () => {
  const directory = await mkdtemp(join(tmpdir(), 'byok-okta-native-preflight-'));
  const path = join(directory, 'client.json');
  const loader = join(directory, 'missing-keyring.mjs');
  const contents = JSON.stringify({ ...config, subject: '' });
  const helper = fileURLToPath(new URL('./token.mjs', import.meta.url));
  try {
    await writeFile(path, contents);
    await writeFile(loader, `
      export async function resolve(specifier, context, nextResolve) {
        if (specifier === '@napi-rs/keyring') throw new Error('private-native-loader-details');
        if (specifier === 'open') throw new Error('Unexpected browser access');
        return nextResolve(specifier, context);
      }
    `);
    const preload = 'data:text/javascript,' + encodeURIComponent(
      'globalThis.fetch = () => { process.stderr.write("Unexpected network access\\n"); throw new Error("Network disabled"); };');
    const result = spawnSync(process.execPath, ['--no-warnings', '--experimental-loader', pathToFileURL(loader).href,
      '--import', preload, helper, '--config', path, '--enroll'], { encoding: 'utf8', timeout: 15000 });
    assert.equal(result.error, undefined);
    assert.equal(result.status, 1);
    assert.equal(result.stdout, '');
    assert.match(result.stderr, /native OS-keystore module could not load/);
    assert.match(result.stderr, /npm ci --include=optional --ignore-scripts --no-fund/);
    assert.ok(!result.stderr.includes('private-native-loader-details'));
    assert.ok(!result.stderr.includes('Unexpected network access') && !result.stderr.includes('Unexpected browser access'));
    assert.equal(await readFile(path, 'utf8'), contents);
    assert.deepEqual((await readdir(directory)).sort(), ['client.json', 'missing-keyring.mjs']);
  } finally { await rm(directory, { recursive: true, force: true }); }
});

test('Okta trust settings reject implicit servers, credentials and unsafe callbacks', () => {
  for (const changes of [{ issuer: 'http://identity.example.test/oauth2/fixture' }, { issuer: 'https://identity.example.test' },
    { issuer: 'https://user:password@identity.example.test/oauth2/fixture' }, { issuer: 'https://127.0.0.1/oauth2/fixture' },
    { issuer: config.issuer + '/' }, { clientSecret: 'forbidden' }, { subject: 'mutable@example.test' },
    { redirectUri: 'http://0.0.0.0:8765/callback' }, { redirectUri: 'http://localhost:8765/callback' },
    { redirectUri: 'http://127.0.0.1:80/callback' }, { requiredScope: 'offline_access' }]) {
    assert.throws(() => parseConfig({ ...config, ...changes }));
  }
  assert.notEqual(configKey(config), configKey({ ...config, subject: 'other-user' }));
  assert.throws(() => parseConfig({ ...config, subject: '' }), /--enroll/);
  assert.equal(parseConfig({ ...config, subject: '' }, { enroll: true }).subject, '');
  for (const subject of [undefined, null, 'mutable@example.test', '<USER_ID>', ' user ']) {
    assert.throws(() => parseConfig({ ...config, subject }, { enroll: true }));
  }
});

test('signed access tokens retain an immutable user, exact client and API scope', async () => {
  const token = await sign();
  const verified = await verify(token);
  assert.ok(validateAccessClaims(verified.payload, verified.protectedHeader, config) > now());
  for (const changes of [{ cid: 'other-client' }, { uid: 'other-user' }, { sub: 'other-user' },
    { scp: 'cli.invoke' }, { scp: ['other'] }, { scp: ['cli.invoke', 'cli.invoke'] }, { exp: 'invalid' }]) {
    assert.throws(() => validateAccessClaims(claims(changes), { alg: 'RS256' }, config));
  }
  await assert.rejects(verify(await sign({ iss: 'https://other.example.test/oauth2/fixture' })));
  await assert.rejects(verify(await sign({ aud: 'other-audience' })));
  await assert.rejects(verify(await sign({ exp: now() - 30 })));
  const other = await generateKeyPair('RS256');
  await assert.rejects(verify(await new SignJWT(claims()).setProtectedHeader({ alg: 'RS256' }).sign(other.privateKey)));
});

test('valid cached tokens do not refresh; expiry rotates the refresh grant exactly once', async () => {
  const first = await sign();
  let cached = { accessToken: first, refreshToken: 'refresh-first' };
  let calls = 0;
  const session = { load: async () => cached, save: async value => { cached = value; }, clear: async () => { cached = null; } };
  const renewed = await sign({ jti: 'renewed' });
  const authorization = { verify, refresh: async token => {
    assert.equal(token, 'refresh-first'); calls++;
    return { access_token: renewed, refresh_token: 'refresh-second', token_type: 'Bearer' };
  } };
  assert.equal(await acquireToken(config, session, authorization), first);
  assert.equal(calls, 0);
  cached.accessToken = await sign({ exp: now() - 1 });
  assert.equal(await acquireToken(config, session, authorization), renewed);
  assert.equal(cached.refreshToken, 'refresh-second');
  assert.equal(calls, 1);
  assert.equal(await acquireToken(config, session, authorization), renewed);
  assert.equal(calls, 1);
});

test('renewal and vault failures never release a token or switch the pinned user', async () => {
  let cached = { refreshToken: 'refresh-first' };
  const session = { load: async () => cached, save: async value => { cached = value; }, clear: async () => { cached = null; } };
  await assert.rejects(acquireToken(config, session, { verify, refresh: async () => { throw { error: 'invalid_grant' }; } }));
  assert.equal(cached, null);
  await assert.rejects(acquireToken(config, session, { verify, refresh: async () => assert.fail('Must not start a grant') }));
  const tokens = { access_token: await sign({ sub: 'other-user', uid: 'other-user' }), refresh_token: 'refresh-other', token_type: 'Bearer' };
  await assert.rejects(persistTokens(tokens, null, config, session, { verify }));
  assert.equal(cached, null);
  tokens.access_token = await sign();
  await assert.rejects(persistTokens(tokens, null, config, { save: async () => { throw new Error('Vault unavailable'); } }, { verify }));
  await assert.rejects(persistTokens({ id_token: tokens.access_token }, null, config, session, { verify }));
});

test('PKCE, state and nonce are fresh, and no confidential-client secret is used', async () => {
  const server = new oauth.Configuration({ issuer: config.issuer, authorization_endpoint: config.issuer + '/v1/authorize' },
    config.clientId, { token_endpoint_auth_method: 'none' }, oauth.None());
  const first = await createLoginRequest(config, server);
  const second = await createLoginRequest(config, server);
  assert.notEqual(first.verifier, second.verifier);
  assert.notEqual(first.state, second.state);
  assert.notEqual(first.nonce, second.nonce);
  assert.equal(first.url.searchParams.get('code_challenge_method'), 'S256');
  assert.equal(first.url.searchParams.get('code_challenge'), createHash('sha256').update(first.verifier).digest('base64url'));
  assert.equal(first.url.searchParams.get('redirect_uri'), config.redirectUri);
  assert.equal(first.url.searchParams.get('scope'), 'openid offline_access cli.invoke');
  assert.ok(!first.url.href.includes(first.verifier));
  assert.equal(first.url.searchParams.has('prompt'), false);
  const enrollment = await createLoginRequest(config, server, { enroll: true });
  assert.equal(enrollment.url.searchParams.get('prompt'), 'login');
  assert.equal(enrollment.url.searchParams.get('scope'), 'openid offline_access cli.invoke');
});

test('explicit enrollment derives the verified UID, preserves trust, and isolates the renewable user cache', async t => {
  for (const subject of ['', config.subject]) {
    await t.test(subject ? 'rebind a copied pin' : 'enroll an empty pin', async () => {
      const directory = await mkdtemp(join(tmpdir(), 'byok-okta-enroll-'));
      const path = join(directory, "user's client.json");
      const original = { ...config, subject };
      const contents = '\uFEFF' + JSON.stringify(original, null, 2).replace(/\n/g, '\r\n') + '\r\n';
      let secret = null;
      const entry = { getPassword: () => secret, setPassword: value => { secret = value; }, deleteCredential: () => { secret = null; } };
      const options = { directory: join(directory, 'cache'), entry };
      try {
        await writeFile(path, contents);
        const accessToken = await sign({ sub: 'enrolled-user', uid: 'enrolled-user' });
        const tokens = { access_token: accessToken, refresh_token: 'enrolled-refresh', token_type: 'Bearer',
          claims: () => ({ sub: 'enrolled-user' }) };
        const enrolled = await enrollUser(path, contents, tokens, { verify }, options);
        assert.deepEqual(enrolled, { ...original, subject: 'enrolled-user' });
        assert.notEqual(configKey(enrolled), configKey(config));
        const written = await readFile(path, 'utf8');
        assert.deepEqual(JSON.parse(written), { ...original, subject: 'enrolled-user' });
        assert.equal(written.includes('\uFEFF'), false);
        assert.equal(written.replace(/\r\n/g, '').includes('\n'), false);
        assert.ok(!written.includes(accessToken) && !written.includes(tokens.refresh_token));
        const ciphertext = await readFile(join(options.directory, configKey(enrolled), 'session.enc'), 'utf8');
        assert.ok(!ciphertext.includes(accessToken) && !ciphertext.includes(tokens.refresh_token));
        assert.equal(await withStoredSession(enrolled, session => acquireToken(enrolled, session, {
          verify, refresh: () => assert.fail('Enrollment must leave a usable cached grant'),
        }), options), accessToken);
        assert.throws(() => validateAccessClaims(claims({ sub: 'other-user', uid: 'other-user' }), { alg: 'RS256' }, enrolled), /--enroll/);
        assert.deepEqual((await readdir(directory)).sort(), ['cache', "user's client.json"]);
        await assert.rejects(readFile(join(options.directory, configKey(config), 'session.enc')), { code: 'ENOENT' });
      } finally { await rm(directory, { recursive: true, force: true }); }
    });
  }
});

test('enrollment rejects wrong trust, claims, ID-token identity and nonrenewable grants without changing the pin', async () => {
  const directory = await mkdtemp(join(tmpdir(), 'byok-okta-enroll-reject-'));
  const path = join(directory, 'client.json');
  const contents = JSON.stringify(config);
  let writes = 0;
  const options = { directory: join(directory, 'cache'),
    entry: { getPassword: () => null, setPassword: () => { writes++; }, deleteCredential: () => assert.fail('Must not clear a grant') } };
  try {
    await writeFile(path, contents);
    for (const changes of [
      { iss: 'https://other.example.test/oauth2/fixture' }, { aud: 'other-audience' }, { cid: 'other-client' },
      { uid: undefined }, { uid: 'mutable@example.test', sub: 'mutable@example.test' },
      { sub: 'different-user' }, { scp: ['other'] }, { scp: ['cli.invoke', 'cli.invoke'] },
      { exp: now() - 30 }, { exp: now() + 20 },
    ]) {
      const tokens = { access_token: await sign({ sub: 'enrolled-user', uid: 'enrolled-user', ...changes }),
        refresh_token: 'private-refresh-fixture', token_type: 'Bearer', claims: () => ({ sub: 'enrolled-user' }) };
      await assert.rejects(enrollUser(path, contents, tokens, { verify }, options));
      assert.equal(await readFile(path, 'utf8'), contents);
      assert.equal(writes, 0);
    }
    const valid = { access_token: await sign({ sub: 'enrolled-user', uid: 'enrolled-user' }),
      refresh_token: 'private-refresh-fixture', token_type: 'Bearer', claims: () => ({ sub: 'enrolled-user' }) };
    for (const changes of [
      { claims: undefined }, { claims: () => undefined }, { claims: () => ({ sub: 'different-id-user' }) },
      { refresh_token: undefined }, { refresh_token: 'invalid refresh' }, { token_type: 'mac' }, { access_token: 'not-a-jwt' },
    ]) {
      await assert.rejects(enrollUser(path, contents, { ...valid, ...changes }, { verify }, options));
      assert.equal(await readFile(path, 'utf8'), contents);
      assert.equal(writes, 0);
    }
    const other = await generateKeyPair('RS256');
    const forged = await new SignJWT(claims({ sub: 'enrolled-user', uid: 'enrolled-user' }))
      .setProtectedHeader({ alg: 'RS256' }).sign(other.privateKey);
    await assert.rejects(enrollUser(path, contents, { ...valid, access_token: forged }, { verify }, options));
    assert.equal(await readFile(path, 'utf8'), contents);
    assert.equal(writes, 0);
    assert.ok(!(await readdir(directory)).some(name => name.startsWith('.byok-enroll-') || name.endsWith('.lock')));
  } finally { await rm(directory, { recursive: true, force: true }); }
});

test('enrollment rejects concurrent config edits and vault failures without overwriting local settings', async () => {
  const directory = await mkdtemp(join(tmpdir(), 'byok-okta-enroll-failure-'));
  const path = join(directory, 'client.json');
  const contents = JSON.stringify(config);
  const tokens = { access_token: await sign({ sub: 'enrolled-user', uid: 'enrolled-user' }),
    refresh_token: 'private-refresh-fixture', token_type: 'Bearer', claims: () => ({ sub: 'enrolled-user' }) };
  const options = { directory: join(directory, 'cache'),
    entry: { getPassword: () => null, setPassword: () => { throw new Error('private-provider-response'); } } };
  try {
    const edited = JSON.stringify({ ...config, audience: 'api://manually-edited' });
    await writeFile(path, edited);
    await assert.rejects(enrollUser(path, contents, tokens, { verify }, options), /settings changed/);
    assert.equal(await readFile(path, 'utf8'), edited);
    await writeFile(path, contents);
    const release = await lockfile.lock(path);
    try {
      await assert.rejects(enrollUser(path, contents, tokens, { verify }, options), /Cannot lock/);
    } finally { await release(); }
    let failure;
    try { await enrollUser(path, contents, tokens, { verify }, options); } catch (error) { failure = error; }
    assert.match(credentialFailureMessage(failure), /OS keystore and file permissions/);
    assert.ok(!credentialFailureMessage(failure).includes('private-provider-response'));
    assert.equal(await readFile(path, 'utf8'), contents);
    assert.ok(!(await readdir(directory)).some(name => name.startsWith('.byok-enroll-') || name.endsWith('.lock')));
    assert.ok(!credentialFailureMessage(new Error('private-token-and-authorization-code')).includes('private-token'));
  } finally { await rm(directory, { recursive: true, force: true }); }
});

test('ordinary helper operations never auto-enroll or emit a token for an empty user pin', async () => {
  const directory = await mkdtemp(join(tmpdir(), 'byok-okta-enroll-cli-'));
  const path = join(directory, 'client.json');
  const helper = fileURLToPath(new URL('./token.mjs', import.meta.url));
  try {
    const contents = JSON.stringify({ ...config, subject: '' });
    await writeFile(path, contents);
    const required = spawnSync(process.execPath, [helper, '--config', path, '--enrollment-status'], { encoding: 'utf8' });
    assert.equal(required.status, 0);
    assert.equal(required.stdout, 'required\n');
    assert.equal(required.stderr, '');
    assert.equal(await readFile(path, 'utf8'), contents);
    for (const operation of [[], ['--login'], ['--validate-config'], ['--logout']]) {
      const result = spawnSync(process.execPath, [helper, '--config', path, ...operation], { encoding: 'utf8' });
      assert.equal(result.status, 1);
      assert.equal(result.stdout, '');
      assert.match(result.stderr, /--enroll/);
      assert.equal(await readFile(path, 'utf8'), contents);
    }
    const invalid = spawnSync(process.execPath, [helper, '--config', path, '--enroll', '--login'], { encoding: 'utf8' });
    assert.equal(invalid.status, 1);
    assert.equal(invalid.stdout, '');
    await writeFile(path, '\uFEFF' + JSON.stringify(config));
    const valid = spawnSync(process.execPath, [helper, '--config', path, '--validate-config'], { encoding: 'utf8' });
    assert.equal(valid.status, 0);
    assert.equal(valid.stdout, 'Okta client configuration is valid.\n');
    assert.equal(valid.stderr, '');
    const enrolled = spawnSync(process.execPath, [helper, '--config', path, '--enrollment-status'], { encoding: 'utf8' });
    assert.equal(enrolled.status, 0);
    assert.equal(enrolled.stdout, 'enrolled\n');
    assert.equal(enrolled.stderr, '');
    assert.ok(!enrolled.stdout.includes(config.subject));
    const invalidContents = JSON.stringify({ ...config, issuer: 'http://identity.example.test/oauth2/fixture', subject: '' });
    await writeFile(path, invalidContents);
    const invalidStatus = spawnSync(process.execPath, [helper, '--config', path, '--enrollment-status'], { encoding: 'utf8' });
    assert.equal(invalidStatus.status, 1);
    assert.equal(invalidStatus.stdout, '');
    assert.equal(await readFile(path, 'utf8'), invalidContents);
  } finally { await rm(directory, { recursive: true, force: true }); }
});

test('helper CLI executes through direct and linked paths instead of silently returning an empty credential', async t => {
  const directory = await mkdtemp(join(tmpdir(), 'byok-okta-linked-cli-'));
  const path = join(directory, 'client.json');
  const helper = fileURLToPath(new URL('./token.mjs', import.meta.url));
  const linkedDirectory = join(directory, "user's linked helper");
  const contents = JSON.stringify({ ...config, subject: '' });
  try {
    await writeFile(path, contents);
    await symlink(dirname(helper), linkedDirectory, process.platform === 'win32' ? 'junction' : 'dir');
    const invocations = [
      { name: 'direct', helper, options: [] },
      { name: 'linked directory', helper: join(linkedDirectory, 'token.mjs'), options: [] },
      { name: 'preserved linked directory', helper: join(linkedDirectory, 'token.mjs'), options: ['--preserve-symlinks-main'] },
    ];
    if (process.platform !== 'win32') {
      const linkedFile = join(directory, "user's linked token.mjs");
      await symlink(helper, linkedFile);
      invocations.push({ name: 'linked file', helper: linkedFile, options: [] });
    }
    for (const invocation of invocations) {
      await t.test(invocation.name, async () => {
        const args = [...invocation.options, invocation.helper, '--config', path];
        const credential = spawnSync(process.execPath, args, { encoding: 'utf8', timeout: 15000 });
        assert.equal(credential.error, undefined);
        assert.equal(credential.status, 1);
        assert.equal(credential.stdout, '');
        assert.match(credential.stderr, /--enroll/);
        const status = spawnSync(process.execPath, [...args, '--enrollment-status'], { encoding: 'utf8', timeout: 15000 });
        assert.equal(status.error, undefined);
        assert.equal(status.status, 0);
        assert.equal(status.stdout, 'required\n');
        assert.equal(status.stderr, '');
        assert.equal(await readFile(path, 'utf8'), contents);
      });
    }
  } finally { await rm(directory, { recursive: true, force: true }); }
});

test('importing the helper never runs CLI operations for eval or non-file arguments', async () => {
  const directory = await mkdtemp(join(tmpdir(), 'byok-okta-import-'));
  const path = join(directory, 'argument.txt');
  const helper = new URL('./token.mjs', import.meta.url).href;
  try {
    await writeFile(path, 'fixture');
    for (const args of [[], ['missing-main.mjs'], ['-'], [path], [join(path, 'child')]]) {
      const result = spawnSync(process.execPath, ['--input-type=module', '--eval', `await import(${JSON.stringify(helper)});`, ...args],
        { cwd: directory, encoding: 'utf8', timeout: 15000 });
      assert.equal(result.error, undefined);
      assert.equal(result.status, 0);
      assert.equal(result.stdout, '');
      assert.equal(result.stderr, '');
    }
  } finally { await rm(directory, { recursive: true, force: true }); }
});

test('loopback callback rejects wrong hosts, state, duplicate results and invalid request targets', () => {
  const valid = { method: 'GET', headers: { host: '127.0.0.1:8765' }, url: '/callback?state=fixture-state&code=fixture-code' };
  assert.equal(validateCallbackRequest(valid, config, 'fixture-state').searchParams.get('code'), 'fixture-code');
  assert.equal(validateCallbackRequest({ ...valid, url: '/callback?state=fixture-state&error=access_denied' }, config, 'fixture-state')
    .searchParams.get('error'), 'access_denied');
  for (const changed of [{ method: 'POST' }, { headers: { host: 'localhost:8765' } }, { headers: { host: 'attacker.example.test:8765' } },
    { url: 'https://attacker.example.test/callback?state=fixture-state&code=fixture-code' },
    { url: '//attacker.example.test/callback?state=fixture-state&code=fixture-code' },
    { url: '/other?state=fixture-state&code=fixture-code' }, { url: '/callback?state=wrong&code=fixture-code' },
    { url: '/callback?code=fixture-code' }, { url: '/callback?state=fixture-state&state=fixture-state&code=fixture-code' },
    { url: '/callback?state=fixture-state&code=one&code=two' }, { url: '/callback?state=fixture-state&code=one&error=access_denied' },
    { url: '/callback?state=fixture-state&code=' }, { url: '/callback?state=fixture-state&code=fixture-code#fragment' },
    { url: '/callback?state=fixture-state&code=' + 'a'.repeat(8192) }]) {
    assert.equal(validateCallbackRequest({ ...valid, ...changed }, config, 'fixture-state'), null);
  }
});

test('cache is encrypted, bound to the trust configuration and serialized during refresh', async () => {
  const directory = await mkdtemp(join(tmpdir(), 'byok-okta-test-'));
  let secret = null;
  const entry = { getPassword: () => secret, setPassword: value => { secret = value; }, deleteCredential: () => { secret = null; } };
  const options = { directory, entry };
  try {
    const initial = { refreshToken: 'fixture-secret-refresh', accessToken: await sign({ exp: now() - 1 }) };
    await withStoredSession(config, session => session.save(initial), options);
    const cachePath = join(directory, configKey(config), 'session.enc');
    const ciphertext = await readFile(cachePath, 'utf8');
    assert.ok(!ciphertext.includes(initial.refreshToken) && !ciphertext.includes(initial.accessToken) && !ciphertext.includes(secret));
    assert.deepEqual(await withStoredSession(config, session => session.load(), options), initial);
    let calls = 0;
    const token = await sign({ jti: 'concurrent-renewal' });
    const authorization = { verify, refresh: async () => { calls++; return { access_token: token, refresh_token: 'fixture-rotated', token_type: 'Bearer' }; } };
    const results = await Promise.all([1, 2, 3].map(() => withStoredSession(config, session => acquireToken(config, session, authorization), options)));
    assert.deepEqual(results, [token, token, token]);
    assert.equal(calls, 1);
    const otherConfig = { ...config, subject: 'other-user' };
    await withStoredSession(otherConfig, session => session.save({ accessToken: 'fixture', refreshToken: 'fixture' }), options);
    await writeFile(join(directory, configKey(otherConfig), 'session.enc'), ciphertext);
    await assert.rejects(withStoredSession(otherConfig, session => session.load(), options));
    const changed = JSON.parse(await readFile(cachePath, 'utf8'));
    changed.tag = Buffer.alloc(16).toString('base64');
    await writeFile(cachePath, JSON.stringify(changed));
    await assert.rejects(withStoredSession(config, session => session.load(), options));
    await withStoredSession(config, session => session.clear(), options);
    assert.equal(secret, null);
    await assert.rejects(readFile(cachePath));
  } finally { await rm(directory, { recursive: true, force: true }); }
});

test('OS keystore entry round-trip and exact cleanup', { skip: process.env.BYOK_TEST_OS_KEYRING !== '1' }, async () => {
  const { Entry } = await import('@napi-rs/keyring');
  const entry = new Entry('copilot-byok-okta-test', randomUUID(), { linux: { store: 'secret-service' } });
  assert.equal(entry.getPassword(), null, 'Only a new, uniquely owned test entry may be changed');
  try {
    entry.setPassword('synthetic-keystore-fixture');
    assert.equal(entry.getPassword(), 'synthetic-keystore-fixture');
  } finally {
    entry.deleteCredential();
    assert.equal(entry.getPassword(), null, 'The exact temporary test credential must be absent');
  }
});
