const test = require('node:test');
const assert = require('node:assert/strict');
const { setTimeout: delay } = require('node:timers/promises');
const { createDatabase } = require('../test-support/sqliteFixture');
const { startProcess, createCleanupScope } = require('../test-support/sqliteProcessHarness');
const { createConnection } = require('../src/database/sqliteConnection');

test('web e worker inicializam o mesmo banco vazio sem duplicar migracoes', { timeout: 25000 }, async (t) => {
    const scope = createCleanupScope(t);
    const fixture = createDatabase();
    scope.after(() => fixture.close());
    const processes = [startProcess(scope, fixture.db.databasePath, 'migrate'), startProcess(scope, fixture.db.databasePath, 'migrate')];
    await Promise.all(processes.map((process) => process.wait('ready')));
    processes.forEach((process) => process.send());
    const results = await Promise.all(processes.map((process) => process.wait('done')));
    assert.ok(results.every((result) => result.migrations === 5));
    assert.deepEqual(await Promise.all(processes.map((process) => process.exited)), [0, 0]);
});

test('escritor aguarda lock de outro processo e persiste sem perda', { timeout: 25000 }, async (t) => {
    const scope = createCleanupScope(t);
    const fixture = createDatabase();
    scope.after(() => fixture.close());
    await fixture.db.configure();
    await fixture.db.exec('CREATE TABLE contention(value TEXT)');
    const holder = startProcess(scope, fixture.db.databasePath, 'hold');
    await holder.wait('ready');
    const writer = startProcess(scope, fixture.db.databasePath, 'write');
    await writer.wait('ready');
    writer.send();
    await delay(200);
    assert.ok(!writer.messages.some((message) => message.type === 'done'));
    holder.send();
    await Promise.all([holder.wait('done'), writer.wait('done')]);
    assert.deepEqual(await Promise.all([holder.exited, writer.exited]), [0, 0]);
    assert.equal((await fixture.db.get('SELECT COUNT(*) AS n FROM contention')).n, 2);
});

test('lock persistente retorna erro dentro do timeout configurado', { timeout: 25000 }, async (t) => {
    const scope = createCleanupScope(t);
    const fixture = createDatabase();
    scope.after(() => fixture.close());
    await fixture.db.configure();
    await fixture.db.exec('CREATE TABLE contention(value TEXT)');
    const holder = startProcess(scope, fixture.db.databasePath, 'hold');
    await holder.wait('ready');
    const impatient = createConnection(fixture.db.databasePath, { timeout: 100 });
    try {
        await impatient.configure();
        const started = performance.now();
        await assert.rejects(impatient.run('INSERT INTO contention VALUES (?)', ['blocked']), /locked/);
        const elapsed = performance.now() - started;
        assert.ok(elapsed >= 75 && elapsed < 2000, `Espera limitada: ${elapsed} ms`);
    } finally {
        await impatient.close();
        holder.send();
        await holder.wait('done');
        assert.equal(await holder.exited, 0);
    }
    assert.equal((await fixture.db.get('SELECT COUNT(*) AS n FROM contention')).n, 1);
});
