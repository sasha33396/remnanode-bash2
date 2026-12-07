import { mkdtemp, mkdir, readFile, readdir, rename, rm, stat, symlink, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { basename, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Script } from 'node:vm';

const source = fileURLToPath(new URL('.', import.meta.url));
const names = (await readFile(join(source, 'hosts.txt'), 'utf8')).trim().split(/\s+/);
const [action, inputDomain, destination] = process.argv.slice(2);
const label = '[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?';
const domain = inputDomain?.toLowerCase();
if (!domain || domain.length > 240 || !new RegExp(`^${label}(?:\\.${label})+$`).test(domain) ||
    !['build', 'preview'].includes(action) || (action === 'build' && !destination)) {
  console.error('node minisites/build.mjs build DOMAIN OUTPUT | preview DOMAIN [PORT]');
  process.exit(2);
}
const escape = text => text.replace(/[&<>"']/g, c => ({
  '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
})[c]);

async function build(directory) {
  const slot = Math.floor(Date.now() / 43_200_000);
  const catalog = JSON.parse(await readFile(join(source, 'content.json'), 'utf8'));
  const css = await readFile(join(source, 'style.css'), 'utf8');
  if (new Set(names).size !== 6 || names.length !== 6 || names.some(name => !/^[a-z]+$/.test(name))) {
    throw new Error('Invalid hosts.txt');
  }
  const links = [];
  for (const name of names) {
    const entries = catalog[name];
    if (!Array.isArray(entries) || entries.length < 2 || entries.some(entry =>
      !Array.isArray(entry) || entry.length !== 3 || entry.some(value => typeof value !== 'string' || !value.trim()))) {
      throw new Error(`Invalid content for ${name}`);
    }
    const template = await readFile(join(source, 'templates', name + '.html'), 'utf8');
    for (const [, , note] of entries) {
      if ((name === 'videogame' && !/^[1-9]\d?,[1-9]\d?$/.test(note)) ||
          (name === 'trailbook' && !/^\d+ км · \d+ м набора$/.test(note)) ||
          (name === 'pixelgallery' && !['aurora', 'sunset', 'garden'].includes(note))) {
        throw new Error(`Invalid interactive data for ${name}`);
      }
    }
    const [title, detail, note] = entries[slot % entries.length];
    const host = `${name}.${domain}`;
    const tokens = { CSS: css, HOST: host, TITLE: title, DETAIL: detail, NOTE: note };
    for (const key of Object.keys(tokens)) {
      if (!template.includes(`@@${key}@@`)) throw new Error(`Missing template field ${name}: ${key}`);
    }
    const html = template.replace(/@@([A-Z]+)@@/g, (token, key) =>
      key === 'CSS' ? css : Object.hasOwn(tokens, key) ? escape(tokens[key]) : token);
    const scripts = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)];
    if (/@@[A-Z]+@@/.test(html) || scripts.length !== 1 || !html.trimEnd().endsWith('</html>') ||
        !html.includes('name="viewport"')) throw new Error(`Invalid HTML: ${name}`);
    new Script(scripts[0][1], { filename: name + '.html' });
    await mkdir(join(directory, name));
    await writeFile(join(directory, name, 'index.html'), html);
    links.push(`<li><a href="/${name}/">${host}</a></li>`);
  }
  await writeFile(join(directory, 'hosts.txt'), names.map(name => `${name}.${domain}\n`).join(''));
  await writeFile(join(directory, 'index.html'),
    '<!doctype html><html lang="ru"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Мини-сайты</title><style>body{font:1.2rem system-ui;max-width:42rem;margin:3rem auto;padding:0 1rem}li{margin:.75rem 0}</style><h1>Мини-сайты</h1><ul>' + links.join('') + '</ul></html>');
}

if (action === 'build') {
  const output = resolve(destination);
  await mkdir(output, { recursive: true });
  const release = await mkdtemp(join(output, 'release-'));
  const link = join(release, 'next');
  try {
    await build(release);
    await symlink(basename(release), link, 'dir');
    await rename(link, join(output, 'current'));
  } catch (error) {
    await rm(release, { recursive: true, force: true });
    throw error;
  }
  console.log(join(output, 'current'));
  // Retain recent releases for in-flight reads. The scheduler serializes builds.
  try {
    for (const entry of await readdir(output, { withFileTypes: true })) {
      if (!entry.isDirectory() || !/^release-[a-zA-Z0-9]{6}$/.test(entry.name) ||
          join(output, entry.name) === release) continue;
      const old = join(output, entry.name);
      const { mtimeMs } = await stat(old);
      if (Date.now() - mtimeMs > 86_400_000) await rm(old, { recursive: true, force: true });
    }
  } catch (error) {
    console.warn(error.message);
  }
} else {
  const port = Number(destination ?? 8080);
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('Invalid port');
  const directory = await mkdtemp(join(tmpdir(), 'remnanode-minisites-'));
  const routes = new Map([['/', 'index.html'], ['/hosts.txt', 'hosts.txt']]);
  try {
    await build(directory);
    for (const name of names) routes.set(`/${name}/`, `${name}/index.html`);
    const files = new Map();
    for (const [url, path] of routes) files.set(url, await readFile(join(directory, path)));
    createServer((request, response) => {
      const path = request.url.split('?')[0];
      const data = files.get(path);
      response.writeHead(data ? 200 : 404, {
        'Content-Type': path === '/hosts.txt' ? 'text/plain; charset=utf-8' : 'text/html; charset=utf-8',
      });
      response.end(data ?? '404');
    }).listen(port, '127.0.0.1', () => console.log(`http://127.0.0.1:${port}/`));
  } finally {
    await rm(directory, { recursive: true, force: true });
  }
}
