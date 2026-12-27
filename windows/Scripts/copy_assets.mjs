import fs from 'node:fs';
import path from 'node:path';

const root = path.resolve(import.meta.dirname, '..');
const srcRenderer = path.join(root, 'src', 'renderer');
const distRenderer = path.join(root, 'dist', 'renderer-esm', 'renderer');

fs.mkdirSync(distRenderer, { recursive: true });
for (const file of fs.readdirSync(srcRenderer)) {
  if (file.endsWith('.html') || file.endsWith('.css')) {
    fs.copyFileSync(path.join(srcRenderer, file), path.join(distRenderer, file));
  }
}
console.log('Copied renderer HTML/CSS assets to dist/renderer-esm/renderer.');
