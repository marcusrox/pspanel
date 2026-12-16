# Receptor SMTP de teste

`localhost-test-cert.pem` e `localhost-test-key.pem` sao um par autossinado
sintetico, sem relacao com os certificados, contas ou configuracoes corporativas.
Destinam-se exclusivamente aos testes em loopback de `test/emailServiceSmtp.test.js`.
Nao instalar esse certificado no Windows nem usar essa chave em producao.

Os testes confiam no certificado somente na conexao ao receptor local. O codigo
da aplicacao continua validando os certificados do servidor SMTP normalmente.
O receptor captura mensagens em memoria; nao encaminha emails a destinatarios.

Para renovar o par usando OpenSSL, a partir da raiz do projeto:

```powershell
openssl req -x509 -newkey rsa:2048 -nodes `
  -keyout test-support/fixtures/smtp/localhost-test-key.pem `
  -out test-support/fixtures/smtp/localhost-test-cert.pem `
  -subj '/CN=localhost' `
  -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' -days 3650
```
