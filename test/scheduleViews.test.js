const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const ejs = require('ejs');
const vm = require('node:vm');

const projectRoot = path.join(__dirname, '..');

function buildFormLocals(overrides = {}) {
    return {
        mode: 'new',
        schedule: null,
        scripts: [{ name: 'Example.ps1', parameters: { parameters: [] } }],
        parameterValues: {},
        additionalParameters: '',
        next_run_local: '2026-07-17T08:00',
        recurrenceForm: {
            days: ['0', '1', '2', '3', '4', '5', '6'],
            cadence: 'fixed_time',
            time: '08:00',
            interval: '1'
        },
        recurrenceOptions: {
            timezone: 'America/Sao_Paulo',
            minuteIntervals: [1, 5],
            hourIntervals: [1, 2]
        },
        messages: { error: [], success: [], info: [] },
        user: { username: 'test', displayName: 'Test', email: '' },
        release: { label: 'Test' },
        ui: { fontScale: '100' },
        ...overrides
    };
}

test('formulário mensal preserva seleção, alterna campos e calcula prévia igual ao servidor', async () => {
    const html = await ejs.renderFile(path.join(projectRoot, 'views/schedule-form.ejs'), buildFormLocals({
        mode: 'edit', schedule: { id: 66, script_name: 'Example.ps1', schedule_type: 'cron', enabled: 1 },
        recurrenceForm: { days: [], cadence: 'monthly', dayOfMonth: '31', time: '08:00', interval: '1' }
    }));
    assert.match(html, /value="monthly" selected/);
    assert.match(html, /value="31" selected/);
    assert.match(html, /Meses em que o dia escolhido não existe serão pulados/);
    const elements = Object.fromEntries([
        'recurrence_cadence', 'recurrence_day_of_month', 'recurrence_time', 'minute_interval', 'hour_interval',
        'weekdayPanel', 'monthlyDayPanel', 'fixedTimePanel', 'minuteIntervalPanel', 'hourIntervalPanel',
        'onceTimingPanel', 'cronTimingPanel', 'next_run_at', 'recurrenceDescription', 'cronPreview', 'occurrencePreview'
    ].map((id) => [id, { value: '', children: [], querySelectorAll: () => [],
        replaceChildren() { this.children = []; }, appendChild(child) { this.children.push(child); }
    }]));
    elements.recurrence_cadence.value = 'monthly';
    elements.recurrence_day_of_month.value = '31';
    elements.recurrence_time.value = '08:00';
    elements.minute_interval.value = '5';
    elements.hour_interval.value = '2';
    const weekday = { value: '1', disabled: false };
    elements.weekdayPanel.querySelectorAll = () => [weekday];
    elements.monthlyDayPanel.querySelectorAll = () => [elements.recurrence_day_of_month];
    elements.fixedTimePanel.querySelectorAll = () => [elements.recurrence_time];
    elements.minuteIntervalPanel.querySelectorAll = () => [elements.minute_interval];
    elements.hourIntervalPanel.querySelectorAll = () => [elements.hour_interval];
    elements.cronTimingPanel.querySelectorAll = () => [weekday, elements.recurrence_day_of_month,
        elements.recurrence_time, elements.minute_interval, elements.hour_interval];
    const selectedType = { value: 'cron' };
    class FixedDate extends Date {
        constructor(...args) { super(...(args.length ? args : ['2026-01-31T11:00:00Z'])); }
        static now() { return new Date('2026-01-31T11:00:00Z').getTime(); }
    }
    const context = vm.createContext({ window: {}, Date: FixedDate, Intl, document: {
        addEventListener: () => {}, getElementById: (id) => elements[id],
        querySelectorAll: () => [weekday], querySelector: () => selectedType,
        createElement: () => ({ textContent: '' })
    } });
    vm.runInContext(fs.readFileSync(path.join(projectRoot, 'public/js/monthlyRecurrence.js'), 'utf8'), context);
    context.monthlyRecurrence = context.window.monthlyRecurrence;
    vm.runInContext([...html.matchAll(/<script>([\s\S]*?)<\/script>/g)][0][1], context);
    vm.runInContext('updateTimingPanels()', context);
    assert.equal(elements.weekdayPanel.hidden, true);
    assert.equal(weekday.disabled, true);
    assert.equal(elements.recurrence_day_of_month.disabled, false);
    assert.equal(elements.recurrence_time.required, true);
    assert.equal(elements.minute_interval.disabled, true);
    assert.equal(elements.hour_interval.disabled, true);
    assert.equal(elements.cronPreview.textContent, '0 8 31 * *');
    assert.equal(elements.recurrenceDescription.textContent, 'Mensal, dia 31, às 08:00');
    const dates = vm.runInContext('getPreviewOccurrences([]).map((date) => date.toISOString())', context);
    const { getNextOccurrences } = require('../src/services/scheduleRecurrence');
    assert.deepEqual(Array.from(dates), getNextOccurrences('0 8 31 * *', {
        after: '2026-01-31T11:00:00Z', count: 3
    }));
    selectedType.value = 'once';
    vm.runInContext('updateTimingPanels()', context);
    assert.equal(elements.recurrence_day_of_month.disabled, true);
    selectedType.value = 'cron';
    elements.recurrence_cadence.value = 'fixed_time';
    vm.runInContext('updateTimingPanels()', context);
    assert.equal(weekday.disabled, false);
    assert.equal(elements.monthlyDayPanel.hidden, true);
    assert.equal(elements.recurrence_day_of_month.disabled, true);
    assert.equal(elements.recurrence_time.value, '08:00');
    elements.recurrence_cadence.value = 'hours';
    vm.runInContext('updateCadencePanels()', context);
    assert.equal(elements.hour_interval.disabled, false);
    assert.equal(elements.recurrence_time.disabled, true);
});

