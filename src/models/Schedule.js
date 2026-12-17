const path = require('path');
const fs = require('fs');
const { spawn } = require('child_process');
const History = require('./History');
const database = require('../database/connection');
const schema = require('../database/schema');
const {
    getPowerShellExecutable,
    buildPowerShellCommandArgs,
    isPowerShellExecutionSuccessful
} = require('../services/powerShellRunner');
const {
    SCHEDULE_TYPES,
    getNextOccurrence
} = require('../services/scheduleRecurrence');
const {
    parseScriptParametersFromContent,
    getMissingRequiredParameters,
    parseRawNamedParameters,
    tokenizePowerShellArgs
} = require('../services/powerShellParameters');
const {
    DISABLED_NEXT_RUN_AT,
    loadScheduleRetryPolicy,
    buildScheduleFailureState
} = require('../services/scheduleRetryPolicy');

const SCHEDULE_RUN_USERNAME = 'Agendamento (worker)';
const LOCK_MS = 30 * 60 * 1000;
const STALE_LOCK_MS = 2 * 60 * 60 * 1000;
const OUTPUT_MAX = 8000;

function nowIso() {
    return new Date().toISOString();
}

function normalizeAuditContext(context) {
    if (typeof context === 'string') {
        return { username: context, userId: null, authType: null, clientIp: null };
    }

    const safeContext = context || {};
    const userId = Number(safeContext.userId);
    return {
        username: safeContext.username || null,
        userId: Number.isInteger(userId) && userId > 0 ? userId : null,
        authType: safeContext.authType || null,
        clientIp: safeContext.clientIp || null
    };
}

function safeScheduleSnapshot(row) {
    if (!row) return null;
    return {
        id: row.id,
        script_name: row.script_name,
        enabled: !!row.enabled,
        next_run_at: row.next_run_at,
        schedule_type: row.schedule_type,
        cron_expression: row.cron_expression || null,
        schedule_timezone: row.schedule_timezone || null,
        retry_attempt_count: Number(row.retry_attempt_count) || 0
    };
}

function buildScheduleUpdateAudit(before, after) {
    const previous = safeScheduleSnapshot(before);
    const current = safeScheduleSnapshot({ ...before, ...after, id: before.id });
    const changedFields = [];

    for (const field of ['script_name', 'enabled', 'next_run_at', 'schedule_type', 'cron_expression', 'schedule_timezone', 'retry_attempt_count']) {
        if ((previous[field] ?? null) !== (current[field] ?? null)) changedFields.push(field);
    }
    if ((before.parameters || null) !== (after.parameters || null)) changedFields.push('parameters');

    return {
        changed_fields: changedFields,
        before: previous,
        after: current,
        parameters_changed: changedFields.includes('parameters')
    };
}

function getAuditScriptName(row) {
    if (!row || row.script_name) return row ? row.script_name : null;
    if (!row.details) return null;

    try {
        const details = JSON.parse(row.details);
        if (details && typeof details.script_name === 'string') return details.script_name;
        if (details && details.snapshot && typeof details.snapshot.script_name === 'string') {
            return details.snapshot.script_name;
        }
    } catch (e) {
        return null;
    }

    return null;
}

function runPowerShell(scriptPath, argList) {
    return new Promise((resolve, reject) => {
        const ps = spawn(getPowerShellExecutable(), buildPowerShellCommandArgs(scriptPath, argList, { executionPolicy: 'Bypass' }));
        let stdout = '';
        let stderr = '';
        ps.stdout.on('data', (d) => { stdout += d.toString('utf8'); });
        ps.stderr.on('data', (d) => { stderr += d.toString('utf8'); });
        ps.on('error', reject);
        ps.on('close', (code) => {
            resolve({ code, stdout, stderr });
        });
    });
}

