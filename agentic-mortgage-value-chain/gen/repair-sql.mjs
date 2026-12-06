import { readFileSync } from 'node:fs';

const root = new URL('../', import.meta.url);
const extraction = readFileSync(new URL('sql/04_extract.sql', root), 'utf8');
const orchestration = readFileSync(new URL('sql/06_orchestration.sql', root), 'utf8');

function procedure(source, name) {
  const start = source.indexOf(`CREATE OR REPLACE PROCEDURE ${name}(`);
  if (start < 0) throw new Error(`Missing procedure ${name}`);
  const bodyStart = source.indexOf('$$', start);
  const end = source.indexOf('$$;', bodyStart + 2);
  if (bodyStart < 0 || end < 0) throw new Error(`Incomplete procedure ${name}`);
  return source.slice(start, end + 3);
}

console.log('USE DATABASE MORTGAGE_DEMO; USE SCHEMA CORE; USE WAREHOUSE MORTGAGE_DEMO_WH;');
console.log('ALTER TABLE RUN ADD COLUMN IF NOT EXISTS EXTRACT_LOCK_VERSION NUMBER DEFAULT 0;');
console.log(procedure(extraction, 'SP_EXTRACT_ARRIVED'));
console.log(procedure(orchestration, 'SP_RUN_ACTS'));