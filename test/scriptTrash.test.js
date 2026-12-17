const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs').promises;
const os = require('os');
const path = require('path');
const trash = require('../src/services/scriptTrash');
const {
    createRequest, createResponse, freshRequire, getRouteHandler,
    installModuleMock, patchObject, projectPath
} = require('../test-support/testUtils');

async function fixture(t) {
    const root = await fs.mkdtemp(path.join(os.tmpdir(), 'pspanel-trash-'));
    t.after(async () => {
        assert.equal(path.dirname(root), path.resolve(os.tmpdir()));
        assert.ok(path.basename(root).startsWith('pspanel-trash-'));
        await fs.rm(root, { recursive: true, force: true });
    });
    await fs.mkdir(path.join(root, 'scripts-ps'));
    await fs.writeFile(path.join(root, 'scripts-ps', 'Teste.ps1'), '# conteúdo preservado', 'utf8');
    return root;
}

const noSchedules = async () => [];

test('exclusão e restauração preservam conteúdo e retiram arquivo da raiz executável', async t => {
    const root = await fixture(t);
    assert.deepEqual(await trash.listTrashedScripts(root), []);
    await trash.moveToTrash('Teste.ps1', { projectRoot: root, findSchedules: noSchedules });
    assert.deepEqual(await trash.listTrashedScripts(root), ['Teste.ps1']);
    assert.deepEqual(await fs.readdir(path.join(root, 'scripts-ps')), ['.trash']);
    await trash.restoreScript('Teste.ps1', root);
    assert.deepEqual(await trash.listTrashedScripts(root), []);
    assert.equal(await fs.readFile(path.join(root, 'scripts-ps', 'Teste.ps1'), 'utf8'), '# conteúdo preservado');
});

test('agendamentos ativos e inativos impedem exclusão sem mover arquivo', async t => {
    const root = await fixture(t);
    for (const enabled of [0, 1]) {
        await assert.rejects(trash.moveToTrash('Teste.ps1', {
            projectRoot: root,
            findSchedules: async name => {
                assert.equal(name, 'Teste.ps1');
                return [{ id: 42, enabled }];
            }
        }), error => error.status === 409 && /agendamento/.test(error.message));
        assert.equal(await fs.readFile(path.join(root, 'scripts-ps', 'Teste.ps1'), 'utf8'), '# conteúdo preservado');
    }
    await assert.rejects(trash.moveToTrash('Teste.ps1', {
        projectRoot: root, findSchedules: async () => { throw new Error('Banco indisponível'); }
    }), /Banco indisponível/);
    assert.deepEqual(await trash.listTrashedScripts(root), []);
});

test('colisões na exclusão e restauração nunca sobrescrevem arquivos', async t => {
    const root = await fixture(t);
    await trash.moveToTrash('Teste.ps1', { projectRoot: root, findSchedules: noSchedules });
    const active = path.join(root, 'scripts-ps', 'Teste.ps1');
    const deleted = path.join(root, 'scripts-ps', '.trash', 'Teste.ps1');
    await fs.writeFile(active, '# novo script');
    await assert.rejects(trash.restoreScript('Teste.ps1', root), { status: 409 });
    await assert.rejects(trash.moveToTrash('Teste.ps1', { projectRoot: root, findSchedules: noSchedules }), { status: 409 });
    assert.equal(await fs.readFile(active, 'utf8'), '# novo script');
    assert.equal(await fs.readFile(deleted, 'utf8'), '# conteúdo preservado');
});

test('nomes inválidos, caminhos, diretórios e arquivos ausentes são rejeitados', async t => {
    const root = await fixture(t);
    for (const name of ['../Teste.ps1', '..\\Teste.ps1', 'pasta/Teste.ps1', 'pasta\\Teste.ps1', 'Teste.ps1:outro.ps1', 'Teste.txt', '', null]) {
        await assert.rejects(trash.moveToTrash(name, { projectRoot: root, findSchedules: noSchedules }), { status: 400 });
        await assert.rejects(trash.restoreScript(name, root), { status: 400 });
    }
    await fs.mkdir(path.join(root, 'scripts-ps', 'Pasta.ps1'));
    await assert.rejects(trash.moveToTrash('Pasta.ps1', { projectRoot: root, findSchedules: noSchedules }), { status: 400 });
    await assert.rejects(trash.moveToTrash('Ausente.ps1', { projectRoot: root, findSchedules: noSchedules }), { status: 404 });
    await assert.rejects(trash.restoreScript('Ausente.ps1', root), { status: 404 });
});

