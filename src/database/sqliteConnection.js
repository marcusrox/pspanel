const { DatabaseSync } = require('node:sqlite');
const path = require('path');
const { setTimeout: delay } = require('node:timers/promises');

function normalizeValue(value) {
    if (value === undefined) return null;
    if (typeof value === 'boolean') return value ? 1 : 0;
    return value;
}

function normalizeRow(row) {
    if (row === undefined) return undefined;
    return Object.fromEntries(Object.entries(row).map(([key, value]) => [
        key, value instanceof Uint8Array ? Buffer.from(value) : value
    ]));
}

function createConnection(databasePath, { timeout = 5000 } = {}) {
    if (!Number.isInteger(timeout) || timeout < 0 || timeout > 60000) {
        throw new Error('Timeout SQLite deve ser um inteiro entre 0 e 60000 ms.');
    }
    const db = new DatabaseSync(databasePath, { timeout, enableForeignKeyConstraints: false });

    function execute(sql, params, method) {
        const statement = db.prepare(sql);
        if (Array.isArray(params)) return statement[method](...params.map(normalizeValue));
        const named = Object.fromEntries(Object.entries(params).map(([key, value]) => [key, normalizeValue(value)]));
        return statement[method](named);
    }

    return {
        db,
        databasePath,
        databaseDir: path.dirname(databasePath),
        async run(sql, params = []) {
            const result = execute(sql, params, 'run');
            return { lastID: Number(result.lastInsertRowid), changes: Number(result.changes) };
        },
        async get(sql, params = []) {
            return normalizeRow(execute(sql, params, 'get'));
        },
        async all(sql, params = []) {
            return execute(sql, params, 'all').map(normalizeRow);
        },
        async exec(sql) {
            db.exec(sql);
        },
        async configure() {
            db.exec(`
                PRAGMA foreign_keys = ON;
                PRAGMA busy_timeout = ${timeout};
            `);
            // A mudanca de journal pode recusar o lock sem respeitar busy_timeout.
            const deadline = Date.now() + timeout;
            while (true) {
                try {
                    db.exec('PRAGMA journal_mode = WAL;');
                    break;
                } catch (error) {
                    const sqliteCode = Number(error.errcode) & 255;
                    if (![5, 6].includes(sqliteCode) || Date.now() >= deadline) throw error;
                    await delay(Math.min(25, deadline - Date.now()));
                }
            }
        },
        async close() {
            db.close();
        }
    };
}

module.exports = { createConnection };
