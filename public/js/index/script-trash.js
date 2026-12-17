async function trashScript(event, button) {
    event.preventDefault();
    event.stopPropagation();
    const name = button.getAttribute('data-script-name');
    if (!confirm(`Mover ${name} para a lixeira? Ele deixará de estar disponível para execução e agendamento. Você poderá restaurá-lo depois.`)) return;

    button.disabled = true;
    try {
        const response = await fetch(button.getAttribute('data-trash-url'), {
            method: 'POST',
            headers: { Accept: 'application/json' }
        });
        if (response.redirected) {
            window.location.assign(response.url);
            return;
        }
        const result = await response.json();
        if (!response.ok || !result.success) {
            throw new Error(result.error || 'Não foi possível mover o script para a lixeira.');
        }
        window.location.reload();
    } catch (error) {
        alert(error.message || 'Não foi possível mover o script para a lixeira.');
        button.disabled = false;
    }
}
