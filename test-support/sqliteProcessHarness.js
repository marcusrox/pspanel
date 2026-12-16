const { fork } = require('node:child_process');
const path = require('node:path');

function startProcess(t, file, mode) {
    const messages = [];
    const waiters = [];
    let stderr = '';
    const child = fork(path.join(__dirname, 'sqliteProcess.js'), [mode], {
        env: { ...process.env, PSPANEL_TEST_DATABASE_PATH: file },
        stdio: ['ignore', 'ignore', 'pipe', 'ipc']
    });
    const exited = new Promise((resolve) => child.once('exit', (code) => resolve(code)));
    child.stderr.on('data', (chunk) => { stderr += chunk; });
    child.on('message', (message) => {
        messages.push(message);
        for (const waiter of [...waiters]) {
            if (waiter.type === message.type || message.type === 'failure') {
                waiters.splice(waiters.indexOf(waiter), 1);
                clearTimeout(waiter.timer);
                if (message.type === 'failure') waiter.reject(new Error(message.message));
                else waiter.resolve(message);
            }
        }
    });
    t.after(async () => {
        if (child.exitCode === null) child.kill();
        await exited;
    });
    return {
        child, messages, exited,
        send: () => child.send('continue'),
        wait(type) {
            const existing = messages.find((message) => message.type === type || message.type === 'failure');
            if (existing) return existing.type === 'failure' ? Promise.reject(new Error(existing.message)) : Promise.resolve(existing);
            return new Promise((resolve, reject) => {
                const waiter = { type, resolve, reject };
                waiter.timer = setTimeout(() => reject(new Error(`Timeout de teste em ${mode}/${type}: ${stderr}`)), 15000);
                waiters.push(waiter);
            });
        }
    };
}

function createCleanupScope(t) {
    const cleanups = [];
    t.after(async () => {
        const errors = [];
        for (const cleanup of cleanups.reverse()) {
            try { await cleanup(); } catch (error) { errors.push(error); }
        }
        if (errors.length) throw new AggregateError(errors, 'Falha ao limpar fixtures isoladas.');
    });
    return { after: (cleanup) => cleanups.push(cleanup) };
}

module.exports = { startProcess, createCleanupScope };
