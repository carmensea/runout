import { mkdtemp, readFile, readdir, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { build } from 'vite';

describe('built styles', () => {
  let output = '';
  let directory = '';

  beforeAll(async () => {
    directory = await mkdtemp(join(tmpdir(), 'runout-css-'));
    await build({
      root: process.cwd(),
      logLevel: 'silent',
      build: { outDir: directory, emptyOutDir: true },
    });
    const assets = join(directory, 'assets');
    const css = (await readdir(assets)).find((name) => name.endsWith('.css'));
    if (!css) throw new Error('The frontend build produced no CSS asset.');
    output = await readFile(join(assets, css), 'utf8');
  });

  afterAll(async () => {
    if (directory) await rm(directory, { recursive: true, force: true });
  });

  it('keeps zero panel padding as a length for calc()', () => {
    expect(output.match(/--panel-pad:0px/g)).toHaveLength(3);
  });
});
