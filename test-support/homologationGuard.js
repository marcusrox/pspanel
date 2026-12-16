// Preload exclusivo da homologacao: impede integracoes externas com dados copiados.
require('dotenv').config = () => ({ parsed: {} });
require('nodemailer').createTransport = () => { throw new Error('SMTP bloqueado na homologacao.'); };
const processes = require('node:child_process');
const path = require('node:path');
for (const method of ['spawn', 'spawnSync', 'execFile', 'execFileSync']) {
    const original = processes[method];
    processes[method] = function (executable, ...args) {
        if (path.resolve(String(executable)).toLowerCase() !== process.execPath.toLowerCase()) {
            throw new Error('Processo externo bloqueado na homologacao.');
        }
        return original.call(this, executable, ...args);
    };
}
for (const method of ['exec', 'execSync']) {
    processes[method] = () => { throw new Error('Shell bloqueado na homologacao.'); };
}
const net = require('node:net');
const connect = net.Socket.prototype.connect;
net.Socket.prototype.connect = function (...args) {
    const options = typeof args[0] === 'object' ? args[0] : { host: typeof args[1] === 'string' ? args[1] : 'localhost' };
    if (options.path || !['127.0.0.1', '::1', 'localhost'].includes(options.host || 'localhost')) {
        throw new Error('Conexao externa bloqueada na homologacao.');
    }
    return connect.apply(this, args);
};
