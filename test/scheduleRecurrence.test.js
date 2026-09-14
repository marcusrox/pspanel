const test = require('node:test');
const assert = require('node:assert/strict');
const {
    buildCronExpression,
    parseCronExpression,
    getNextOccurrence,
    getNextOccurrences,
    describeCronExpression,
    zonedDateTimeToIso,
    isoToDatetimeLocal
} = require('../src/services/scheduleRecurrence');

test('gera, interpreta e descreve a recorrência mensal sem dias da semana', () => {
    assert.equal(buildCronExpression({ cadence: 'monthly', dayOfMonth: '15', time: '08:00' }), '0 8 15 * *');
    assert.equal(parseCronExpression('0 8 15 * *').dayOfMonth, 15);
    assert.equal(parseCronExpression('0 8 15 * *').cadence, 'monthly');
    assert.equal(describeCronExpression('0 8 15 * *'), 'Mensal, dia 15, às 08:00');
    for (const dayOfMonth of ['', 0, -1, 1.5, 'texto', '32', ['15'], ['1', '15'], {}, true, '1e1', '01']) {
        assert.throws(() => buildCronExpression({ cadence: 'monthly', dayOfMonth, time: '08:00' }), /dia do mês/);
    }
    for (const expression of ['0 8 15 * 1', '0 8 1,15 * *', '0 8 0 * *', '0 8 32 * *', '0 25 15 * *', '60 8 15 * *']) {
        assert.throws(() => parseCronExpression(expression));
    }
});

test('mensal respeita meses curtos, ano bissexto, virada de ano e referência exclusiva', () => {
    const cases = [
        [1, '2026-01-01T11:00:00Z', '2026-02-01T11:00:00.000Z'],
        [28, '2026-02-01T00:00:00Z', '2026-02-28T11:00:00.000Z'],
        [29, '2026-02-01T03:00:00Z', '2026-03-29T11:00:00.000Z'],
        [29, '2028-02-01T03:00:00Z', '2028-02-29T11:00:00.000Z'],
        [30, '2026-02-01T03:00:00Z', '2026-03-30T11:00:00.000Z'],
        [31, '2026-04-01T03:00:00Z', '2026-05-31T11:00:00.000Z'],
        [31, '2026-12-31T11:00:00Z', '2027-01-31T11:00:00.000Z'],
        [15, '2026-09-15T10:59:59Z', '2026-09-15T11:00:00.000Z']
    ];
    for (const [day, after, expected] of cases) {
        assert.equal(getNextOccurrence(`0 8 ${day} * *`, { after }), expected);
    }
    const occurrences = getNextOccurrences('0 8 31 * *', { after: '2026-01-31T11:00:00Z', count: 10 });
    assert.deepEqual(occurrences, [
        '2026-03-31', '2026-05-31', '2026-07-31', '2026-08-31', '2026-10-31',
        '2026-12-31', '2027-01-31', '2027-03-31', '2027-05-31', '2027-07-31'
    ].map((day) => `${day}T11:00:00.000Z`));
});

test('mensal pula horário inexistente no fuso informado', () => {
    assert.equal(getNextOccurrence('30 2 8 * *', {
        after: '2026-03-01T00:00:00Z', timezone: 'America/New_York'
    }), '2026-04-08T06:30:00.000Z');
});

test('gera e decompõe os três exemplos obrigatórios', () => {
    const examples = [
        [{ days: [1, 5], cadence: 'fixed_time', time: '08:00' }, '0 8 * * 1,5'],
        [{ days: [0, 1, 2, 3, 4, 5, 6], cadence: 'hours', interval: 1 }, '0 * * * *'],
        [{ days: [1], cadence: 'minutes', interval: 5 }, '*/5 * * * 1']
    ];

    examples.forEach(([form, expected]) => {
        const expression = buildCronExpression(form);
        assert.equal(expression, expected);
        assert.deepEqual(parseCronExpression(expression).days, [...new Set(form.days)].sort());
    });
});

test('normaliza dias, descreve a recorrência e rejeita entradas inválidas', () => {
    assert.equal(
        buildCronExpression({ days: ['5', '1', '5'], cadence: 'fixed_time', time: '08:00' }),
        '0 8 * * 1,5'
    );
    assert.equal(describeCronExpression('*/5 * * * 1'), 'segunda-feira, a cada 5 minutos');
    assert.throws(() => buildCronExpression({ days: [], cadence: 'minutes', interval: 5 }), /dia da semana/);
    assert.throws(() => buildCronExpression({ days: [1], cadence: 'minutes', interval: 45 }), /minutos válido/);
    assert.throws(() => parseCronExpression('0 0 8 * * 1'), /formatos suportados/);
    assert.throws(() => parseCronExpression('@daily'), /formatos suportados/);
});

test('calcula próximas ocorrências estritamente futuras no fuso do agendamento', () => {
    assert.equal(
        getNextOccurrence('0 8 * * 1,5', { after: new Date('2026-07-17T12:00:00Z') }),
        '2026-07-20T11:00:00.000Z'
    );
    assert.equal(
        getNextOccurrence('0 * * * *', { after: new Date('2026-07-17T13:15:00Z') }),
        '2026-07-17T14:00:00.000Z'
    );
    assert.deepEqual(
        getNextOccurrences('*/5 * * * 1', {
            after: new Date('2026-07-20T13:01:00Z'),
            count: 3
        }),
        [
            '2026-07-20T13:05:00.000Z',
            '2026-07-20T13:10:00.000Z',
            '2026-07-20T13:15:00.000Z'
        ]
    );
});

test('converte datetime-local sem depender do fuso do processo', () => {
    assert.equal(zonedDateTimeToIso('2026-07-17T08:00'), '2026-07-17T11:00:00.000Z');
    assert.equal(isoToDatetimeLocal('2026-07-17T11:00:00.000Z'), '2026-07-17T08:00');
});

test('ignora horário local inexistente durante transição de DST', () => {
    assert.equal(
        getNextOccurrence('30 2 * * 0', {
            after: new Date('2026-03-08T05:00:00Z'),
            timezone: 'America/New_York'
        }),
        '2026-03-15T06:30:00.000Z'
    );
});
