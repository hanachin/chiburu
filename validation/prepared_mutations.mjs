// Preserve large integers and float literals such as 1.0 in the Ruby capture.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

export function checkMutations(source, changes, verify) {
  const json = fs.readFileSync(source, 'utf8');
  for (const [name, change] of Object.entries(changes)) {
    const prepared = JSON.parse(json, (_key, value, context) =>
      typeof value === 'number' && (!Number.isSafeInteger(value) || !/^-?\d+$/.test(context.source))
        ? JSON.rawJSON(context.source) : value);
    change(prepared.snapshot);
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'chiburu-mutation-'));
    try {
      const file = path.join(directory, 'prepared.json');
      fs.writeFileSync(file, JSON.stringify(prepared));
      verify(name, file, path.join(directory, 'out'));
    } finally {
      fs.rmSync(directory, {recursive: true, force: true});
    }
  }
}
