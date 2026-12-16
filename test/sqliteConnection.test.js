const test = require('node:test');
const assert = require('node:assert/strict');
const { createDatabase } = require('../test-support/sqliteFixture');
const { createConnection } = require('../src/database/sqliteConnection');

test('node:sqlite preserva Promises, IDs, linhas simples, parametros e rollback', async (t) => {
    const fixture = createDatabase();
    t.after(() => fixture.close());
    const db = fixture.db;
    await db.configure();
    await db.exec('CREATE TABLE sample (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE, active INTEGER, data BLOB)');
    const promise = db.run('INSERT INTO sample(name, active, data) VALUES (?, ?, ?)', ['João <teste>', true, Buffer.from([1, 2])]);
    assert.ok(promise instanceof Promise);
    assert.deepEqual(await promise, { lastID: 1, changes: 1 });
    assert.deepEqual(await db.get('SELECT * FROM sample WHERE id = ?', [1]),
        { id: 1, name: 'João <teste>', active: 1, data: Buffer.from([1, 2]) });
    assert.equal(await db.get('SELECT * FROM sample WHERE id = ?', [99]), undefined);
    assert.deepEqual(await db.all('SELECT * FROM sample WHERE id = ?', [99]), []);
    await db.run('BEGIN IMMEDIATE');
    await db.run('UPDATE sample SET name = ? WHERE id = ?', ['rollback', 1]);
    await db.run('ROLLBACK');
    assert.equal((await db.get('SELECT name FROM sample WHERE id = 1')).name, 'João <teste>');
    await assert.rejects(db.run('INSERT INTO sample(name) VALUES (?)', ['João <teste>']), /UNIQUE/);
    await db.run('UPDATE sample SET active = ? WHERE id = ?', [undefined, 1]);
    assert.equal((await db.get('SELECT active FROM sample')).active, null);
    assert.equal((await db.get('PRAGMA journal_mode')).journal_mode, 'wal');
    assert.equal((await db.get('PRAGMA busy_timeout')).timeout, 5000);
    assert.equal((await db.get('PRAGMA foreign_keys')).foreign_keys, 1);
    assert.deepEqual(await db.get('PRAGMA integrity_check'), { integrity_check: 'ok' });
});

test('node:sqlite preserva chaves estrangeiras e rejeita timeout invalido', async (t) => {
    const fixture = createDatabase();
    t.after(() => fixture.close());
    await fixture.db.configure();
    await fixture.db.exec('CREATE TABLE parent(id INTEGER PRIMARY KEY); CREATE TABLE child(parent_id INTEGER REFERENCES parent(id));');
    await assert.rejects(fixture.db.run('INSERT INTO child VALUES (?)', [1]), /FOREIGN KEY/);
    assert.throws(() => createConnection(':memory:', { timeout: '5000; DROP TABLE sample' }), /Timeout SQLite/);
});
