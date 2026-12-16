// Preload exclusivo de testes: evita carregar a conexao padrao e qualquer banco real.
const path = require('node:path');
const { createConnection } = require('../src/database/sqliteConnection');

const file = process.env.PSPANEL_TEST_DATABASE_PATH;
if (!file || !path.isAbsolute(file)) throw new Error('Banco temporario absoluto obrigatorio para testes isolados.');
const id = require.resolve('../src/database/connection');
require.cache[id] = { id, filename: id, loaded: true, exports: createConnection(file) };

// Web e worker de teste tambem devem ignorar a configuracao SMTP local.
const emailConfig = require('../src/services/emailConfigService');
emailConfig.loadEmailConfig = async () => null;
emailConfig.saveEmailConfig = async () => { throw new Error('Configuracao SMTP bloqueada no teste isolado.'); };
