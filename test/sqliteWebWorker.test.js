const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { promisify } = require('node:util');
const { execFile } = require('node:child_process');
const { setTimeout: delay } = require('node:timers/promises');
const { createDatabase } = require('../test-support/sqliteFixture');
const { startWeb } = require('../test-support/isolatedWebHarness');
const { startProcess, createCleanupScope } = require('../test-support/sqliteProcessHarness');

test('aplicacao real: login, formularios, documentacao e dois workers concorrentes', { timeout: 45000 }, async (t) => {
    const scope = createCleanupScope(t);
    const fixture = createDatabase();
    scope.after(() => fixture.close());
    const web = await startWeb(scope, fixture.db.databasePath);
    assert.notEqual(web.port, 3000);
    assert.equal((await web.request('/schedules')).status, 302);
    assert.match((await web.request('/login?skipAutoLogin=1')).text, /Faça login/);
    assert.match((await web.request('/login', { username: 'invalid', password: 'synthetic', loginType: 'local' })).text, /Credenciais locais inválidas/);
    assert.equal((await web.request('/dev-login')).status, 302);
    for (const route of ['/', '/settings', '/schedules/new', '/history', '/documentation', '/users', '/data-environment']) {
        assert.equal((await web.request(route)).status, 200, route);
    }
    assert.match((await web.request('/documentation/view/readme')).text, /Sobre o projeto/);
    assert.match((await web.request('/data-environment')).text, /node:sqlite/);
    assert.equal((await web.request('/settings/update', { 'scripts.max_execution_time': '3601' })).location, '/settings');
    assert.equal((await fixture.db.get('SELECT value FROM settings WHERE key = ?', ['scripts.max_execution_time'])).value, '3601', web.diagnostics());

    for (let i = 0; i < 12; i++) {
        const result = await web.request('/schedules', {
            script_name: 'Notificar-HorasExtras-Lotacao.ps1', schedule_type: 'once', next_run_at: '2099-01-01T10:00',
            'paramValues[Lotacao]': '2271'
        });
        assert.equal(result.location, '/schedules');
    }
    assert.equal((await fixture.db.get('SELECT COUNT(*) AS n FROM schedules')).n, 12);
    // Somente processos de teste com executor sintetico poderao executar estes jobs.
    await fixture.db.run('UPDATE schedules SET enabled = 1, next_run_at = ?', ['2000-01-01T00:00:00.000Z']);
    const workers = [startProcess(scope, fixture.db.databasePath, 'worker'), startProcess(scope, fixture.db.databasePath, 'worker')];
    await Promise.all(workers.map((worker) => worker.wait('ready')));
    workers.forEach((worker) => worker.send());
    const latencies = [];
    for (let i = 0; i < 30; i++) {
        const started = performance.now();
        assert.equal((await web.request('/settings/update', { 'scripts.max_execution_time': String(4000 + i) })).status, 302);
        assert.equal((await web.request(i % 2 ? '/history' : '/schedules')).status, 200);
        latencies.push(performance.now() - started);
    }
    const results = await Promise.all(workers.map((worker) => worker.wait('done')));
    assert.deepEqual(await Promise.all(workers.map((worker) => worker.exited)), [0, 0]);
    assert.equal(results.flatMap((result) => result.results).length, 12);
    assert.ok(results.flatMap((result) => result.results).every((result) => result.ok));
    assert.equal(workers.flatMap((worker) => worker.messages).filter((message) => message.type === 'execution').length, 12);
    assert.equal((await fixture.db.get("SELECT COUNT(*) AS n FROM script_history WHERE status = 'success'")).n, 12);
    assert.equal((await fixture.db.get('SELECT COUNT(*) AS n FROM schedules WHERE enabled = 0 AND worker_lock_until IS NULL')).n, 12);
    assert.equal((await fixture.db.get('SELECT value FROM settings WHERE key = ?', ['scripts.max_execution_time'])).value, '4029');
    assert.deepEqual(await fixture.db.all('PRAGMA foreign_key_check'), []);
    assert.deepEqual(await fixture.db.get('PRAGMA integrity_check'), { integrity_check: 'ok' });
    t.diagnostic(`HTTP: 30 gravacoes + 30 leituras durante disputa de 12 jobs; maior par de respostas: ${Math.ceil(Math.max(...latencies))} ms.`);

    await fixture.db.exec('CREATE TABLE contention(value TEXT)');
    const holder = startProcess(scope, fixture.db.databasePath, 'hold');
    await holder.wait('ready');
    // WAL permite leitura web mesmo enquanto outro processo mantem a escrita aberta.
    assert.equal((await web.request('/schedules')).status, 200);
    const started = performance.now();
    let finished = false;
    const waitingWrite = web.request('/settings/update', { 'scripts.max_execution_time': '4500' }).then((result) => {
        finished = true;
        return result;
    });
    await delay(200);
    assert.equal(finished, false);
    holder.send();
    assert.equal((await waitingWrite).status, 302);
    await holder.wait('done');
    assert.equal(await holder.exited, 0);
    assert.ok(performance.now() - started < 5000);
    assert.equal((await fixture.db.get('SELECT value FROM settings WHERE key = ?', ['scripts.max_execution_time'])).value, '4500');

    // Executa tambem o entrypoint real do worker, agora sem jobs vencidos e SMTP desabilitado.
    const actualWorker = await promisify(execFile)(process.execPath, [
        '--require', path.resolve(__dirname, '../test-support/isolatedDatabase.js'),
        path.resolve(__dirname, '../scripts-js/schedule-worker.js')
    ], { env: { ...process.env, PSPANEL_TEST_DATABASE_PATH: fixture.db.databasePath }, timeout: 15000 });
    assert.match(actualWorker.stdout, /Nenhum agendamento vencido/);
    assert.match(actualWorker.stdout, /Resumo diario de agendamentos desabilitado/);
    const removedId = (await fixture.db.get('SELECT id FROM schedules LIMIT 1')).id;
    assert.equal((await web.request(`/schedules/${removedId}/delete`, {})).status, 302);
    assert.equal((await fixture.db.get('SELECT COUNT(*) AS n FROM schedules')).n, 11);
});