test('rotas integram lixeira, listagem, bloqueio de execução e restauração sem bancos reais', async t => {
    const root = await fixture(t);
    const restoreCwd = patchObject(process, { cwd: () => root });
    const restoreHistory = installModuleMock(projectPath('src', 'models', 'History.js'), {});
    const restoreSchedule = installModuleMock(projectPath('src', 'models', 'Schedule.js'), { findByScriptName: noSchedules });
    const restoreConsole = patchObject(console, { log() {}, error() {} });
    t.after(() => {
        delete require.cache[require.resolve('../src/routes/mainRoutes')];
        delete require.cache[require.resolve('../src/controllers/scheduleController')];
        restoreConsole();
        restoreSchedule();
        restoreHistory();
        restoreCwd();
    });
    const router = freshRequire(projectPath('src', 'routes', 'mainRoutes.js'));
    for (const route of ['/scripts/trash', '/scripts/:scriptName/trash', '/scripts/:scriptName/restore']) {
        const layer = router.stack.find(layer => layer.route && layer.route.path === route);
        assert.equal(layer.route.stack[0].handle.name, 'isAuthenticated');
    }
    const removed = createResponse();
    await getRouteHandler(router, 'post', '/scripts/:scriptName/trash')(createRequest({ params: { scriptName: 'Teste.ps1' } }), removed);
    assert.equal(removed.body.success, true);
    const panel = createResponse();
    await getRouteHandler(router, 'get', '/')(createRequest(), panel);
    assert.deepEqual(panel.body.scripts, []);
    const run = createResponse();
    await getRouteHandler(router, 'post', '/run-script')(createRequest({ body: { script: 'Teste.ps1' } }), run);
    assert.equal(run.statusCode, 404);
    await fs.writeFile(path.join(root, 'scripts-ps', 'Outro.ps1'), '# disponível');
    const controller = freshRequire(projectPath('src', 'controllers', 'scheduleController.js'));
    const scheduleForm = createResponse();
    await controller.newForm(createRequest(), scheduleForm);
    assert.deepEqual(scheduleForm.body.scripts.map(script => script.name), ['Outro.ps1']);
    const scheduleRequest = createRequest({ body: { script_name: 'Teste.ps1' } });
    const scheduleResponse = createResponse();
    await controller.create(scheduleRequest, scheduleResponse);
    assert.equal(scheduleResponse.redirectedTo, '/schedules/new');
    assert.match(scheduleRequest.flashes[0].message, /Selecione um script/);
    const listed = createResponse();
    await getRouteHandler(router, 'get', '/scripts/trash')(createRequest(), listed);
    assert.deepEqual(listed.body.scripts, ['Teste.ps1']);
    const restored = createResponse();
    const request = createRequest({ params: { scriptName: 'Teste.ps1' } });
    await getRouteHandler(router, 'post', '/scripts/:scriptName/restore')(request, restored);
    assert.equal(restored.redirectedTo, '/scripts/trash');
    assert.equal(request.flashes[0].type, 'success');
    const panelAfter = createResponse();
    await getRouteHandler(router, 'get', '/')(createRequest(), panelAfter);
    assert.deepEqual(panelAfter.body.scripts.map(script => script.name), ['Outro.ps1', 'Teste.ps1']);
});

test('consulta de agendamentos usa placeholder e inclui inativos sem abrir SQLite real', async t => {
    const calls = [];
    const restoreDb = installModuleMock(projectPath('src', 'database', 'connection.js'), {
        all: async (...args) => { calls.push(args); return [{ id: 1, enabled: 0 }]; }
    });
    const restoreSchema = installModuleMock(projectPath('src', 'database', 'schema.js'), { initialize: async () => {} });
    const restoreHistory = installModuleMock(projectPath('src', 'models', 'History.js'), {});
    t.after(() => {
        delete require.cache[require.resolve('../src/models/Schedule')];
        restoreHistory();
        restoreSchema();
        restoreDb();
    });
    const Schedule = freshRequire(projectPath('src', 'models', 'Schedule.js'));
    assert.deepEqual(await Schedule.findByScriptName("Teste'.ps1"), [{ id: 1, enabled: 0 }]);
    assert.match(calls[0][0], /script_name = \? COLLATE NOCASE/);
    assert.deepEqual(calls[0][1], ["Teste'.ps1"]);
});
