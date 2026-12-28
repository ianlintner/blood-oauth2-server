import { readdirSync } from 'node:fs';
import { join } from 'node:path';

import {
  CONTRACT_ROOT,
  compileSchema,
  demand,
  isEntry,
  parseYaml,
  readJson,
  readText,
  reason,
} from './schema.mjs';

const PROFILE = 'core';
const SIZE = Object.freeze({ requirements: 8, cases: 9, steps: 15 });

function yamlEntries(directory) {
  return readdirSync(directory, { recursive: true })
    .filter((name) => /\.ya?ml$/.test(name))
    .sort()
    .flatMap((name) => [parseYaml(readText(join(directory, name)))].flat());
}

export function loadContract(root) {
  return {
    requirements: yamlEntries(join(root, 'requirements')),
    scenarios: yamlEntries(join(root, 'scenarios')),
    reportSchema: readJson(join(root, 'schemas', 'report.schema.json')),
  };
}

const unique = (values) => new Set(values).size === values.length;

const sameMembers = (left, right) =>
  left.length === right.length && left.every((value) => right.includes(value));

export function resolveSelection(selection, contract, label) {
  const { pin, profile, filter, expected_ids: ids, expected_steps: steps } = selection;
  demand(typeof pin === 'string' && /^[0-9a-f]{40}$/.test(pin), 'selection: pin');
  demand(profile === PROFILE, 'selection: profile');
  demand(typeof label === 'string' && label !== '', 'selection: label');
  demand(typeof filter === 'string', 'selection: filter');
  demand(Array.isArray(ids) && unique(ids), 'selection: repeated or absent case list');

  const wanted = filter.split(',');
  demand(unique(wanted), 'selection: repeated requirement');
  for (const id of wanted) {
    demand(
      contract.requirements.some((entry) => entry?.id === id && entry.profile === PROFILE),
      'selection: unknown requirement',
    );
  }

  const matched = contract.scenarios.filter((scenario) =>
    scenario?.profile === PROFILE
      && scenario.status !== 'retired'
      && scenario.requirements?.some((id) => wanted.includes(id)));
  demand(unique(matched.map((scenario) => scenario.id)), 'selection: duplicate scenario');
  demand(matched.every((scenario) => scenario.status === 'stable'), 'selection: unstable case');
  const cases = Object.fromEntries(
    matched.map((scenario) => [scenario.id, scenario.steps.length]),
  );

  demand(sameMembers(Object.keys(cases), ids), 'selection: case set');
  demand(sameMembers(Object.keys(steps ?? {}), ids), 'selection: step set');
  demand(ids.every((id) => steps[id] === cases[id]), 'selection: step count');

  const total = Object.values(cases).reduce((sum, count) => sum + count, 0);
  demand(
    wanted.length === SIZE.requirements && ids.length === SIZE.cases && total === SIZE.steps,
    'selection: size',
  );

  return { contract: pin, implementation: label, profile: PROFILE, cases };
}

export function checkReport(report, expected, reportSchema) {
  if (!compileSchema(reportSchema)(report)) return ['schema'];

  const problems = new Set();
  const flag = (bad, code) => {
    if (bad) problems.add(code);
  };
  const ids = Object.keys(expected.cases);

  flag(report.contract !== expected.contract, 'contract');
  flag(report.implementation !== expected.implementation, 'implementation');
  flag(report.profile !== expected.profile, 'profile');
  flag(report.verdict !== 'pass', 'verdict');
  flag(
    report.executed !== ids.length
      || report.passed !== ids.length
      || report.failed !== 0
      || report.deferred !== 0,
    'totals',
  );

  const seen = new Set();
  for (const row of report.results) {
    const known = Object.hasOwn(expected.cases, row.id);
    flag(seen.has(row.id), 'duplicate-case');
    seen.add(row.id);
    flag(!known, 'extra-case');
    flag(known && row.steps !== expected.cases[row.id], 'steps');
    flag(row.profile !== expected.profile, 'result-profile');
    flag(row.status !== 'stable', 'status');
    flag(row.outcome === 'fail', 'outcome');
    flag(row.outcome === 'deferred', 'deferred');
    flag(row.error !== undefined, 'error');
    flag(row.diffs !== undefined && row.diffs.length > 0, 'diffs');
  }
  flag(ids.some((id) => !seen.has(id)), 'missing-case');

  return [...problems].sort();
}

function main(args) {
  demand(args.length === 3, 'usage: node test/report.mjs REPORT SELECTION INPUTS');
  const [report, selection, inputs] = args.map(readJson);
  demand(selection.pin === inputs.contract?.revision, 'selection: pin');

  const contract = loadContract(CONTRACT_ROOT);
  const expected = resolveSelection(selection, contract, inputs.language?.label);
  const problems = checkReport(report, expected, contract.reportSchema);
  demand(problems.length === 0, problems.join(','));

  const counts = Object.values(expected.cases);
  const total = counts.reduce((sum, count) => sum + count, 0);
  process.stdout.write(`report: pass cases=${counts.length} steps=${total}\n`);
}

if (isEntry(import.meta.url)) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    process.stderr.write(`report: fail (${reason(error)})\n`);
    process.exitCode = 1;
  }
}