for (const relativePath of ['views/schedule-form.ejs', 'views/schedules.ejs']) {
    test(`compila ${relativePath}`, () => {
        const filename = path.join(projectRoot, relativePath);
        const template = fs.readFileSync(filename, 'utf8');
        assert.doesNotThrow(() => ejs.compile(template, { filename }));
    });
}

test('renderiza formulário e valida a sintaxe do JavaScript inline', async () => {
    const filename = path.join(projectRoot, 'views/schedule-form.ejs');
    const html = await ejs.renderFile(filename, buildFormLocals());
    const scripts = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map((match) => match[1]);
    assert.equal(scripts.length, 1);
    assert.doesNotThrow(() => new Function(scripts[0]));
    assert.equal((html.match(/<h1/g) || []).length, 1);
    assert.ok(html.includes('class="schedule-layout"'));
    assert.ok(html.indexOf('class="form-card script-card"') < html.indexOf('class="form-card timing-card"'));
    assert.equal(html.includes('repeat_interval_minutes'), false);
});

test('renderiza edição recorrente preservando a composição e os valores', async () => {
    const filename = path.join(projectRoot, 'views/schedule-form.ejs');
    const schedule = {
        id: 7,
        script_name: 'Example.ps1',
        schedule_type: 'cron',
        enabled: 1
    };
    const html = await ejs.renderFile(filename, buildFormLocals({
        mode: 'edit',
        schedule,
        recurrenceForm: {
            days: ['1'],
            cadence: 'minutes',
            time: '08:00',
            interval: '5'
        }
    }));

    assert.ok(html.includes('action="/schedules/7"'));
    assert.match(html, /name="schedule_type" value="cron" checked/);
    assert.match(html, /name="recurrence_days" value="1" checked/);
    assert.match(html, /value="minutes" selected/);
    assert.match(html, /value="5" selected>5 min/);
});

test('identifica próxima execução como retentativa sem ocultar a recorrência', async () => {
    const filename = path.join(projectRoot, 'views/schedules.ejs');
    const html = await ejs.renderFile(filename, {
        schedules: [{
            id: 7,
            script_name: 'Example.ps1',
            parameters: '',
            enabled: 1,
            next_run_at: '2026-08-17T13:10:00.000Z',
            schedule_type: 'cron',
            cron_expression: '0 8 * * *',
            schedule_timezone: 'America/Sao_Paulo',
            recurrence_description: 'Todos os dias às 08:00',
            retry_attempt_count: 2,
            retry_max_attempts: 3,
            last_run_at: '2026-08-17T13:00:00.000Z',
            last_run_exit_code: 1,
            last_run_output: 'Falha controlada'
        }],
        messages: { error: [], success: [], info: [] },
        user: { username: 'test', displayName: 'Test', email: '' },
        release: { label: 'Test' },
        ui: { fontScale: '100' }
    });

    assert.match(html, /Retentativa\s+2\s+de\s+3/);
    assert.ok(html.includes('Todos os dias às 08:00'));
    assert.ok(html.includes('schedule-status-icon-active'));
});
