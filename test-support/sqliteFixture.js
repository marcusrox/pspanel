const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { createConnection } = require('../src/database/sqliteConnection');

function createDatabase() {
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'pspanel-sqlite-test-'));
    const db = createConnection(path.join(directory, 'test.sqlite'));
    return {
        db,
        async close() {
            await db.close();
            fs.rmSync(directory, { recursive: true, force: true });
        }
    };
}

module.exports = { createDatabase };
