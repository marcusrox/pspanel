require('./isolatedDatabase');
// A validacao nunca carrega .env ou grava logs reais do projeto.
require('dotenv').config = () => ({ parsed: {} });
require('../src/services/webLogger').installConsoleFileLogger = () => {};
const express = require('express');
const originalListen = express.application.listen;
express.application.listen = function (port, callback) {
    // Usa o mesmo bind do probe. Express 5 tambem chama o callback em EADDRINUSE.
    return originalListen.call(this, port, '127.0.0.1', (error) => {
        if (!error) callback();
    });
};
const originalHandle = express.application.handle;
express.application.handle = function (request, response, next) {
    response.setHeader('X-PSPanel-Isolated-Test', process.env.PSPANEL_TEST_INSTANCE);
    return originalHandle.call(this, request, response, next);
};
process.env.NODE_ENV = 'development';
process.env.DEV_AUTO_LOGIN_LOCAL = 'true';
process.env.SESSION_COOKIE_SECURE = 'false';
process.env.SESSION_SECRET = 'synthetic-session-secret-for-isolated-tests';
process.env.ADMIN_USER = 'isolated-admin';
process.env.ADMIN_PASSWORD = 'synthetic-test-only';
require('../app');
