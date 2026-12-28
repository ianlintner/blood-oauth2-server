import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

import { checkReport, loadContract, resolveSelection } from './report.mjs';

const readJson = (relative) =>
  JSON.parse(readFileSync(new URL(relative, import.meta.url), 'utf8'));

const inputs = readJson('../ci/inputs.json');
const selection = readJson('../docs/pkce-subset.json');
const contract = loadContract('/contract');
const label = inputs.language.label;
const pin = inputs.contract.revision;

// Written out here so that the expectation does not depend on the code under test.
const STEPS = Object.freeze({
  'core.pkce.method-without-challenge': 1,
  'core.pkce.missing-challenge': 1,
  'core.pkce.missing-verifier': 2,
  'core.pkce.plain-method-rejected': 1,
  'core.pkce.s256-exchanged': 2,
  'core.pkce.verifier-as-challenge': 2,
  'core.pkce.verifier-long': 2,
  'core.pkce.verifier-short': 2,
  'core.pkce.wrong-verifier': 2,
});

const expected = Object.freeze({
  contract: pin,
  implementation: label,
  profile: 'core',
  cases: STEPS,
});

// Synthetic in-memory vector. It is never written out and is not a receipt.
function syntheticReport() {
  return {
    contract: pin,
    implementation: label,
    profile: 'core',
    executed: 9,
    passed: 9,
    failed: 0,
    deferred: 0,
    verdict: 'pass',
    results: Object.entries(STEPS).map(([id, steps]) => ({
      id,
      status: 'stable',
      outcome: 'pass',
      profile: 'core',
      steps,
    })),
  };
}

const check = (report) => checkReport(report, expected, contract.reportSchema);

test('pinned YAML resolves eight requirements to nine cases and fifteen steps', () => {
  assert.equal(selection.pin, pin);
  assert.equal(selection.filter.split(',').length, 8);

  const resolved = resolveSelection(selection, contract, label);

  assert.deepEqual(resolved, {
    contract: pin,
    implementation: label,
    profile: 'core',
    cases: { ...STEPS },
  });
  assert.equal(Object.keys(resolved.cases).length, 9);
  assert.equal(Object.values(resolved.cases).reduce((sum, n) => sum + n, 0), 15);
});

test('the assigned label replaces the identity in the selection template', () => {
  const template = { ...selection, implementation: 'template-example' };

  assert.equal(resolveSelection(template, contract, label).implementation, label);
});

const selectionFaults = [
  ['a missing expected ID', (s) => { s.expected_ids.pop(); }],
  ['a repeated expected ID', (s) => { s.expected_ids.push(s.expected_ids[0]); }],
  ['a wrong declared step count', (s) => { s.expected_steps['core.pkce.s256-exchanged'] = 1; }],
  ['a dropped requirement', (s) => {
    s.filter = s.filter.split(',').filter((id) => id !== 'RFC7636-4.1-verifier-length').join(',');
  }],
  ['an unknown requirement', (s) => { s.filter = `${s.filter},RFC7636-0-synthetic-unknown`; }],
];

for (const [name, mutate] of selectionFaults) {
  test(`selection resolution rejects ${name}`, () => {
    const changed = structuredClone(selection);
    mutate(changed);

    assert.throws(() => resolveSelection(changed, contract, label), /selection/);
  });
}

test('step counts come from the scenario YAML, not only from the selection', () => {
  const scenarios = contract.scenarios.map((scenario) =>
    scenario.id === 'core.pkce.wrong-verifier'
      ? { ...scenario, steps: scenario.steps.slice(1) }
      : scenario);

  assert.throws(
    () => resolveSelection(selection, { ...contract, scenarios }, label),
    /selection/,
  );
});

test('a complete synthetic report has no problems', () => {
  assert.deepEqual(check(syntheticReport()), []);
});

test('an absent verdict is rejected although the pinned schema allows it', () => {
  const report = syntheticReport();
  delete report.verdict;

  assert.deepEqual(check(report), ['verdict']);
});

test('a value that is not a report fails the schema', () => {
  assert.deepEqual(check(null), ['schema']);
});

// Each entry: description, single fault, exact sorted problem codes.
const reportFaults = [
  ['an omitted case', (r) => { r.results.pop(); }, ['missing-case']],
  ['a duplicated case', (r) => { r.results.push({ ...r.results[0] }); }, ['duplicate-case']],
  ['a duplicate that replaces a case', (r) => { r.results[1] = { ...r.results[0] }; },
    ['duplicate-case', 'missing-case']],
  ['an extra case', (r) => { r.results.push({ ...r.results[0], id: 'core.pkce.unexpected' }); },
    ['extra-case']],
  ['a wrong label', (r) => { r.implementation = 'runner-control'; }, ['implementation']],
  ['a wrong pin', (r) => { r.contract = '0'.repeat(40); }, ['contract']],
  ['a wrong report profile', (r) => { r.profile = 'synthetic'; }, ['profile']],
  ['a wrong row profile', (r) => { r.results[0].profile = 'synthetic'; }, ['result-profile']],
  ['a draft row', (r) => { r.results[0].status = 'draft'; }, ['status']],
  ['a failed row', (r) => { r.results[0].outcome = 'fail'; }, ['outcome']],
  ['a wrong step count', (r) => { r.results[0].steps += 1; }, ['steps']],
  ['an absent step count', (r) => { delete r.results[0].steps; }, ['steps']],
  ['a deferred MAY case', (r) => {
    r.results.find((row) => row.id === 'core.pkce.plain-method-rejected').outcome = 'deferred';
    Object.assign(r, { executed: 8, passed: 8, deferred: 1 });
  }, ['deferred', 'totals']],
  ['a row error', (r) => { r.results[0].error = 'synthetic'; }, ['error']],
  ['a row diff', (r) => { r.results[0].diffs = [{ synthetic: true }]; }, ['diffs']],
  ['a bad executed total', (r) => { r.executed = 8; }, ['totals']],
  ['a bad passed total', (r) => { r.passed = 8; }, ['totals']],
  ['a bad failed total', (r) => { r.failed = 1; }, ['totals']],
  ['a bad deferred total', (r) => { r.deferred = 1; }, ['totals']],
  ['a failing verdict', (r) => { r.verdict = 'fail'; }, ['verdict']],
  ['an unknown property', (r) => { r.synthetic = true; }, ['schema']],
  ['absent results', (r) => { delete r.results; }, ['schema']],
];

for (const [name, mutate, problems] of reportFaults) {
  test(`report check rejects ${name}`, () => {
    const report = syntheticReport();
    mutate(report);

    assert.deepEqual(check(report), problems);
  });
}
