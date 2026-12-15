const { randomUUID } = require('crypto');
const readline = require('readline');
const { spawn } = require('child_process');

const port = Number(process.env.PORT || 3100);
if (!Number.isInteger(port) || port < 1 || port > 65535) {
    console.error('PORT deve ser um numero inteiro entre 1 e 65535.');
    process.exit(1);
}
const instanceId = randomUUID();
const baseUrl = `http://localhost:${port}`;
const devLoginUrl = `${baseUrl}/dev-login`;
const nodemonPath = require.resolve('nodemon/bin/nodemon.js');

const nodemon = spawn(process.execPath, [nodemonPath, 'app.js'], {
    env: {
        ...process.env,
        PORT: String(port),
        NODE_ENV: 'development',
        DEV_AUTO_LOGIN_LOCAL: 'true',
        PSPANEL_DEV_INSTANCE_ID: instanceId
    },
    stdio: ['inherit', 'pipe', 'inherit']
});

let browserOpened = false;
let stopped = false;

function openBrowser() {
    let command;
    let args;

    if (process.platform === 'win32') {
        command = 'cmd.exe';
        args = ['/c', 'start', '', devLoginUrl];
    } else if (process.platform === 'darwin') {
        command = 'open';
        args = [devLoginUrl];
    } else {
        command = 'xdg-open';
        args = [devLoginUrl];
    }

    const browser = spawn(command, args, {
        detached: true,
        stdio: 'ignore'
    });

    browser.on('error', (error) => {
        console.error(`Nao foi possivel abrir o navegador automaticamente: ${error.message}`);
        console.log(`Acesse manualmente: ${devLoginUrl}`);
    });

    browser.unref();
}

// A confirmacao vem do app iniciado por este lancador, apos o listen.
// Nao consultar /login: outro processo na mesma porta poderia responder.
const output = readline.createInterface({ input: nodemon.stdout });
output.on('line', (line) => {
    if (line === `PSPANEL_DEV_READY:${instanceId}:${port}`) {
        if (!browserOpened && !stopped) {
            browserOpened = true;
            openBrowser();
        }
        return;
    }
    console.log(line);
});

nodemon.on('error', (error) => {
    stopped = true;
    console.error(`Erro ao iniciar o ambiente de desenvolvimento: ${error.message}`);
    process.exitCode = 1;
});

nodemon.on('exit', (code) => {
    stopped = true;
    process.exitCode = code ?? 1;
});
