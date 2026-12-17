const fs = require('fs').promises;
const path = require('path');

function trashError(status, message) {
    return Object.assign(new Error(message), { status });
}

function validateScriptName(name) {
    if (typeof name !== 'string' || !name.toLowerCase().endsWith('.ps1')
        || name.includes('..') || /[\\/<>:"|?*\x00-\x1f]/.test(name)) {
        throw trashError(400, 'Nome de script inválido.');
    }
}

async function getTrashDirectory(projectRoot, create = false) {
    const directory = path.resolve(projectRoot, 'scripts-ps', '.trash');
    if (create) await fs.mkdir(directory, { recursive: true });
    const stat = await fs.lstat(directory);
    if (!stat.isDirectory() || stat.isSymbolicLink()) {
        throw trashError(400, 'A pasta da lixeira deve ser um diretório local, sem links simbólicos.');
    }
    return directory;
}

async function requireScript(filePath) {
    try {
        const stat = await fs.lstat(filePath);
        if (!stat.isFile() || stat.isSymbolicLink()) {
            throw trashError(400, 'O script deve ser um arquivo regular, sem links simbólicos.');
        }
    } catch (error) {
        if (error.code === 'ENOENT') throw trashError(404, 'Script não encontrado.');
        throw error;
    }
}

async function moveWithoutOverwrite(source, destination) {
    try {
        // O link falha atomicamente se o destino existir, preservando os dois arquivos.
        await fs.link(source, destination);
    } catch (error) {
        if (error.code === 'EEXIST') {
            throw trashError(409, 'Já existe um script com esse nome no destino. Nenhum arquivo foi sobrescrito.');
        }
        throw error;
    }
    try {
        await fs.unlink(source);
    } catch (error) {
        await fs.unlink(destination);
        throw error;
    }
}

async function listTrashedScripts(projectRoot = process.cwd()) {
    let directory;
    try {
        directory = await getTrashDirectory(projectRoot);
    } catch (error) {
        if (error.code === 'ENOENT') return [];
        throw error;
    }
    const entries = await fs.readdir(directory, { withFileTypes: true });
    return entries.filter(entry => entry.isFile() && entry.name.toLowerCase().endsWith('.ps1'))
        .map(entry => entry.name)
        .sort((a, b) => a.localeCompare(b, 'pt-BR', { sensitivity: 'base' }));
}

async function moveToTrash(name, { findSchedules, projectRoot = process.cwd() }) {
    validateScriptName(name);
    const source = path.resolve(projectRoot, 'scripts-ps', name);
    await requireScript(source);
    const schedules = await findSchedules(name);
    if (schedules.length) {
        throw trashError(409, `O script possui ${schedules.length} agendamento(s) vinculado(s), incluindo inativos. Remova os agendamentos ou altere o script em Agendamentos antes de excluí-lo.`);
    }
    const directory = await getTrashDirectory(projectRoot, true);
    await moveWithoutOverwrite(source, path.join(directory, name));
}

async function restoreScript(name, projectRoot = process.cwd()) {
    validateScriptName(name);
    let directory;
    try {
        directory = await getTrashDirectory(projectRoot);
    } catch (error) {
        if (error.code === 'ENOENT') throw trashError(404, 'Script não encontrado na lixeira.');
        throw error;
    }
    const source = path.join(directory, name);
    await requireScript(source);
    await moveWithoutOverwrite(source, path.resolve(projectRoot, 'scripts-ps', name));
}

module.exports = { listTrashedScripts, moveToTrash, restoreScript };
