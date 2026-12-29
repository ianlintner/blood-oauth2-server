// Black-box startup acceptance for the seed stage. Test code only.
// Program input and output are never printed: only case names and failed check codes.
//
// The only seed value that may start the server is the literal /fixtures/seed.yaml.
// Run each phase in its own isolated non-root invocation:
//   node test/startup.mjs canonical   original mounted read-only at that path
//   node test/startup.mjs synthetic   empty disposable tmpfs at /fixtures, no original
import { spawnSync } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import {
  accessSync, chmodSync, constants, lstatSync, mkdirSync, mkdtempSync,
  readdirSync, readFileSync, rmSync, statfsSync, symlinkSync, writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';

const SERVER = '/scratch/server';
const FIXTURES = '/fixtures';
const SEED = '/fixtures/seed.yaml';
const CANONICAL_SHA256 = '956308b768e0f507c37e9906dbcebd5e6a65039cfed39ae3a6da153d821dc991';
const TMPFS_MAGIC = 0x01021994;

const ACCEPTED = 'seed accepted; no service started\n';
const BAD_CONFIG = 'startup refused: invalid configuration\n';
const BAD_SEED = 'startup refused: unusable seed\n';
const skipped = (count) => `warning: skipped unsupported client registrations: ${count}`;
const disabled = (names) => `warning: disabled optional sections: ${names}`;
const unknown = (names) => `warning: ignored unknown top-level sections: ${names}`;
const ok = (...warnings) => ({ accepted: true, warnings });
const no = (stderr) => ({ accepted: false, stderr });

const ISSUER = 'http://localhost:8080';
const REDIRECT = 'https://client.example/callback';
const OWNER = 'alice';
const FAKE = `test-only-${randomBytes(8).toString('hex')}`;

const client = (id = 'client-public') => ({
  client_id: id,
  public: true,
  token_endpoint_auth_method: 'none',
  redirect_uris: [REDIRECT],
  grant_types: ['authorization_code'],
});
const user = (name = OWNER, consent = ['client-public']) => ({
  username: name,
  password: FAKE,
  auto_approve_clients: consent,
});

// JSON output is valid YAML 1.2.
const doc = (change = () => {}) => {
  const seed = { issuer: ISSUER, clients: [client()], users: [user()] };
  change(seed);
  return `${JSON.stringify(seed, null, 2)}\n`;
};

const BLOCK = `issuer: ${ISSUER}
clients:
  - client_id: client-public
    public: true
    token_endpoint_auth_method: none
    redirect_uris:
      - ${REDIRECT}
    grant_types:
      - authorization_code
users:
  - username: ${OWNER}
    password: ${FAKE}
    auto_approve_clients:
      - client-public
`;

const environment = (path = SEED) => ({
  OAUTH2_CONFORMANCE_MODE: '1',
  OAUTH2_CONFORMANCE_SEED: path,
});

// Process configuration and literal path checks against the read-only original.
function canonicalCases(work) {
  const cases = [];
  const add = (name, env, expected, { args = [], cwd = work } = {}) =>
    cases.push({ name, env, expected, args, cwd });

  add('canonical accepted', environment(),
    ok(skipped(11), disabled('mtls, protected_resources')));

  // Each case changes one thing from the valid launch above.
  for (const [label, value] of [
    ['absent', undefined], ['empty', ''], ['zero', '0'], ['word', 'true'],
    ['padded', '1 '], ['leading zero', '01'],
  ]) {
    const env = environment();
    if (value === undefined) delete env.OAUTH2_CONFORMANCE_MODE;
    else env.OAUTH2_CONFORMANCE_MODE = value;
    add(`mode ${label}`, env, no(BAD_CONFIG));
  }
  add('seed variable absent', { OAUTH2_CONFORMANCE_MODE: '1' }, no(BAD_CONFIG));
  add('seed variable empty', environment(''), no(BAD_CONFIG));
  for (const name of [
    'APP_ENV', 'ENV', 'DATABASE_URL', 'SECRETS_FILE', 'ISSUER', 'HOST', 'BIND_ADDR', 'PORT',
  ]) {
    for (const [label, value] of [['empty', ''], ['set', 'test-only']]) {
      add(`forbidden ${name} ${label}`,
        { ...environment(), [name]: value }, no(BAD_CONFIG));
    }
  }
  for (const [label, args] of [
    ['word', ['serve']], ['empty', ['']], ['option', ['--help']],
  ]) {
    add(`argument ${label}`, environment(), no(BAD_CONFIG), { args });
  }

  // Any other value is refused, even when it leads to the very same valid content.
  const copy = join(work, 'copy.yaml');
  place(copy, readFileSync(SEED));
  const link = join(work, 'link.yaml');
  symlinkSync(SEED, link);
  for (const [label, path, cwd] of [
    ['copy of the original', copy],
    ['symlink to the original', link],
    ['doubled slash', '/fixtures//seed.yaml'],
    ['leading doubled slash', '//fixtures/seed.yaml'],
    ['dot segment', '/fixtures/./seed.yaml'],
    ['parent segment', '/fixtures/../fixtures/seed.yaml'],
    ['relative name', 'seed.yaml', FIXTURES],
    ['relative dot', './seed.yaml', FIXTURES],
    ['trailing slash', `${SEED}/`],
    ['leading space', ` ${SEED}`],
    ['trailing space', `${SEED} `],
    ['trailing newline', `${SEED}\n`],
  ]) {
    add(`seed value ${label}`, environment(path), no(BAD_CONFIG), { cwd });
  }

  return cases;
}

// Disposable inputs. Each case prepares an empty /fixtures immediately before launch.
function syntheticCases(work) {
  const cases = [];
  const add = (name, prepare, expected, path = SEED) => cases.push({
    name, prepare, expected, env: environment(path), args: [], cwd: work,
  });
  const accept = (name, content, ...warnings) =>
    add(name, () => place(SEED, content), ok(...warnings));
  const refuse = (name, content) => add(name, () => place(SEED, content), no(BAD_SEED));

  // A valid alternate file that exists never replaces the literal path.
  const alternate = (label, path, { fixture = true } = {}) => add(`seed value ${label}`, () => {
    if (fixture) place(SEED, BLOCK);
    mkdirSync(dirname(path), { recursive: true });
    place(path, BLOCK);
  }, no(BAD_CONFIG), path);
  alternate('alternate beside the fixture', join(FIXTURES, 'alternate.yaml'));
  alternate('alternate elsewhere', join(work, 'alternate.yaml'));
  alternate('alternate while the fixture is absent', join(work, 'only.yaml'),
    { fixture: false });
  alternate('sibling extension', join(FIXTURES, 'seed.yml'));
  alternate('suffixed name', `${SEED}.bak`);
  alternate('other letter case', join(FIXTURES, 'Seed.yaml'));
  alternate('ending in the literal path', join(work, 'nested', 'fixtures', 'seed.yaml'));

  // Seed file access at the literal path.
  add('seed file missing', () => {}, no(BAD_SEED));
  add('seed path is a directory', () => mkdirSync(SEED), no(BAD_SEED));
  add('seed file unreadable', () => {
    place(SEED, BLOCK);
    chmodSync(SEED, 0o000);
    precondition(throws(() => readFileSync(SEED)), 'unreadable-file-is-unreadable');
  }, no(BAD_SEED));

  // Positive controls for the disposable inputs used below.
  accept('block baseline', BLOCK);
  accept('flow baseline', doc());
  accept('version one', doc((s) => { s.seed_version = 1; }));
  accept('typed optional owner fields', doc((s) => {
    Object.assign(s.users[0], {
      email: 'owner@example.invalid', acr_levels: ['urn:test:acr'], scopes: [],
    });
  }));

  // Malformed documents.
  refuse('empty file', '');
  refuse('comment only', '# nothing\n');
  refuse('sequence root', '- one\n');
  refuse('scalar root', 'one\n');
  refuse('unterminated quote', `${BLOCK}extra_a: "open\n`);
  refuse('unterminated sequence', `${BLOCK}extra_a: [1, 2\n`);
  refuse('second document', `${BLOCK}---\n${BLOCK}`);
  refuse('invalid utf-8', Buffer.concat([
    Buffer.from(`${BLOCK}extra_a: "`), Buffer.from([0xff, 0xfe]), Buffer.from('"\n'),
  ]));

  // Duplicate keys, anywhere in the document.
  refuse('duplicate issuer', `${BLOCK}issuer: ${ISSUER}\n`);
  refuse('duplicate quoted issuer', `${BLOCK}"issuer": ${ISSUER}\n`);
  refuse('duplicate version', `seed_version: 1\nseed_version: 1\n${BLOCK}`);
  refuse('duplicate client field',
    BLOCK.replace('    public: true\n', '    public: true\n    public: true\n'));
  refuse('duplicate owner field',
    BLOCK.replace(`    password: ${FAKE}\n`,
      `    password: ${FAKE}\n    password: ${FAKE}\n`));
  refuse('duplicate unknown section', `${BLOCK}extra_a: 1\nextra_a: 2\n`);
  refuse('duplicate inside unknown section', `${BLOCK}extra_a:\n  k: 1\n  k: 2\n`);

  // Aliases.
  refuse('alias in recognised section', BLOCK
    .replace('client_id: client-public', 'client_id: &sel client-public')
    .replace('      - client-public\n', '      - *sel\n'));
  refuse('alias in unknown section', `${BLOCK}extra_a: &v 1\nextra_b: *v\n`);
  refuse('merge alias', `${BLOCK}extra_a: &m\n  k: 1\nextra_b:\n  <<: *m\n`);
  refuse('recursive alias', `${BLOCK}extra_a: &r [*r]\n`);
  refuse('undefined alias', `${BLOCK}extra_a: *missing\n`);

  // Version and issuer.
  for (const [label, value] of [['two', 2], ['zero', 0], ['string', '1'], ['null', null]]) {
    refuse(`version ${label}`, doc((s) => { s.seed_version = value; }));
  }
  refuse('issuer absent', doc((s) => { delete s.issuer; }));
  for (const [label, value] of [
    ['https', 'https://localhost:8080'], ['bind address', 'http://127.0.0.1:8080'],
    ['trailing slash', `${ISSUER}/`], ['other port', 'http://localhost:8081'],
    ['number', 8080],
  ]) {
    refuse(`issuer ${label}`, doc((s) => { s.issuer = value; }));
  }
  refuse('signing keys requested',
    doc((s) => { s.signingKeys = [{ kid: 'test-only', alg: 'RS256' }]; }));
  refuse('signing keys wrong type', doc((s) => { s.signingKeys = 'test-only'; }));

  // Unsupported registrations: never usable as the selected client; skipped whole otherwise.
  const unsupported = {
    'public flag absent': (c) => { delete c.public; },
    'public false': (c) => { c.public = false; },
    'auth method absent': (c) => { delete c.token_endpoint_auth_method; },
    'grant list absent': (c) => { delete c.grant_types; },
    'grant list empty': (c) => { c.grant_types = []; },
    'refresh grant': (c) => { c.grant_types.push('refresh_token'); },
    'other grant': (c) => { c.grant_types = ['client_credentials']; },
    confidential: (c) => {
      c.public = false;
      c.token_endpoint_auth_method = 'client_secret_basic';
      c.client_secret = FAKE;
    },
    'private key jwt': (c) => {
      c.public = false;
      c.token_endpoint_auth_method = 'private_key_jwt';
      c.jwks = { keys: [{ kty: 'EC' }] };
    },
    'tls client auth': (c) => {
      c.public = false;
      c.token_endpoint_auth_method = 'tls_client_auth';
      c.tls_client_auth_subject_dn = 'CN=test-only';
    },
    'loopback redirect': (c) => { c.redirect_uris = ['http://127.0.0.1:9000/cb']; },
    'localhost redirect': (c) => { c.redirect_uris = ['http://localhost:9000/cb']; },
    'native redirect': (c) => { c.redirect_uris = ['com.example.app:/cb']; },
    'two redirects': (c) => { c.redirect_uris.push('https://client.example/second'); },
    scopes: (c) => { c.scopes = ['read']; },
    'logout redirect': (c) => {
      c.post_logout_redirect_uris = ['https://client.example/bye'];
    },
    'certificate bound tokens': (c) => {
      c.tls_client_certificate_bound_access_tokens = true;
    },
    'unsupported field': (c) => { c.extra_feature = true; },
  };
  for (const [label, change] of Object.entries(unsupported)) {
    refuse(`selected client ${label}`, doc((s) => { change(s.clients[0]); }));
    accept(`extra client ${label}`, doc((s) => {
      const extra = client('client-extra');
      change(extra);
      s.clients.push(extra);
    }), skipped(1));
  }
  refuse('selected client fragment redirect',
    doc((s) => { s.clients[0].redirect_uris = [`${REDIRECT}#part`]; }));
  accept('two extra clients skipped', doc((s) => {
    s.clients.push(
      { ...client('client-extra-a'), scopes: ['read'] },
      { ...client('client-extra-b'), grant_types: ['client_credentials'] },
    );
  }), skipped(2));

  // The selected client must hold the exact required callback, not merely a usable one.
  // Control: another HTTPS callback is itself a supported registration.
  accept('extra client with another https callback', doc((s) => {
    s.clients.push({
      ...client('client-extra'), redirect_uris: ['https://client.example/other'],
    });
  }));
  for (const [label, uri] of [
    ['other path', 'https://client.example/other'],
    ['other host', 'https://other.example/callback'],
    ['added slash', `${REDIRECT}/`],
    ['added query', `${REDIRECT}?extra=1`],
    ['explicit default port', 'https://client.example:443/callback'],
    ['other path case', 'https://client.example/Callback'],
  ]) {
    refuse(`selected callback replaced, ${label}`,
      doc((s) => { s.clients[0].redirect_uris = [uri]; }));
  }
  refuse('required callback only on another client', doc((s) => {
    s.clients[0].redirect_uris = ['https://client.example/other'];
    s.clients.push(client('client-extra'));
  }));

  // Consent is bound to the loaded selected client and the selected seed owner.
  accept('consent also names skipped and absent clients', doc((s) => {
    s.clients.push({ ...client('client-extra'), scopes: ['read'] });
    s.users[0].auto_approve_clients = ['client-extra', 'client-public', 'client-absent'];
  }), skipped(1));
  accept('selected owner listed second', doc((s) => {
    s.users = [user('bob', []), user()];
  }));
  refuse('consent only from other owner', doc((s) => {
    s.users = [user(OWNER, []), user('bob')];
  }));
  refuse('consent only from other owner listed first', doc((s) => {
    s.users = [user('bob'), user(OWNER, [])];
  }));
  refuse('selected owner absent while other owner consents', doc((s) => {
    s.users = [user('bob')];
  }));
  refuse('selected owner consents to another client only', doc((s) => {
    s.clients.push(client('client-other'));
    s.users = [user(OWNER, ['client-other']), user('bob')];
  }));
  refuse('consent only for skipped client', doc((s) => {
    s.clients.push({ ...client('client-extra'), scopes: ['read'] });
    s.users[0].auto_approve_clients = ['client-extra'];
  }));
  refuse('consent list absent', doc((s) => { delete s.users[0].auto_approve_clients; }));
  refuse('consent list empty', doc((s) => { s.users[0].auto_approve_clients = []; }));
  refuse('consent only for other loaded client', doc((s) => {
    s.clients.push(client('client-other'));
    s.users[0].auto_approve_clients = ['client-other'];
  }));
  refuse('selected client absent', doc((s) => {
    s.clients = [client('client-other')];
    s.users[0].auto_approve_clients = ['client-other'];
  }));

  // Invalid recognised records abort, even beside a usable client and owner.
  refuse('clients absent', doc((s) => { delete s.clients; }));
  refuse('clients empty', doc((s) => { s.clients = []; }));
  refuse('clients not a list', doc((s) => { s.clients = {}; }));
  refuse('client not a mapping', doc((s) => { s.clients.push('test-only'); }));
  const badClients = {
    'id absent': (c) => { delete c.client_id; },
    'id empty': (c) => { c.client_id = ''; },
    'id number': (c) => { c.client_id = 7; },
    'redirects absent': (c) => { delete c.redirect_uris; },
    'redirects empty': (c) => { c.redirect_uris = []; },
    'redirects string': (c) => { c.redirect_uris = REDIRECT; },
    'redirect number': (c) => { c.redirect_uris = [7]; },
    'public string': (c) => { c.public = 'true'; },
    'grants string': (c) => { c.grant_types = 'authorization_code'; },
    'public with secret': (c) => { c.client_secret = FAKE; },
    'secret method without secret': (c) => {
      c.public = false;
      c.token_endpoint_auth_method = 'client_secret_post';
    },
    'redirect empty': (c) => { c.redirect_uris = ['']; },
    'grant number': (c) => { c.grant_types = [7]; },
    'unknown auth method': (c) => {
      c.public = false;
      c.token_endpoint_auth_method = 'test-only';
    },
    'jwt method without jwks': (c) => {
      c.public = false;
      c.token_endpoint_auth_method = 'private_key_jwt';
    },
    'tls method without subject': (c) => {
      c.public = false;
      c.token_endpoint_auth_method = 'tls_client_auth';
    },
    'public with another method': (c) => {
      c.token_endpoint_auth_method = 'private_key_jwt';
      c.jwks = { keys: [{ kty: 'EC' }] };
    },
    'empty subject': (c) => { c.tls_client_auth_subject_dn = ''; },
    'unsupported signing algorithm': (c) => {
      c.id_token_signed_response_alg = 'HS256';
    },
    'boolean feature string': (c) => {
      c.backchannel_logout_session_required = 'true';
    },
    'logout list string': (c) => { c.post_logout_redirect_uris = REDIRECT; },
    'logout fragment': (c) => { c.post_logout_redirect_uris = [`${REDIRECT}#part`]; },
    'scope empty': (c) => { c.scopes = ['']; },
  };
  for (const [label, change] of Object.entries(badClients)) {
    refuse(`invalid client ${label}`, doc((s) => {
      const extra = client('client-extra');
      change(extra);
      s.clients.push(extra);
    }));
  }
  refuse('duplicate client identity', doc((s) => { s.clients.push(client()); }));
  refuse('duplicate identity with skipped client', doc((s) => {
    s.clients.push({ ...client(), scopes: ['read'] });
  }));

  refuse('users absent', doc((s) => { delete s.users; }));
  refuse('users empty', doc((s) => { s.users = []; }));
  refuse('users not a list', doc((s) => { s.users = {}; }));
  refuse('user not a mapping', doc((s) => { s.users.push('test-only'); }));
  const badUsers = {
    'name absent': (u) => { delete u.username; },
    'name empty': (u) => { u.username = ''; },
    'name number': (u) => { u.username = 7; },
    'password absent': (u) => { delete u.password; },
    'password empty': (u) => { u.password = ''; },
    'password number': (u) => { u.password = 7; },
    'email number': (u) => { u.email = 7; },
    'acr string': (u) => { u.acr_levels = 'test-only'; },
    'acr number item': (u) => { u.acr_levels = [7]; },
    'consent string': (u) => { u.auto_approve_clients = 'client-public'; },
    'consent number item': (u) => { u.auto_approve_clients = [7]; },
    'scopes string': (u) => { u.scopes = 'read'; },
    'unknown field': (u) => { u.extra_field = true; },
    'email too short': (u) => { u.email = 'ab'; },
    'scope number item': (u) => { u.scopes = [7]; },
    'acr empty item': (u) => { u.acr_levels = ['']; },
  };
  for (const [label, change] of Object.entries(badUsers)) {
    refuse(`invalid user ${label}`, doc((s) => {
      const extra = user('bob', []);
      change(extra);
      s.users.push(extra);
    }));
  }
  refuse('duplicate owner identity', doc((s) => { s.users.push(user()); }));

  // Disabled optional capabilities and unknown sections: names only.
  const mtls = {
    client_ca: '-----BEGIN CERTIFICATE-----\ntest-only\n-----END CERTIFICATE-----\n',
  };
  const resources = [{
    resource: 'https://api.example/test', scopes: [], allowed_clients: ['client-public'],
  }];
  accept('mtls not enabled', doc((s) => { s.mtls = mtls; }), disabled('mtls'));
  accept('resources not enabled',
    doc((s) => { s.protected_resources = resources; }), disabled('protected_resources'));
  accept('one unknown section',
    doc((s) => { s.telemetry_extra = { note: FAKE }; }), unknown('telemetry_extra'));
  const first = `x_${randomBytes(4).toString('hex')}`;
  const second = `y_${randomBytes(4).toString('hex')}`;
  accept('two generated unknown sections', doc((s) => {
    s[second] = [FAKE];
    s[first] = FAKE;
  }), unknown(`${second}, ${first}`));
  accept('all warning kinds', doc((s) => {
    s.clients.push({ ...client('client-extra'), scopes: ['read'] });
    s.mtls = mtls;
    s.protected_resources = resources;
    s[first] = FAKE;
  }), skipped(1), disabled('mtls, protected_resources'), unknown(first));

  // Public-only jwks. Private or symmetric material aborts on any registration.
  const jwtClient = (keys) => ({
    ...client('client-extra'),
    public: false,
    token_endpoint_auth_method: 'private_key_jwt',
    jwks: { keys },
  });
  const withExtra = (extra) => doc((s) => { s.clients.push(extra); });
  for (const member of ['priv', 'd', 'p', 'q', 'dp', 'dq', 'qi', 'oth', 'k']) {
    const bad = { kty: 'RSA', [member]: FAKE };
    refuse(`jwk member ${member} on confidential registration`,
      withExtra(jwtClient([bad])));
    refuse(`jwk member ${member} on public registration`,
      withExtra({ ...client('client-extra'), jwks: { keys: [bad] } }));
    refuse(`jwk member ${member} in second key`,
      withExtra(jwtClient([{ kty: 'EC' }, bad])));
  }
  refuse('symmetric jwk type', withExtra(jwtClient([{ kty: 'oct' }])));
  refuse('symmetric jwk type in second key',
    withExtra(jwtClient([{ kty: 'EC' }, { kty: 'oct' }])));
  refuse('symmetric jwk type on public registration',
    withExtra({ ...client('client-extra'), jwks: { keys: [{ kty: 'oct' }] } }));
  const publicKeys = [
    { kty: 'RSA', n: 'AQAB', e: 'AQAB', kid: 'one', alg: 'RS256', use: 'sig' },
    { kty: 'EC', crv: 'P-256', x: 'test-only', y: 'test-only', key_ops: ['verify'] },
    { kty: 'OKP', crv: 'Ed25519', x: 'test-only' },
  ];
  accept('public jwk set on confidential registration',
    withExtra(jwtClient(publicKeys)), skipped(1));
  accept('public jwk set on public registration',
    withExtra({ ...client('client-extra'), jwks: { keys: publicKeys } }), skipped(1));

  // Malformed web URIs abort, wherever they are registered.
  const badWebUris = {
    'no host with port': 'https://:443/cb',
    'no host empty port': 'https://:/cb',
    'no host no path': 'https://:443',
    'userinfo without host': 'https://user@/cb',
    'userinfo and port without host': 'https://user@:443/cb',
    'empty authority': 'https:///cb',
    'missing authority': 'https:/cb',
    'query without host': 'https://?q=1',
    'http no host with port': 'http://:9000/cb',
    'http empty authority': 'http:///cb',
    'empty bracket host': 'https://[]/cb',
    'open bracket host': 'https://[::1/cb',
    'word port': 'https://client.example:port/cb',
    'non-hex escape': 'https://client.example/%GG',
    'bare percent': 'https://client.example/%',
    'short escape': 'https://client.example/%2',
    'second digit non-hex': 'https://client.example/%2G',
    'query escape': 'https://client.example/cb?x=%G2',
    'host escape': 'https://client%GG.example/cb',
    'loopback escape': 'http://127.0.0.1:9000/%zz',
  };
  const extraWith = (fields) => withExtra({ ...client('client-extra'), ...fields });
  for (const [label, uri] of Object.entries(badWebUris)) {
    refuse(`redirect ${label}`, extraWith({ redirect_uris: [uri] }));
    refuse(`second redirect ${label}`, extraWith({ redirect_uris: [REDIRECT, uri] }));
    refuse(`post logout ${label}`, extraWith({ post_logout_redirect_uris: [uri] }));
    refuse(`backchannel logout ${label}`, extraWith({ backchannel_logout_uri: uri }));
    refuse(`frontchannel logout ${label}`, extraWith({ frontchannel_logout_uri: uri }));
  }
  const resourceDoc = (uris) => doc((s) => {
    s.protected_resources = uris.map((resource) => ({
      resource, scopes: [], allowed_clients: ['client-public'],
    }));
  });
  for (const [label, uri] of Object.entries({
    'no host with port': 'https://:443/api',
    'no host empty port': 'https://:/api',
    'userinfo without host': 'https://user@/api',
    'userinfo and port without host': 'https://user@:443/api',
    'http no host': 'http://:9000/api',
    'empty bracket host': 'https://[]/api',
    'open bracket host': 'https://[::1/api',
    'word port': 'https://api.example:port/api',
    'non-hex escape': 'https://example.invalid/%GG',
    'bare percent': 'https://example.invalid/a%',
    'short escape': 'https://example.invalid/a%2',
    'query escape': 'https://example.invalid/api?x=%G2',
    'host escape': 'https://%GG.invalid/api',
  })) {
    refuse(`resource ${label}`, resourceDoc([uri]));
  }

  // Valid supported and legitimate unsupported shapes are preserved.
  const extraClients = (uris) => doc((s) => {
    uris.forEach((uri, index) => {
      s.clients.push({ ...client(`client-extra-${index}`), redirect_uris: [uri] });
    });
  });
  accept('valid https redirect shapes', extraClients([
    'https://extra.example',
    'https://extra.example?x=1',
    'https://extra.example:8443/cb',
    'https://127.0.0.1/cb',
    'https://[::1]:8443/cb',
    'https://[2001:db8::1]/cb',
    'https://extra.example/a%2Fb%20c?d=%aF',
    'https://extra.example/cb?next=:443',
    'https://extra.example/a@b:c',
  ]));
  accept('legitimate unsupported redirect shapes', extraClients([
    'http://localhost:9000/cb',
    'http://127.0.0.1/cb',
    'http://[::1]:9000/cb',
    'http://127.0.0.1:9000/a%20b',
    'com.example.app:/cb',
    'com.example.app://callback',
    'com.example.app:callback',
    'urn:ietf:wg:oauth:2.0:oob',
  ]), skipped(8));
  accept('valid logout shapes', extraWith({
    post_logout_redirect_uris: ['https://rp.example', 'http://localhost:9000/bye?x=%20'],
    backchannel_logout_uri: 'http://127.0.0.1:9000/logout',
    frontchannel_logout_uri: 'https://[::1]:8443/logout',
  }), skipped(1));
  accept('valid resource shapes', resourceDoc([
    'https://api.example/test',
    'https://api.example:8443/a/b',
    'http://127.0.0.1:9000/mcp',
    'https://[::1]:8443/api',
    'https://api.example/a%20b?x=%2F',
  ]), disabled('protected_resources'));

  // Scalar types: text that needs no tag, typed scalars and explicit tags.
  const swap = (from, to) => {
    precondition(BLOCK.includes(from), 'template-marker');
    return BLOCK.replace(from, to);
  };
  const stringFields = {
    password: (value) => swap(`password: ${FAKE}`, `password: ${value}`),
    'client name': (value) => swap('client_id: client-public\n',
      `client_id: client-public\n    name: ${value}\n`),
    'owner name': (value) => `${BLOCK}  - username: ${value}\n    password: ${FAKE}\n`,
    email: (value) => `${BLOCK}    email: ${value}\n`,
    'consent item': (value) => `${BLOCK}      - ${value}\n`,
  };
  for (const [kind, value] of Object.entries({
    'hex beyond 64 bits': '0x10000000000000000',
    'long hex': '0xFFFFFFFFFFFFFFFFF',
    'octal beyond 64 bits': '0o2000000000000000000000',
    'decimal beyond 64 bits': '18446744073709551616',
    'negative beyond 64 bits': '-9223372036854775809',
    'float beyond range': '1e400',
  })) {
    for (const [field, build] of Object.entries(stringFields)) {
      refuse(`plain ${kind} as ${field}`, build(value));
      accept(`quoted ${kind} as ${field}`, build(`'${value}'`));
      accept(`string tag ${kind} as ${field}`, build(`!!str ${value}`));
    }
  }
  accept('block literal number text', stringFields.password('|-\n      0x10000000000000000'));
  for (const [label, value] of [
    ['bare hex prefix', '0x'], ['hex with suffix', '0x10000000000000000g'],
    ['bad octal digit', '0o8'], ['two dots', '1.2.3'],
  ]) {
    accept(`plain look-alike ${label}`, stringFields.password(value));
  }

  const flowClient = `{client_id: client-public, public: true, `
    + `token_endpoint_auth_method: none, redirect_uris: ['${REDIRECT}'], `
    + 'grant_types: [authorization_code]}';
  const flowUser = `{username: ${OWNER}, password: ${FAKE}, `
    + 'auto_approve_clients: [client-public]}';
  const flow = ({
    root = '', clients = '', users = '', clientTag = '', userTag = '',
  }) => `${root} {issuer: '${ISSUER}', clients: ${clients} [${clientTag} ${flowClient}], `
    + `users: ${users} [${userTag} ${flowUser}]}\n`;
  accept('root map tag', flow({ root: '!!map' }));
  accept('sequence tags', flow({ clients: '!!seq', users: '!!seq' }));
  accept('record map tags', flow({ clientTag: '!!map', userTag: '!!map' }));
  accept('string tags on keys and values',
    swap(`issuer: ${ISSUER}`, `!!str issuer: !!str ${ISSUER}`)
      .replace('client_id: client-public', 'client_id: !!str client-public')
      .replace(`- ${REDIRECT}`, `- !!str ${REDIRECT}`));
  accept('boolean tag', swap('public: true', 'public: !!bool true'));
  accept('integer version tag', `seed_version: !!int 1\n${BLOCK}`);

  for (const [label, value] of [
    ['integer', '!!int 7'], ['invalid integer', '!!int test-only'],
    ['boolean', '!!bool true'], ['null', "!!null ''"], ['float', '!!float 1.5'],
    ['binary', '!!binary dGVzdC1vbmx5'], ['timestamp', '!!timestamp 2026-01-01'],
    ['sequence', '!!seq test-only'], ['local', '!local test-only'],
    ['foreign', '!<tag:example.invalid,2026:str> test-only'],
  ]) {
    refuse(`${label} tag as text`, stringFields['client name'](value));
  }
  for (const [label, value] of [
    ['string', '!!str true'], ['integer', '!!int 1'],
    ['invalid boolean', '!!bool test-only'], ['local', '!local true'],
  ]) {
    refuse(`${label} tag as boolean`, swap('public: true', `public: ${value}`));
  }
  for (const [label, value] of [
    ['string', '!!str 1'], ['float', '!!float 1'], ['integer two', '!!int 2'],
    ['local', '!local 1'],
  ]) {
    refuse(`${label} tag as version`, `seed_version: ${value}\n${BLOCK}`);
  }
  refuse('root sequence tag on mapping', flow({ root: '!!seq' }));
  refuse('root local tag', flow({ root: '!local' }));
  refuse('map tag on client list', flow({ clients: '!!map' }));
  refuse('local tag on client list', flow({ clients: '!local' }));
  refuse('string tag on user list', flow({ users: '!!str' }));
  refuse('sequence tag on client record', flow({ clientTag: '!!seq' }));
  refuse('local tag on user record', flow({ userTag: '!local' }));
  refuse('duplicate string-tagged issuer', `${BLOCK}!!str issuer: ${ISSUER}\n`);

  // Bracketed addresses.
  [
    '[:]', '[:::]', '[:1]', '[1:2]', '[1::2::3]', '[12345::]',
    '[1:2:3:4:5:6:7:8:9]', '[::192.0.2.256]', '[192.0.2.1::]',
  ].forEach((host, index) => {
    refuse(`bracket redirect ${index}`,
      extraWith({ redirect_uris: [`https://${host}/cb`] }));
    refuse(`bracket logout ${index}`,
      extraWith({ backchannel_logout_uri: `http://${host}/out` }));
    refuse(`bracket resource ${index}`, resourceDoc([`https://${host}/api`]));
  });
  const goodHosts = [
    '[::]', '[1::]', '[1:2:3:4:5:6:7:8]', '[1:2:3:4:5:6:7::]',
    '[::ffff:192.0.2.1]', '[1:2:3:4:5:6:192.0.2.1]', '[2001:DB8::a]:8443',
  ];
  accept('bracketed redirect addresses',
    extraClients(goodHosts.map((host) => `https://${host}/cb`)));
  accept('bracketed resource addresses',
    resourceDoc(goodHosts.map((host) => `https://${host}/api`)),
    disabled('protected_resources'));

  // URI characters. Non-ASCII is written as escapes, so the document stays ASCII.
  const ascii = (text) => text.replace(/[\u007f-\uffff]/g,
    (c) => `\\u${c.charCodeAt(0).toString(16).padStart(4, '0')}`);
  [
    '"', '<', '>', '\\', '^', '`', '{', '|', '}',
    '\u0085', '\u00a0', '\u00e9', '\u2003', '\u2028', '\u3000', '\ufeff',
  ].forEach((mark, index) => {
    refuse(`character resource ${index}`,
      ascii(resourceDoc([`https://api.example/a${mark}b`])));
    refuse(`character logout ${index}`,
      ascii(extraWith({ post_logout_redirect_uris: [`https://rp.example/a${mark}b`] })));
  });
  [
    'https://api.example/a b',
    'https://api.example/a\tb',
    'https://api.example/a[1]',
    'https://api.example/api?x=[1]',
    'https://api.example/api#part',
    'https://api.example',
    'https://api.example/',
    'urn:test:api',
  ].forEach((uri, index) => {
    refuse(`resource identifier rule ${index}`, resourceDoc([uri]));
  });
  const legal = [
    'https://api.example/a-._~!$&\'()*+,;=:/b?q=1&r=/?',
    'https://api%2Dtest.example/p%20q%C2%A0?r=%23%5B%5D%7C',
  ];
  accept('legal redirect characters', extraClients(legal));
  accept('legal resource characters',
    resourceDoc(legal), disabled('protected_resources'));
  accept('native redirects without web rules', ascii(extraClients([
    'com.example.app:/a|b',
    'com.example.app:/caf\u00e9',
    'com.example.app://[:]/cb',
  ])), skipped(3));

  // A seed of exactly the size limit is read; one byte more is refused.
  const sized = (size) => {
    const head = `${BLOCK}#`;
    precondition(Buffer.byteLength(head) === head.length && head.length < size,
      'size-template');
    return head + '.'.repeat(size - head.length);
  };
  accept('seed at the size limit', sized(262144));
  refuse('seed one byte over the size limit', sized(262145));

  // Mistyped protected resource records and jwk sets.
  const [resource] = resources;
  for (const [label, value] of Object.entries({
    'not a list': 'test-only',
    'record not a mapping': ['test-only'],
    'field missing': [{ resource: resource.resource, scopes: [] }],
    'field added': [{ ...resource, extra_field: true }],
    'field renamed': [{ resource: resource.resource, scopes: [], extra_field: [] }],
    'identifier number': [{ ...resource, resource: 7 }],
    'identifier repeated': [resource, { ...resource, scopes: ['read'] }],
    'scopes string': [{ ...resource, scopes: 'read' }],
    'client number': [{ ...resource, allowed_clients: [7] }],
  })) {
    refuse(`resource record ${label}`, doc((s) => { s.protected_resources = value; }));
  }
  for (const [label, jwks] of Object.entries({
    'not a mapping': 'test-only',
    'keys absent': {},
    'member added': { keys: [{ kty: 'EC' }], extra_field: true },
    'keys not a list': { keys: {} },
    'keys empty': { keys: [] },
    'key not a mapping': { keys: ['test-only'] },
    'type absent': { keys: [{ crv: 'P-256' }] },
    'type number': { keys: [{ kty: 7 }] },
    'identifier empty': { keys: [{ kty: 'EC', kid: '' }] },
    'algorithm number': { keys: [{ kty: 'EC', alg: 7 }] },
  })) {
    refuse(`jwk set ${label}`, extraWith({ jwks }));
  }
  accept('typed optional client fields', extraWith({
    introspection_signed_response_alg: 'ES256',
    id_token_signed_response_alg: 'EdDSA',
    tls_client_certificate_bound_access_tokens: false,
    backchannel_logout_session_required: true,
    frontchannel_logout_session_required: false,
  }), skipped(1));

  return cases;
}

class Precondition extends Error {}

function precondition(holds, label) {
  if (!holds) throw new Precondition(label);
}

function throws(action) {
  try {
    action();
    return false;
  } catch {
    return true;
  }
}

// Creates a new file that this process cannot write when the server starts.
function place(path, content) {
  writeFileSync(path, content, { flag: 'wx' });
  chmodSync(path, 0o444);
  precondition(throws(() => accessSync(path, constants.W_OK)), 'fixture-read-only');
}

const canonicalDigest = () =>
  createHash('sha256').update(readFileSync(SEED)).digest('hex');

function requireCanonical() {
  precondition(lstatSync(SEED).isFile(), 'canonical-regular-file');
  precondition(throws(() => accessSync(SEED, constants.W_OK)), 'canonical-read-only');
  precondition(canonicalDigest() === CANONICAL_SHA256, 'canonical-digest');
}

// Nothing is written or removed unless /fixtures is an empty tmpfs at the start.
function requireDisposable() {
  precondition(lstatSync(FIXTURES).isDirectory(), 'fixtures-directory');
  precondition(statfsSync(FIXTURES).type === TMPFS_MAGIC, 'fixtures-tmpfs');
  precondition(!throws(() => accessSync(FIXTURES, constants.W_OK | constants.X_OK)),
    'fixtures-writable');
  precondition(readdirSync(FIXTURES).length === 0, 'fixtures-empty');
}

function clearFixtures() {
  for (const entry of readdirSync(FIXTURES)) {
    rmSync(join(FIXTURES, entry), { recursive: true, force: true });
  }
}

function sameLines(text, lines) {
  if (lines.length === 0) return text === '';
  if (!text.endsWith('\n')) return false;
  const actual = text.slice(0, -1).split('\n').sort();
  return JSON.stringify(actual) === JSON.stringify([...lines].sort());
}

function problems(result, expected) {
  const found = [];
  if (result.error) found.push(result.error.code === 'ETIMEDOUT' ? 'timeout' : 'spawn');
  if (result.signal) found.push('signal');
  if (expected.accepted) {
    if (result.status !== 0) found.push('status');
    if (result.stdout !== ACCEPTED) found.push('stdout');
    if (!sameLines(result.stderr ?? '', expected.warnings)) found.push('stderr');
  } else {
    if (!(result.status >= 1 && result.status <= 125)) found.push('status');
    if (result.stdout !== '') found.push('stdout');
    if (result.stderr !== expected.stderr) found.push('stderr');
  }
  return found;
}

let work;
let disposable = false;
try {
  const [phase, ...rest] = process.argv.slice(2);
  precondition(['canonical', 'synthetic'].includes(phase) && rest.length === 0,
    'phase-argument');
  precondition(process.getuid() !== 0, 'non-root-user');
  precondition(!throws(() => accessSync(SERVER, constants.X_OK)), 'server-executable');
  if (phase === 'canonical') {
    requireCanonical();
  } else {
    requireDisposable();
    disposable = true;
  }
  work = mkdtempSync(join(tmpdir(), 'startup-'));

  const cases = phase === 'canonical' ? canonicalCases(work) : syntheticCases(work);
  precondition(new Set(cases.map((c) => c.name)).size === cases.length, 'unique-case-names');
  let failed = 0;
  for (const { name, prepare, env, args, cwd, expected } of cases) {
    prepare?.();
    const result = spawnSync(SERVER, args, {
      env,
      cwd,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
      timeout: 5000,
      killSignal: 'SIGKILL',
      maxBuffer: 65536,
    });
    if (disposable) clearFixtures();
    const found = problems(result, expected);
    if (found.length > 0) {
      failed += 1;
      console.log(`FAIL ${name}: ${found.join(',')}`);
    }
  }
  if (phase === 'canonical') {
    precondition(canonicalDigest() === CANONICAL_SHA256, 'canonical-unchanged');
  }
  console.log(
    `phase=${phase} cases=${cases.length} passed=${cases.length - failed} failed=${failed}`,
  );
  process.exitCode = cases.length > 0 && failed === 0 ? 0 : 1;
} catch (error) {
  const label = error instanceof Precondition ? error.message : error.code ?? error.name;
  console.log(`ERROR ${label}`);
  process.exitCode = 2;
} finally {
  if (disposable) clearFixtures();
  if (work) rmSync(work, { recursive: true, force: true });
}
