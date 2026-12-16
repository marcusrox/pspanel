// Execucao manual: node test-support/homologateDatabaseCopy.js <snapshot-local> <diretorio-local-restrito>
require('./homologationGuard');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { createHash } = require('node:crypto');
const { DatabaseSync, backup } = require('node:sqlite');
const { execFile } = require('node:child_process');
const { setTimeout: delay } = require('node:timers/promises');
const { startWeb } = require('./isolatedWebHarness');
const { startProcess } = require('./sqliteProcessHarness');

function inspect(file) {
    const db = new DatabaseSync(file, { readOnly: true });
    try {
        assert.equal(db.prepare('PRAGMA integrity_check').get().integrity_check, 'ok');
        assert.equal(db.prepare('PRAGMA foreign_key_check').all().length, 0);
        const tables = {};
        for (const { name } of db.prepare("SELECT name FROM sqlite_schema WHERE type='table' ORDER BY name").all()) {
            const hash = createHash('sha256');
            let count = 0;
            for (const row of db.prepare(`SELECT * FROM "${name.replaceAll('"', '""')}" ORDER BY rowid`).iterate()) {
                hash.update(JSON.stringify(row));
                count++;
            }
            tables[name] = { count, digest: hash.digest('hex') };
        }
        return tables;
    } finally { db.close(); }
}

