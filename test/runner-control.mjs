import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync, rmSync } from 'node:fs';
import { createServer } from 'node:http';
import { isAbsolute } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';

const HOST = '127.0.0.1';
const PORT = 8080;
const ORIGIN = `http://localhost:${PORT}`;
const CALLBACK = 'https://client.example/callback';
const MODES = ['match', 'mismatch'];
const LABEL = 'runner-control';
const REQUIREMENT = 'RFC7636-4.1-code-challenge-required';
const CASE = 'core.pkce.missing-challenge';
const FIXTURE_LIFETIME_MS = 180_000;
const READY_LIMIT_MS = 10_000;
const CLI_LIMIT_MS = 60_000;
const USAGE = 'usage: runner-control.mjs serve MODE | verify MODE ABSOLUTE_NEW_REPORT '
  + '(MODE is match or mismatch)';

class Failure extends Error {}

function demand(condition, code) {
  if (!condition) throw new Failure(code);
}

const banner = (mode) => `${LABEL} ${mode}`;

function answer(mode, request, response) {
  const url = new URL(request.url, ORIGIN);
  const query = url.searchParams;
  if (request.method === 'GET' && url.pathname === '/health') {
    response.writeHead(200, { 'content-type': 'text/plain' }).end(banner(mode));
    return;
  }
  const accepted = request.method === 'GET'
    && url.pathname === '/oauth/authorize'
    && query.get('client_id') === 'client-public'
    && query.get('redirect_uri') === CALLBACK
    && query.has('state')
    && !query.has('code_challenge');
  if (!accepted) {
    response.writeHead(400).end();
    return;
  }
  const location = new URL(CALLBACK);
  location.searchParams.set('error', 'invalid_request');
  if (mode === 'match') location.searchParams.set('state', query.get('state'));
  location.searchParams.set('iss', ORIGIN);
  response.writeHead(302, { location: location.href }).end();
}

function serve(mode) {
  const server = createServer((request, response) => answer(mode, request, response));
  server.on('error', () => {
    process.stderr.write(`${LABEL}: listen failed\n`);
    process.exit(1);
  });
  for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => process.exit(0));
  setTimeout(() => process.exit(3), FIXTURE_LIFETIME_MS);
  server.listen(PORT, HOST, () => process.stdout.write(`ready ${banner(mode)}\n`));
}

async function awaitFixture(mode) {
  const deadline = Date.now() + READY_LIMIT_MS;
  while (Date.now() < deadline) {
    try {
      const response = await fetch(`http://${HOST}:${PORT}/health`, {
        redirect: 'error',
        signal: AbortSignal.timeout(1000),
      });
      const body = await response.text();
      demand(response.status === 200 && body === banner(mode), 'fixture identity');
      return;
    } catch (error) {
      if (error instanceof Failure) throw error;
      await sleep(100);
    }
  }
  throw new Failure('fixture not ready');
}

function runCli(pin, reportPath) {
  const args = [
    'conformance', 'run',
    '--base-url', ORIGIN,
    '--scenarios', '../scenarios',
    '--requirements', '../requirements',
    '--profile', 'core',
    '--contract', pin,
    '--implementation', LABEL,
    '--only', REQUIREMENT,
    '--report', reportPath,
  ];
  return spawnSync('pnpm', args, {
    cwd: '/contract/runner',
    env: {
      PATH: process.env.PATH,
      HOME: process.env.HOME,
      CI: 'true',
      NODE_OPTIONS: '--dns-result-order=ipv4first',
      npm_config_manage_package_manager_versions: 'false',
      npm_config_update_notifier: 'false',
      npm_config_verify_deps_before_run: 'false',
    },
    stdio: 'ignore',
    timeout: CLI_LIMIT_MS,
  });
}

async function judge(mode, report, pin) {
  const { checkReport } = await import('./report.mjs');
  const { CONTRACT_ROOT, readJson } = await import('./schema.mjs');
  const schema = readJson(`${CONTRACT_ROOT}/schemas/report.schema.json`);
  const expected = { contract: pin, implementation: LABEL, profile: 'core', cases: { [CASE]: 1 } };

  const problems = checkReport(report, expected, schema);
  const allowed = mode === 'match' ? '' : 'diffs,outcome,totals,verdict';
  demand(problems.join(',') === allowed, `report problems [${problems.join(',')}]`);

  demand(report.results.length === 1, 'row count');
  const [row] = report.results;
  demand(row.id === CASE && row.steps === 1, 'case or steps');
  demand(
    Array.isArray(row.requirements)
      && row.requirements.length === 1
      && row.requirements[0] === REQUIREMENT,
    'requirement',
  );
  if (mode === 'match') return;

  demand(
    report.executed === 1
      && report.passed === 0
      && report.failed === 1
      && report.deferred === 0,
    'mismatch totals',
  );
  demand(report.verdict === 'fail' && row.outcome === 'fail', 'mismatch verdict');
  demand(
    row.diffs.length === 1
      && row.diffs[0].path === 'authorize.redirect.query.state'
      && row.diffs[0].reason === 'missing query parameter',
    'mismatch reason',
  );
}

async function verify(mode, reportPath) {
  demand(isAbsolute(reportPath) && !existsSync(reportPath), 'report path must be absolute and new');
  const inputs = JSON.parse(readFileSync(new URL('../ci/inputs.json', import.meta.url), 'utf8'));
  const pin = inputs.contract.revision;
  process.umask(0o077);
  await awaitFixture(mode);
  try {
    const run = runCli(pin, reportPath);
    const expectedExit = mode === 'match' ? 0 : 1;
    demand(run.error === undefined && run.signal === null, 'cli did not complete');
    demand(run.status === expectedExit, `cli exit ${Number(run.status)}`);
    demand(existsSync(reportPath), 'report absent');
    await judge(mode, JSON.parse(readFileSync(reportPath, 'utf8')), pin);
    process.stdout.write(`${banner(mode)}: verified, cli exit ${expectedExit}\n`);
  } finally {
    rmSync(reportPath, { force: true });
  }
}

const [command, mode, reportPath, ...rest] = process.argv.slice(2);
const known = MODES.includes(mode) && rest.length === 0;

if (command === 'serve' && known && reportPath === undefined) {
  serve(mode);
} else if (command === 'verify' && known && reportPath !== undefined) {
  try {
    await verify(mode, reportPath);
  } catch (error) {
    const code = error instanceof Failure ? error.message : 'unexpected';
    process.stderr.write(`${banner(mode)}: failed (${code})\n`);
    process.exitCode = 1;
  }
} else {
  process.stderr.write(`${USAGE}\n`);
  process.exitCode = 2;
}
