// Applies every migration to a fresh in-memory database and runs the server's rule
// checks, like ../run.sh, but in PGlite, so it works on Windows without Postgres.
// It skips the Edge Function tests, which need Deno. From this folder:
//   npm install
//   npm test
import { PGlite } from '@electric-sql/pglite';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../..');
const migrations = path.join(repo, 'supabase/migrations');
const files = [
  path.join(repo, 'supabase/tests/supabase-stub.sql'),
  ...fs.readdirSync(migrations).filter((f) => f.endsWith('.sql')).sort().map((f) => path.join(migrations, f)),
  path.join(repo, 'supabase/tests/quest_functions.test.sql'),
];

const db = new PGlite();
for (const file of files) {
  // psql commands such as \set aren't SQL, so they're left out
  const sql = fs.readFileSync(file, 'utf8').split(/\r?\n/).filter((line) => !line.startsWith('\\')).join('\n');
  try {
    await db.exec(sql, { onNotice: (n) => { if (/^(FAIL|ALL)/.test(n.message)) console.log(n.message); } });
  } catch (error) {
    console.log(`Failed in ${path.basename(file)}: ${error.message}`);
    process.exit(1);
  }
}