async function main() {
    const [snapshot, directory] = process.argv.slice(2).map((value) => path.resolve(value));
    assert.ok(snapshot && directory && fs.existsSync(snapshot));
    const working = path.join(directory, 'working.sqlite');
    assert.notEqual(snapshot, working);
    assert.ok(!fs.existsSync(working), 'A copia de trabalho deve ser nova.');
    const baselineHash = createHash('sha256').update(fs.readFileSync(snapshot)).digest('hex');
    const baseline = inspect(snapshot);
    fs.copyFileSync(snapshot, working);
    fs.chmodSync(working, 0o600);
    process.env.PSPANEL_TEST_DATABASE_PATH = working;
    // NODE_OPTIONS e herdado por web/workers, mantendo as barreiras em cada processo.
    process.env.NODE_OPTIONS = `--require "${path.join(__dirname, 'homologationGuard.js').replaceAll('\\', '/')}"`;
    require('./isolatedDatabase');
    const database = require('../src/database/connection');
    const cleanups = [() => database.close()];
    const scope = { after: (cleanup) => cleanups.push(cleanup) };
    const report = { runtime: process.version, snapshotBytes: fs.statSync(snapshot).size,
        originalRows: Object.fromEntries(Object.entries(baseline).map(([name, data]) => [name, data.count])) };
    try {
        await require('../src/database/schema').initialize();
        assert.deepEqual(inspect(working), baseline, 'Inicializacao deve preservar todos os registros.');
        report.initializationPreservedAllRows = true;
        // Somente a copia descartavel recebe alteracoes de seguranca.
        await database.run('UPDATE schedules SET enabled = 0, worker_lock_until = NULL');
        await database.run("UPDATE settings SET value = '0' WHERE key = 'email.daily_summary_enabled'");
        await database.run("UPDATE settings SET value = '' WHERE key = 'email.daily_summary_recipient'");
        const web = await startWeb(scope, working);
        assert.equal((await web.request('/schedules')).status, 302);
        assert.match((await web.request('/login', { username: 'invalid', password: 'synthetic', loginType: 'local' })).text, /Credenciais locais inválidas/);
        assert.equal((await web.request('/dev-login')).status, 302);
        const timings = {};
        for (const route of ['/', '/settings', '/schedules', '/schedules/audit', '/schedules/new', '/history', '/documentation', '/documentation/view/readme', '/users', '/data-environment']) {
            const started = performance.now();
            assert.equal((await web.request(route)).status, 200, `Falha na rota ${route}`);
            timings[route] = Math.ceil(performance.now() - started);
        }
        report.pagesMilliseconds = timings;
        const previousId = (await database.get('SELECT COALESCE(MAX(id),0) AS id FROM schedules')).id;
        for (let i = 0; i < 12; i++) {
            assert.equal((await web.request('/schedules', { script_name: 'Test-Simple.ps1', schedule_type: 'once',
                next_run_at: '2099-01-01T10:00', 'paramValues[Name]': `Homologacao sintetica ${i}` })).location, '/schedules');
        }
        assert.equal((await database.get('SELECT COUNT(*) AS n FROM schedules WHERE id > ?', [previousId])).n, 12);
        await database.run('UPDATE schedules SET enabled = 1, next_run_at = ? WHERE id > ?', ['2000-01-01T00:00:00.000Z', previousId]);
        const workers = [startProcess(scope, working, 'worker'), startProcess(scope, working, 'worker')];
        await Promise.all(workers.map((worker) => worker.wait('ready')));
        workers.forEach((worker) => worker.send());
        const latencies = [];
        for (let i = 0; i < 30; i++) {
            const started = performance.now();
            assert.equal((await web.request('/settings/update', { 'scripts.max_execution_time': String(4000 + i) })).status, 302);
            assert.equal((await web.request(i % 2 ? '/history' : '/schedules/audit')).status, 200);
            latencies.push(performance.now() - started);
        }
        const results = (await Promise.all(workers.map((worker) => worker.wait('done')))).flatMap((entry) => entry.results);
        assert.deepEqual(await Promise.all(workers.map((worker) => worker.exited)), [0, 0]);
        assert.equal(results.length, 12);
        assert.ok(results.every((result) => result.ok));
        assert.equal(workers.flatMap((worker) => worker.messages).filter((message) => message.type === 'execution').length, 12);
        assert.equal((await database.get('SELECT COUNT(*) AS n FROM script_history')).n, baseline.script_history.count + 12);
        assert.equal((await database.get('SELECT COUNT(*) AS n FROM schedules WHERE enabled <> 0 OR worker_lock_until IS NOT NULL')).n, 0);
        assert.equal((await database.get('SELECT value FROM settings WHERE key = ?', ['scripts.max_execution_time'])).value, '4029');
        report.concurrency = { workers: 2, syntheticJobs: 12, duplicateExecutions: 0, httpReads: 30, httpWrites: 30,
            maximumHttpPairMilliseconds: Math.ceil(Math.max(...latencies)) };
        await database.exec('CREATE TABLE contention(value TEXT)');
        const holder = startProcess(scope, working, 'hold');
        await holder.wait('ready');
        assert.equal((await web.request('/history')).status, 200);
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
        assert.equal((await database.get('SELECT value FROM settings WHERE key = ?', ['scripts.max_execution_time'])).value, '4500');
        report.writeWaitMilliseconds = Math.ceil(performance.now() - started);
        assert.ok(report.writeWaitMilliseconds < 5000);
        const actualWorker = await new Promise((resolve, reject) => execFile(process.execPath,
            ['--require', path.join(__dirname, 'isolatedDatabase.js'), path.resolve(__dirname, '../scripts-js/schedule-worker.js')],
            { env: process.env, timeout: 15000 }, (error, stdout) => error ? reject(error) : resolve({ stdout })));
        assert.match(actualWorker.stdout, /Nenhum agendamento vencido/);
        assert.match(actualWorker.stdout, /Resumo diario de agendamentos desabilitado/);
        report.realWorkerEntrypoint = true;
        const syntheticId = (await database.get('SELECT id FROM schedules WHERE id > ? LIMIT 1', [previousId])).id;
        assert.equal((await web.request(`/schedules/${syntheticId}/delete`, {})).status, 302);
        assert.equal((await database.get('SELECT COUNT(*) AS n FROM schedules WHERE id > ?', [previousId])).n, 11);
        const finalState = inspect(working);
        const restored = path.join(directory, 'restored.sqlite');
        await backup(database.db, restored);
        assert.deepEqual(inspect(restored), finalState);
        report.backupRestorePreservedAllRows = true;
        assert.equal(createHash('sha256').update(fs.readFileSync(snapshot)).digest('hex'), baselineHash);
        report.snapshotUnchanged = true;
        report.integrity = 'ok';
        report.foreignKeyViolations = 0;
        fs.writeFileSync(path.join(directory, 'result.json'), JSON.stringify(report, null, 2));
        console.log(JSON.stringify(report, null, 2));
    } finally {
        for (const cleanup of cleanups.reverse()) await cleanup();
    }
}

main().catch((error) => {
    // Nao imprimir resultados SQL, HTML, diagnosticos da app ou valores de producao.
    const missing = error.message.match(/Cannot find module '([^'\r\n]+)'/);
    console.error(JSON.stringify({ failed: true, code: error.code || error.name, missingModule: missing?.[1],
        frames: error.stack?.split('\n').filter((line) => /^\s+at /.test(line)).slice(0, 6) }));
    process.exitCode = 1;
});