async function recordHistoryFailure(scriptName, parameters, message, history = History) {
    try {
        const historyId = await history.addEntry(scriptName, parameters || '', SCHEDULE_RUN_USERNAME, {
            executionSource: 'schedule_worker'
        });
        await history.updateEntry(historyId, message, 'error', message);
    } catch (e) {
        console.error('History validation failure:', e);
    }
}

class Schedule {
    static async initialize() {
        await schema.initialize();
    }

    static async appendAudit(scheduleId, action, auditContext, detailsObj, scriptName = null) {
        await Schedule.initialize();
        const context = normalizeAuditContext(auditContext);
        const details = detailsObj == null ? null : JSON.stringify(detailsObj);
        await database.run(
            `INSERT INTO schedule_audit (
                schedule_id, script_name, action, username, details, created_at,
                user_id, auth_type, client_ip
             ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
            [
                scheduleId,
                scriptName || null,
                action,
                context.username,
                details,
                nowIso(),
                context.userId,
                context.authType,
                context.clientIp
            ]
        );
    }

    static async findAll() {
        await Schedule.initialize();
        return database.all(`SELECT * FROM schedules ORDER BY enabled DESC, next_run_at ASC`);
    }

    static async findByScriptName(scriptName) {
        await Schedule.initialize();
        return database.all('SELECT id, enabled FROM schedules WHERE script_name = ? COLLATE NOCASE', [scriptName]);
    }

    static async findById(id) {
        await Schedule.initialize();
        return database.get(`SELECT * FROM schedules WHERE id = ?`, [id]);
    }

    static async listAudit(limit = 200, filters = {}) {
        await Schedule.initialize();
        const params = [];
        const where = [];
        const safeLimit = Number.isInteger(Number(limit)) && Number(limit) > 0 ? Number(limit) : 200;
        const scriptName = filters && typeof filters.script_name === 'string' ? filters.script_name.trim() : '';

        if (scriptName) {
            where.push('script_name LIKE ?');
            params.push(`%${scriptName}%`);
        }

        params.push(safeLimit);

        const rows = await database.all(
            `SELECT *
             FROM schedule_audit
             ${where.length ? `WHERE ${where.join(' AND ')}` : ''}
             ORDER BY datetime(created_at) DESC
             LIMIT ?`,
            params
        );

        return rows.map((row) => ({
            ...row,
            script_name: getAuditScriptName(row)
        }));
    }

    static async create({
        script_name,
        parameters,
        enabled,
        next_run_at,
        schedule_type,
        cron_expression,
        schedule_timezone,
        created_by,
        audit_context
    }) {
        const ts = nowIso();
        const en = enabled ? 1 : 0;
        await Schedule.initialize();
        const result = await database.run(
            `INSERT INTO schedules (
                script_name, parameters, enabled, next_run_at, schedule_type,
                cron_expression, schedule_timezone, created_at, updated_at, created_by
             ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
            [
                script_name,
                parameters || null,
                en,
                next_run_at,
                schedule_type,
                cron_expression || null,
                schedule_timezone,
                ts,
                ts,
                created_by || null
            ]
        );
        await Schedule.appendAudit(result.lastID, 'CREATE', audit_context || created_by, {
            script_name,
            schedule_type,
            cron_expression: cron_expression || null,
            schedule_timezone,
            next_run_at,
            enabled: !!en
        }, script_name);
        return result.lastID;
    }

    static async update(id, {
        script_name,
        parameters,
        enabled,
        next_run_at,
        schedule_type,
        cron_expression,
        schedule_timezone
    }, auditContext) {
        const ts = nowIso();
        const en = enabled ? 1 : 0;
        await Schedule.initialize();
        const existing = await Schedule.findById(id);
        const result = await database.run(
            `UPDATE schedules SET
                script_name = ?, parameters = ?, enabled = ?, next_run_at = ?, schedule_type = ?,
                cron_expression = ?, schedule_timezone = ?, retry_attempt_count = 0, updated_at = ?
             WHERE id = ?`,
            [
                script_name,
                parameters || null,
                en,
                next_run_at,
                schedule_type,
                cron_expression || null,
                schedule_timezone,
                ts,
                id
            ]
        );
        await Schedule.appendAudit(id, 'UPDATE', auditContext, buildScheduleUpdateAudit(existing, {
            script_name,
            parameters,
            schedule_type,
            cron_expression: cron_expression || null,
            schedule_timezone,
            next_run_at,
            enabled: !!en,
            retry_attempt_count: 0
        }), script_name);
        return result.changes;
    }

    static async delete(id, auditContext) {
        const row = await Schedule.findById(id);
        const result = await database.run(`DELETE FROM schedules WHERE id = ?`, [id]);
        await Schedule.appendAudit(
            null,
            'DELETE',
            auditContext,
            { deleted_schedule_id: id, snapshot: safeScheduleSnapshot(row) },
            row ? row.script_name : null
        );
        return result.changes;
    }

    static async clearStaleLocks() {
        const threshold = new Date(Date.now() - STALE_LOCK_MS).toISOString();
        await Schedule.initialize();
        await database.run(
            `UPDATE schedules SET worker_lock_until = NULL WHERE worker_lock_until IS NOT NULL AND worker_lock_until < ?`,
            [threshold]
        );
    }

    static async findDueCandidates() {
        await Schedule.initialize();
        const rows = await database.all(`SELECT * FROM schedules WHERE enabled = 1`);
        const now = Date.now();
        return rows.filter((r) => {
            if (r.worker_lock_until && new Date(r.worker_lock_until).getTime() > now) return false;
            return new Date(r.next_run_at).getTime() <= now;
        });
    }

    static async setLock(id, untilIso) {
        await Schedule.initialize();
        const claimedAt = nowIso();
        const result = await database.run(
            `UPDATE schedules
             SET worker_lock_until = ?, updated_at = ?
             WHERE id = ? AND enabled = 1 AND next_run_at <= ?
               AND (worker_lock_until IS NULL OR worker_lock_until <= ?)`,
            [untilIso, claimedAt, id, claimedAt, claimedAt]
        );
        return result.changes === 1;
    }

    static async clearLock(id) {
        await Schedule.initialize();
        await database.run(`UPDATE schedules SET worker_lock_until = NULL, updated_at = ? WHERE id = ?`, [nowIso(), id]);
    }

    static async recordRunResult(id, {
        last_run_at,
        last_run_exit_code,
        last_run_output,
        next_run_at,
        enabled,
        retry_attempt_count
    }) {
        await Schedule.initialize();
        const out = last_run_output == null ? null : String(last_run_output).slice(0, OUTPUT_MAX);
        const retryCount = Number.isInteger(Number(retry_attempt_count)) && Number(retry_attempt_count) >= 0
            ? Number(retry_attempt_count)
            : 0;
        await database.run(
            `UPDATE schedules SET last_run_at = ?, last_run_exit_code = ?, last_run_output = ?, next_run_at = ?, enabled = ?, retry_attempt_count = ?, worker_lock_until = NULL, updated_at = ?
             WHERE id = ?`,
            [last_run_at, last_run_exit_code, out, next_run_at, enabled ? 1 : 0, retryCount, nowIso(), id]
        );
    }

    static async recordFailure(row, retryPolicy, {
        exitCode,
        output,
        errorMessage,
        auditAction
    }) {
        const failedAt = new Date();
        const failedAtIso = failedAt.toISOString();
        const state = buildScheduleFailureState(row, retryPolicy, failedAt);

        await Schedule.recordRunResult(row.id, {
            last_run_at: failedAtIso,
            last_run_exit_code: exitCode,
            last_run_output: output,
            next_run_at: state.nextRunAt,
            enabled: state.enabled,
            retry_attempt_count: state.retryAttemptCount
        });

        await Schedule.appendAudit(row.id, auditAction, SCHEDULE_RUN_USERNAME, {
            error: errorMessage || null,
            exitCode,
            success: false,
            schedule_type: row.schedule_type,
            cron_expression: row.cron_expression,
            schedule_timezone: row.schedule_timezone,
            completed_retry_attempt: Number(row.retry_attempt_count) || 0,
            retry_attempt_count: state.retryAttemptCount,
            max_retry_attempts: retryPolicy.maxRetryAttempts,
            retry_interval_minutes: retryPolicy.retryIntervalMinutes,
            retry_scheduled: state.retryScheduled,
            retry_exhausted: state.retryExhausted,
            next_destination: state.nextDestination,
            next_run_at: state.nextRunAt,
            enabled: state.enabled
        }, row.script_name);

        return state;
    }

    /**
     * Executa todos os agendamentos vencidos (uso pelo worker Node ou tarefa agendada).
     */
    static async executeDueJobs(projectRoot = process.cwd(), dependencyOverrides = {}) {
        const dependencies = {
            fileSystem: fs,
            executeProcess: runPowerShell,
            history: History,
            loadRetryPolicy: loadScheduleRetryPolicy,
            parseParameters: parseScriptParametersFromContent,
            getMissingParameters: getMissingRequiredParameters,
            parseProvidedParameters: parseRawNamedParameters,
            tokenizeArguments: tokenizePowerShellArgs,
            now: () => new Date(),
            ...dependencyOverrides
        };

        await Schedule.clearStaleLocks();
        const due = await Schedule.findDueCandidates();
        const retryPolicy = await dependencies.loadRetryPolicy();
        const scriptsDir = path.join(projectRoot, 'scripts-ps');
        const results = [];

        for (const row of due) {
            const lockUntil = new Date(dependencies.now().getTime() + LOCK_MS).toISOString();
            const lockAcquired = await Schedule.setLock(row.id, lockUntil);
            if (!lockAcquired) continue;
            await Schedule.appendAudit(row.id, 'EXECUTE_START', SCHEDULE_RUN_USERNAME, {
                script_name: row.script_name,
                retry_attempt_count: Number(row.retry_attempt_count) || 0
            }, row.script_name);

            const scriptPath = path.join(scriptsDir, row.script_name);
            if (
                !dependencies.fileSystem.existsSync(scriptPath)
                || !row.script_name.endsWith('.ps1')
                || row.script_name.includes('..')
                || row.script_name.includes('/')
                || row.script_name.includes('\\')
            ) {
                const message = 'Arquivo de script não encontrado ou nome inválido.';
                await recordHistoryFailure(row.script_name, row.parameters || '', message, dependencies.history);
                const state = await Schedule.recordFailure(row, retryPolicy, {
                    exitCode: -1,
                    output: message,
                    errorMessage: 'Script inválido ou inexistente',
                    auditAction: 'EXECUTE_ERROR'
                });
                results.push({ id: row.id, ok: false, reason: 'bad_script', retryScheduled: state.retryScheduled });
                continue;
            }

            let parameterDefinitions = [];
            try {
                const source = dependencies.fileSystem.readFileSync(scriptPath, 'utf8');
                const parameterInfo = dependencies.parseParameters(source);
                parameterDefinitions = parameterInfo && Array.isArray(parameterInfo.parameters)
                    ? parameterInfo.parameters
                    : [];
            } catch (e) {
                const message = 'Não foi possível validar parâmetros do script antes da execução.';
                await recordHistoryFailure(row.script_name, row.parameters || '', message, dependencies.history);
                const state = await Schedule.recordFailure(row, retryPolicy, {
                    exitCode: -1,
                    output: message,
                    errorMessage: 'Não foi possível validar parâmetros do script',
                    auditAction: 'EXECUTE_ERROR'
                });
                results.push({ id: row.id, ok: false, reason: 'parameter_validation_error', retryScheduled: state.retryScheduled });
                continue;
            }

            const providedParamValues = dependencies.parseProvidedParameters(row.parameters, parameterDefinitions);
            const missingRequiredParameters = dependencies.getMissingParameters(parameterDefinitions, providedParamValues);
            if (missingRequiredParameters.length) {
                const message = `Informe os parâmetros obrigatórios: ${missingRequiredParameters.join(', ')}.`;
                await recordHistoryFailure(row.script_name, row.parameters || '', message, dependencies.history);
                const state = await Schedule.recordFailure(row, retryPolicy, {
                    exitCode: -1,
                    output: message,
                    errorMessage: message,
                    auditAction: 'EXECUTE_ERROR'
                });
                results.push({ id: row.id, ok: false, reason: 'missing_required_parameters', missing: missingRequiredParameters, retryScheduled: state.retryScheduled });
                continue;
            }

            const filteredArgs = dependencies.tokenizeArguments(row.parameters);

            let historyId;
            try {
                historyId = await dependencies.history.addEntry(row.script_name, row.parameters || '', SCHEDULE_RUN_USERNAME, {
                    executionSource: 'schedule_worker'
                });
            } catch (e) {
                console.error('History addEntry:', e);
            }

            let proc;
            try {
                proc = await dependencies.executeProcess(scriptPath, filteredArgs);
            } catch (e) {
                proc = { code: -1, stdout: '', stderr: String(e.message || e) };
            }

            const ok = isPowerShellExecutionSuccessful(proc.code, proc.stderr);
            const combined = (proc.stdout || '') + (proc.stderr ? `\n${proc.stderr}` : '');
            if (historyId) {
                try {
                    await dependencies.history.updateEntry(
                        historyId,
                        combined || proc.stderr || '',
                        ok ? 'success' : 'error',
                        ok ? null : proc.stderr || null
                    );
                } catch (e) {
                    console.error('History updateEntry:', e);
                }
            }

            if (ok) {
                let nextRun;
                let enabled = !!row.enabled;
                if (row.schedule_type === SCHEDULE_TYPES.CRON) {
                    nextRun = getNextOccurrence(row.cron_expression, {
                        after: dependencies.now(),
                        timezone: row.schedule_timezone
                    });
                } else {
                    nextRun = DISABLED_NEXT_RUN_AT;
                    enabled = false;
                }

                await Schedule.recordRunResult(row.id, {
                    last_run_at: dependencies.now().toISOString(),
                    last_run_exit_code: proc.code,
                    last_run_output: combined,
                    next_run_at: nextRun,
                    enabled,
                    retry_attempt_count: 0
                });

                await Schedule.appendAudit(row.id, 'EXECUTE_FINISH', SCHEDULE_RUN_USERNAME, {
                    exitCode: proc.code,
                    success: true,
                    schedule_type: row.schedule_type,
                    cron_expression: row.cron_expression,
                    schedule_timezone: row.schedule_timezone,
                    completed_retry_attempt: Number(row.retry_attempt_count) || 0,
                    retry_attempt_count: 0,
                    next_run_at: nextRun,
                    enabled
                }, row.script_name);

                results.push({ id: row.id, ok: true, exitCode: proc.code });
            } else {
                const state = await Schedule.recordFailure(row, retryPolicy, {
                    exitCode: proc.code,
                    output: combined,
                    errorMessage: 'O script terminou com erro.',
                    auditAction: 'EXECUTE_FINISH'
                });
                results.push({ id: row.id, ok: false, exitCode: proc.code, retryScheduled: state.retryScheduled });
            }
        }

        return results;
    }

    static async listAuditByUser(userId, limit = 50) {
        await Schedule.initialize();
        const rows = await database.all(
            `SELECT * FROM schedule_audit
             WHERE user_id = ?
             ORDER BY created_at DESC, id DESC
             LIMIT ?`,
            [userId, limit]
        );
        return rows.map((row) => ({
            ...row,
            script_name: getAuditScriptName(row)
        }));
    }
}

module.exports = Schedule;
