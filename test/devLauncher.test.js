const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { EventEmitter } = require('node:events');
const { PassThrough } = require('node:stream');

const root = path.join(__dirname, '..');
const launcherSource = fs.readFileSync(path.join(root, 'scripts-js/dev.js'), 'utf8');
const appSource = fs.readFileSync(path.join(root, 'app.js'), 'utf8');

// Processos, navegador, banco e servidor sao simulados: nenhum socket e aberto.
function launch(env = {}) {
    const calls = [];
    const messages = [];
    const errors = [];
    const nodemon = new EventEmitter();
    nodemon.stdout = new PassThrough();
    const fakeProcess = {
        env, platform: 'win32', execPath: 'node.exe',
        exit(code) { throw new Error(`EXIT:${code}`); }
    };
    const fakeRequire = (name) => {
        if (name === 'crypto') return { randomUUID: () => 'instancia-ficticia-unica' };
        if (name === 'readline') return require('node:readline');
        if (name === 'child_process') return {
            spawn(command, args, options) {
                calls.push({ command, args: Array.from(args), options });
                if (calls.length === 1) return nodemon;
                const browser = new EventEmitter();
                browser.unref = () => {};
                return browser;
            }
        };
        throw new Error(`Dependencia nao permitida no teste: ${name}`);
    };
    fakeRequire.resolve = () => 'nodemon-ficticio.js';
    vm.runInNewContext(launcherSource, {
        require: fakeRequire, process: fakeProcess,
        console: { log: message => messages.push(message), error: message => errors.push(message) }
    }, { filename: 'scripts-js/dev.js' });
    return { calls, messages, errors, nodemon, process: fakeProcess };
}

test('dev usa 3100 explicitamente e aguarda confirmacao exclusiva do app', () => {
    const state = launch();
    assert.equal(state.calls.length, 1);
    assert.equal(state.calls[0].options.env.PORT, '3100');
    assert.equal(state.calls[0].options.env.NODE_ENV, 'development');
    assert.equal(state.calls[0].options.env.DEV_AUTO_LOGIN_LOCAL, 'true');
    assert.equal(state.calls[0].options.env.PSPANEL_DEV_INSTANCE_ID, 'instancia-ficticia-unica');
    state.nodemon.stdout.write('Servidor rodando na porta 3100\n');
    state.nodemon.stdout.write('PSPANEL_DEV_READY:outra-instancia:3100\n');
    state.nodemon.stdout.write('PSPANEL_DEV_READY:instancia-ficticia-unica:3101\n');
    assert.equal(state.calls.length, 1);
    // stdout pode entregar a mesma linha em varios fragmentos.
    state.nodemon.stdout.write('PSPANEL_DEV_READY:instancia-ficticia-');
    assert.equal(state.calls.length, 1);
    state.nodemon.stdout.write('unica:3100\n');
    assert.equal(state.calls.length, 2);
    assert.equal(state.calls[1].args.at(-1), 'http://localhost:3100/dev-login');
    state.nodemon.stdout.write('PSPANEL_DEV_READY:instancia-ficticia-unica:3100\n');
    assert.equal(state.calls.length, 2, 'reinicio do nodemon nao abre outra aba');
    state.nodemon.stdout.end();
});

test('dev respeita PORT do terminal e rejeita configuracao invalida antes de iniciar', () => {
    const state = launch({ PORT: '3102' });
    assert.equal(state.calls[0].options.env.PORT, '3102');
    state.nodemon.stdout.write('PSPANEL_DEV_READY:instancia-ficticia-unica:3102\n');
    assert.equal(state.calls[1].args.at(-1), 'http://localhost:3102/dev-login');
    state.nodemon.stdout.end();
    for (const port of ['abc', '0', '-1', '65536', '3100.5', ' ']) {
        assert.throws(() => launch({ PORT: port }), /EXIT:1/);
    }
});

test('falha ou encerramento do nodemon nao abre navegador nem aciona outro processo', () => {
    for (const event of ['error', 'exit']) {
        const state = launch();
        state.nodemon.emit(event, event === 'error' ? new Error('Falha ficticia') : 1);
        state.nodemon.stdout.write('PSPANEL_DEV_READY:instancia-ficticia-unica:3100\n');
        assert.equal(state.calls.length, 1);
        assert.equal(state.process.exitCode, 1);
        state.nodemon.stdout.end();
    }
});

async function bootstrap(environment = {}) {
    const messages = [];
    const errors = [];
    const exits = [];
    const server = new EventEmitter();
    let listenCallback;
    const app = {
        set() {}, use() {},
        listen(port, callback) {
            assert.equal(port, '3100');
            listenCallback = callback;
            return server;
        }
    };
    const noop = () => {};
    const model = { initialize: async () => {} };
    const fakeRequire = (name) => {
        if (name === 'express') return Object.assign(() => app, { static: () => noop });
        if (name === 'body-parser') return { urlencoded: () => noop, json: () => noop };
        if (name === 'path') return path;
        if (name === 'express-session') return () => noop;
        if (name === 'dotenv') return { config: noop };
        if (name === './src/services/webLogger') return { installConsoleFileLogger: noop };
        if (name === './src/middleware/authMiddleware') return { isAuthenticated: noop };
        if (name === './src/middleware/adminMiddleware') return { isLocalAdmin: noop, isLocalAdministrator: noop };
        if (name.startsWith('./src/models/')) return model;
        if (name.startsWith('./src/routes/')) return noop;
        if (name === './src/config/release') return { version: 'teste' };
        throw new Error(`Dependencia nao permitida no bootstrap: ${name}`);
    };
    vm.runInNewContext(appSource, {
        require: fakeRequire, __dirname: root, module: { exports: {} },
        process: {
            env: { PORT: '3100', NODE_ENV: 'development', PSPANEL_DEV_INSTANCE_ID: 'instancia-ficticia-unica', ...environment },
            exit: code => exits.push(code)
        },
        console: { log: message => messages.push(message), error: message => errors.push(message), warn: noop }
    }, { filename: 'app.js' });
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(typeof listenCallback, 'function', errors.join('\n'));
    return { messages, errors, exits, server, ready: () => listenCallback() };
}

test('app confirma instancia somente depois do listen bem-sucedido em development', async () => {
    const state = await bootstrap();
    assert.equal(state.messages.length, 0);
    state.ready();
    assert.ok(state.messages.includes('PSPANEL_DEV_READY:instancia-ficticia-unica:3100'));
    const production = await bootstrap({ NODE_ENV: 'production' });
    production.ready();
    assert.ok(!production.messages.some(line => line.startsWith('PSPANEL_DEV_READY:')));
});

test('porta ocupada gera erro claro, codigo 1 e nenhuma confirmacao de prontidao', async () => {
    const state = await bootstrap();
    state.server.emit('error', Object.assign(new Error('Erro ficticio'), { code: 'EADDRINUSE' }));
    assert.match(state.errors[0], /porta 3100 ja esta em uso/);
    assert.deepEqual(state.exits, [1]);
    assert.equal(state.messages.length, 0);
});
