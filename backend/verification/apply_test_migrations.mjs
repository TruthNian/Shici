import { readFileSync, readdirSync } from 'node:fs';

const directory = new URL('../migrations/', import.meta.url);
const migrations = readdirSync(directory).filter(name => /^[0-9]{4}(?:_[^/]+)?[.]sql$/.test(name)).sort();

export function applyTestMigrations(db) {
  for (const filename of migrations) {
    db.exec(readFileSync(new URL(filename, directory), 'utf8'));
  }
}
