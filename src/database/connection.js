const { createConnection } = require('./sqliteConnection');
const path = require('path');
const fs = require('fs');

const databaseDir = path.join(__dirname, '../../database');
const databasePath = path.join(databaseDir, 'pspanel.sqlite');

if (!fs.existsSync(databaseDir)) {
    fs.mkdirSync(databaseDir, { recursive: true });
}

module.exports = createConnection(databasePath);
