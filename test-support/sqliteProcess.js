require('./isolatedDatabase');
const { once } = require('node:events');
const { setTimeout: delay } = require('node:timers/promises');
const database = require('../src/database/connection');
const schema = require('../src/database/schema');

async function main() {
    const mode = process.argv[2];
    if (mode === 'migrate') {
        process.send({ type: 'ready' });
        await once(process, 'message');
        await schema.initialize();
        process.send({ type: 'done', migrations: (await database.get('SELECT COUNT(*) AS n FROM schema_migrations')).n });
    } else if (mode === 'hold') {
        await database.configure();
        await database.run('BEGIN IMMEDIATE');
        await database.run('INSERT INTO contention (value) VALUES (?)', ['holder']);
        process.send({ type: 'ready' });
        await once(process, 'message');
        await database.run('COMMIT');
        process.send({ type: 'done' });
    } else if (mode === 'write') {
        await database.configure();
        process.send({ type: 'ready' });
        await once(process, 'message');
        await database.run('INSERT INTO contention (value) VALUES (?)', ['writer']);
        process.send({ type: 'done' });
    } else if (mode === 'worker') {
        const Schedule = require('../src/models/Schedule');
        await Schedule.initialize();
        process.send({ type: 'ready' });
        await once(process, 'message');
        const results = await Schedule.executeDueJobs(pathRoot(), {
            executeProcess: async () => {
                process.send({ type: 'execution' });
                await delay(100);
                return { code: 0, stdout: 'Execucao sintetica', stderr: '' };
            }
        });
        process.send({ type: 'done', results });
    } else throw new Error('Modo de teste invalido.');
    await database.close();
    process.disconnect();
}

function pathRoot() { return require('node:path').resolve(__dirname, '..'); }

main().catch((error) => {
    process.send({ type: 'failure', message: error.stack });
    process.exitCode = 1;
    try { database.db.close(); } catch {}
    process.disconnect();
});
