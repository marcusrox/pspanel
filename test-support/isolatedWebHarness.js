const net = require('node:net');
const path = require('node:path');
const { fork } = require('node:child_process');
const { randomUUID } = require('node:crypto');

async function availablePort() {
    for (let port = 3100; port < 3200; port++) {
        const server = net.createServer();
        const free = await new Promise((resolve) => {
            server.once('error', () => resolve(false));
            server.listen(port, '127.0.0.1', () => server.close(() => resolve(true)));
        });
        if (free) return port;
    }
    throw new Error('Nenhuma porta de validacao disponivel entre 3100 e 3199.');
}

async function startWeb(t, databasePath) {
    const port = await availablePort();
    const instanceId = randomUUID();
    const child = fork(path.join(__dirname, 'isolatedWeb.js'), [], {
        env: { ...process.env, PORT: String(port), PSPANEL_TEST_DATABASE_PATH: databasePath,
            PSPANEL_DEV_INSTANCE_ID: 'isolated-native-sqlite', PSPANEL_TEST_INSTANCE: instanceId },
        stdio: ['ignore', 'pipe', 'pipe', 'ipc']
    });
    const exited = new Promise((resolve) => child.once('exit', resolve));
    t.after(async () => {
        if (child.exitCode === null) child.kill();
        await exited;
    });
    let output = '';
    let stderr = '';
    child.stderr.on('data', (chunk) => { stderr += chunk; });
    await new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error(`Servidor isolado indisponivel: ${stderr}`)), 15000);
        child.once('exit', (code) => { clearTimeout(timer); reject(new Error(`Servidor encerrou: ${code}; ${stderr}`)); });
        child.stdout.on('data', (chunk) => {
            output += chunk;
            if (output.includes(`PSPANEL_DEV_READY:isolated-native-sqlite:${port}`)) {
                clearTimeout(timer);
                resolve();
            }
        });
    });
    let cookie = '';
    return {
        child, port,
        diagnostics: () => output + '\n' + stderr,
        async request(route, body) {
            const response = await fetch(`http://127.0.0.1:${port}${route}`, {
                method: body ? 'POST' : 'GET', redirect: 'manual',
                headers: { ...(cookie ? { Cookie: cookie } : {}), ...(body ? { 'Content-Type': 'application/x-www-form-urlencoded' } : {}) },
                body: body ? new URLSearchParams(body) : undefined,
                signal: AbortSignal.timeout(12000)
            });
            if (response.headers.get('X-PSPanel-Isolated-Test') !== instanceId) {
                throw new Error('Resposta de instancia diferente; nenhum formulario sera enviado.');
            }
            const setCookie = response.headers.getSetCookie();
            if (setCookie.length) cookie = setCookie[0].split(';')[0];
            return { status: response.status, location: response.headers.get('location'), text: await response.text() };
        }
    };
}

module.exports = { startWeb };
