const fs = require('fs');
const path = require('path');

function acquireScriptExecution(projectRoot = process.cwd()) {
    const directory = path.join(projectRoot, 'log', 'script-deploy');
    fs.mkdirSync(directory, { recursive: true });
    const lease = fs.mkdtempSync(path.join(directory, 'manual-'));
    const release = () => fs.rmdirSync(lease);

    // Register before checking the marker so a concurrent deploy either sees
    // this execution or prevents it from starting.
    try {
        fs.statSync(path.join(directory, 'paused'));
    } catch (error) {
        if (error.code === 'ENOENT') return release;
        release();
        throw error;
    }

    release();
    return null;
}

module.exports = { acquireScriptExecution };
