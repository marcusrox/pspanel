const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const tls = require('node:tls');
const { once } = require('node:events');
const nodemailer = require('nodemailer');
const { sendMail } = require('../src/services/emailService');

// Certificado e chave sinteticos, exclusivos do receptor local. Nunca usar em producao.
const fixtures = path.join(__dirname, '../test-support/fixtures/smtp');
const cert = fs.readFileSync(path.join(fixtures, 'localhost-test-cert.pem'), 'utf8');
const key = fs.readFileSync(path.join(fixtures, 'localhost-test-key.pem'), 'utf8');

async function createReceiver(t, { implicitTls = false, rejectAuthentication = false } = {}) {
    const messages = [];
    const sockets = new Set();
    const commands = [];
    const secureContext = tls.createSecureContext({ cert, key });
    function accept(socket, encrypted, greeting = true) {
        sockets.add(socket);
        socket.on('error', () => {});
        socket.on('close', () => sockets.delete(socket));
        if (greeting) socket.write('220 localhost test receiver\r\n');
        let buffer = '';
        let data = null;
        function read(chunk) {
            buffer += chunk.toString();
            let end;
            while ((end = buffer.indexOf('\r\n')) >= 0) {
                const line = buffer.slice(0, end);
                buffer = buffer.slice(end + 2);
                if (data !== null) {
                    if (line === '.') {
                        messages.push(data.join('\r\n'));
                        data = null;
                        socket.write('250 message accepted locally\r\n');
                    } else data.push(line);
                    continue;
                }
                const command = line.split(' ')[0].toUpperCase();
                commands.push({ command, encrypted });
                if (command === 'EHLO' || command === 'HELO') {
                    socket.write('250-localhost\r\n' + (!encrypted ? '250-STARTTLS\r\n' : '') + '250 AUTH PLAIN\r\n');
                } else if (command === 'STARTTLS') {
                    socket.removeListener('data', read);
                    socket.write('220 ready for TLS\r\n');
                    accept(new tls.TLSSocket(socket, { isServer: true, secureContext }), true, false);
                    return;
                } else if (command === 'AUTH') {
                    socket.write(rejectAuthentication ? '535 invalid test credentials\r\n' : '235 authenticated\r\n');
                } else if (command === 'DATA') {
                    data = [];
                    socket.write('354 send message\r\n');
                } else if (command === 'QUIT') {
                    socket.end('221 goodbye\r\n');
                } else socket.write('250 OK\r\n');
            }
        }
        socket.on('data', read);
    }
    const server = implicitTls
        ? tls.createServer({ cert, key }, (socket) => accept(socket, true))
        : net.createServer((socket) => accept(socket, false));
    server.on('tlsClientError', () => {});
    server.listen(0, '127.0.0.1');
    await once(server, 'listening');
    t.after(async () => {
        sockets.forEach((socket) => socket.destroy());
        await new Promise((resolve) => server.close(resolve));
    });
    return { port: server.address().port, messages, commands };
}

// Redireciona somente host/porta para loopback; preserva as opcoes TLS reais do service.
function routeToReceiver(t, receiver, trustCertificate = true) {
    const original = nodemailer.createTransport;
    const options = [];
    nodemailer.createTransport = (config) => {
        options.push(config);
        return original({ ...config, host: '127.0.0.1', port: receiver.port,
            tls: { ...config.tls, ...(trustCertificate ? { ca: cert } : {}) } });
    };
    t.after(() => { nodemailer.createTransport = original; });
    return options;
}

const config = { host: 'smtp.example.invalid', port: 587, username: 'test-user', password: 'test-only',
    fromAddress: 'sender@example.com', fromName: 'PS Panel Teste' };
const message = { to: 'recipient@example.com', subject: 'Resumo de teste',
    text: 'Resumo em texto.', html: '<p>Resumo em HTML.</p>' };

for (const port of [465, 587]) {
    test(`emailService envia por ${port === 465 ? 'TLS direto' : 'STARTTLS'} para receptor local`, { timeout: 15000 }, async (t) => {
        const receiver = await createReceiver(t, { implicitTls: port === 465 });
        const options = routeToReceiver(t, receiver);
        const result = await sendMail({ ...config, port }, message);
        assert.deepEqual(result.accepted, ['recipient@example.com']);
        assert.equal(receiver.messages.length, 1);
        assert.match(receiver.messages[0], /Subject: Resumo de teste/);
        assert.match(receiver.messages[0], /multipart\/alternative/);
        assert.match(receiver.messages[0], /Resumo em texto\./);
        assert.match(receiver.messages[0], /Resumo em HTML\./);
        assert.equal(options[0].secure, port === 465);
        assert.equal(options[0].requireTLS, port === 587);
        assert.equal(options[0].tls.minVersion, 'TLSv1.2');
        assert.ok(receiver.commands.some((entry) => entry.command === 'AUTH' && entry.encrypted));
        assert.ok(receiver.commands.filter((entry) => ['AUTH', 'DATA'].includes(entry.command)).every((entry) => entry.encrypted));
    });
}

test('emailService propaga rejeicao SMTP e nao registra mensagem como enviada', { timeout: 15000 }, async (t) => {
    const receiver = await createReceiver(t, { rejectAuthentication: true });
    routeToReceiver(t, receiver);
    await assert.rejects(sendMail(config, message), { code: 'EAUTH' });
    assert.equal(receiver.messages.length, 0);
});

test('emailService rejeita certificado nao confiavel sem transmitir credenciais', { timeout: 15000 }, async (t) => {
    const receiver = await createReceiver(t, { implicitTls: true });
    routeToReceiver(t, receiver, false);
    await assert.rejects(sendMail({ ...config, port: 465 }, message), /certificate|self.signed/i);
    assert.equal(receiver.messages.length, 0);
    assert.ok(!receiver.commands.some((entry) => entry.command === 'AUTH'));
});
