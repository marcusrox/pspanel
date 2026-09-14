// Cálculo mensal compartilhado pelo servidor e pela prévia do formulário.
(function () {
    function parseDayOfMonth(value) {
        if ((typeof value !== 'string' && typeof value !== 'number')
            || !/^(?:[1-9]|[12]\d|3[01])$/.test(String(value))) {
            throw new Error('Informe um único dia do mês entre 1 e 31.');
        }
        return Number(value);
    }

    function getMonthlyOccurrences({ dayOfMonth, time, after, count, timezone }) {
        const day = parseDayOfMonth(dayOfMonth);
        if (typeof time !== 'string' || !/^(?:[01]\d|2[0-3]):[0-5]\d$/.test(time)) {
            throw new Error('Informe um horário válido.');
        }
        const reference = new Date(after);
        if (Number.isNaN(reference.getTime()) || !Number.isInteger(count) || count < 1 || count > 10) {
            throw new Error('Parâmetros inválidos para calcular a próxima ocorrência.');
        }
        const formatter = new Intl.DateTimeFormat('en-US', {
            timeZone: timezone,
            year: 'numeric', month: '2-digit', day: '2-digit',
            hour: '2-digit', minute: '2-digit', hourCycle: 'h23'
        });
        function partsAt(date) {
            return Object.fromEntries(formatter.formatToParts(date)
                .filter((part) => part.type !== 'literal')
                .map((part) => [part.type, Number(part.value)]));
        }
        const start = partsAt(reference);
        const [hour, minute] = time.split(':').map(Number);
        const results = [];
        // Até dois anos por ocorrência acomodam meses curtos e horários inexistentes.
        for (let offset = 0; offset <= count * 24 && results.length < count; offset += 1) {
            const monthStart = new Date(Date.UTC(start.year, start.month - 1 + offset, 1));
            const year = monthStart.getUTCFullYear();
            const month = monthStart.getUTCMonth();
            if (day > new Date(Date.UTC(year, month + 1, 0)).getUTCDate()) continue;

            const desired = Date.UTC(year, month, day, hour, minute);
            let timestamp = desired;
            for (let attempt = 0; attempt < 3; attempt += 1) {
                const parts = partsAt(new Date(timestamp));
                timestamp += desired - Date.UTC(parts.year, parts.month - 1, parts.day, parts.hour, parts.minute);
            }
            const candidate = new Date(timestamp);
            const parts = partsAt(candidate);
            // Não normalizar horários locais inexistentes para outro dia/horário.
            if (parts.year === year && parts.month === month + 1 && parts.day === day
                && parts.hour === hour && parts.minute === minute && timestamp > reference.getTime()) {
                results.push(candidate.toISOString());
            }
        }
        if (results.length !== count) throw new Error('Não foi possível calcular a próxima ocorrência.');
        return results;
    }

    const api = { parseDayOfMonth, getMonthlyOccurrences };
    if (typeof module !== 'undefined' && module.exports) module.exports = api;
    else window.monthlyRecurrence = api;
}());
