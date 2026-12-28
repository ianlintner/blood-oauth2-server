import { readFileSync, realpathSync } from 'node:fs';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

export const CONTRACT_ROOT = '/contract';

const requireFromRunner = createRequire(`${CONTRACT_ROOT}/runner/package.json`);
const { parse, parseDocument, visit } = requireFromRunner('yaml');
const Ajv2020 = requireFromRunner('ajv/dist/2020').default;
const addFormats = requireFromRunner('ajv-formats').default;

export const parseYaml = (text) => parse(text);

export class Refusal extends Error {}

export function demand(condition, code) {
  if (!condition) throw new Refusal(code);
}

export const reason = (error) => (error instanceof Refusal ? error.message : 'unexpected');

export const isEntry = (moduleUrl) =>
  process.argv[1] !== undefined && realpathSync(process.argv[1]) === fileURLToPath(moduleUrl);

export function readText(path) {
  try {
    return readFileSync(path, 'utf8');
  } catch {
    throw new Refusal('input: unreadable');
  }
}

export function readJson(path) {
  const text = readText(path);
  try {
    return JSON.parse(text);
  } catch {
    throw new Refusal('input: not JSON');
  }
}

export function compileSchema(schema) {
  const ajv = new Ajv2020({ strict: false });
  addFormats(ajv);
  return ajv.compile(schema);
}

export function parseStrictYaml(text) {
  const document = parseDocument(text, { uniqueKeys: true });
  demand(document.errors.length === 0 && document.warnings.length === 0, 'yaml: invalid');
  visit(document, {
    Alias() {
      throw new Refusal('yaml: alias');
    },
  });
  return document.toJS();
}

function demandRefused(text, expected, code) {
  let observed;
  try {
    parseStrictYaml(text);
  } catch (error) {
    observed = reason(error);
  }
  demand(observed === expected, code);
}

export function checkSeed(root = CONTRACT_ROOT) {
  const validate = compileSchema(readJson(`${root}/schemas/seed.schema.json`));
  const seed = parseStrictYaml(readText(`${root}/examples/seed.yaml`));
  demand(validate(seed), 'seed: schema');

  const { issuer, ...withoutIssuer } = seed;
  demand(issuer !== undefined, 'control: issuer absent from original');
  demand(
    !validate(withoutIssuer)
      && validate.errors.some((error) =>
        error.keyword === 'required' && error.params.missingProperty === 'issuer'),
    'control: missing issuer',
  );
  demandRefused('a: 1\na: 2\n', 'yaml: invalid', 'control: duplicate key');
  demandRefused('a: &x 1\nb: *x\n', 'yaml: alias', 'control: alias');
}

if (isEntry(import.meta.url)) {
  try {
    demand(process.argv.length === 2, 'usage: node test/schema.mjs');
    checkSeed();
    process.stdout.write('seed fixture: ok\n');
  } catch (error) {
    process.stderr.write(`seed fixture: failed (${reason(error)})\n`);
    process.exitCode = 1;
  }
}
