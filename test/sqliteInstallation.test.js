const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

test('instalacao SQLite extrai fontes e remove VERSION antes de compilar no Windows', () => {
    const root = path.dirname(require.resolve('sqlite3/package.json'));
    const deps = path.join(root, 'deps');
    const archive = fs.readdirSync(deps).find((name) => /^sqlite-autoconf-.*\.tar\.gz$/.test(name));
    assert.ok(archive, 'pacote deve incluir as fontes SQLite para fallback de compilacao');
    const destination = fs.mkdtempSync(path.join(os.tmpdir(), 'pspanel-sqlite-extract-'));
    try {
        const result = spawnSync(process.execPath, [path.join(deps, 'extract.js'), path.join(deps, archive), destination], {
            encoding: 'utf8', timeout: 30000
        });
        assert.equal(result.status, 0, result.stderr);
        const extracted = path.join(destination, archive.replace(/\.tar\.gz$/, ''));
        assert.ok(fs.existsSync(path.join(extracted, 'sqlite3.c')), 'fontes devem estar presentes ao terminar extract.js');
        assert.equal(fs.existsSync(path.join(extracted, 'VERSION')), false,
            'VERSION conflita com o header C++20 <version> em sistemas Windows');
    } finally {
        fs.rmSync(destination, { recursive: true, force: true });
    }
});
