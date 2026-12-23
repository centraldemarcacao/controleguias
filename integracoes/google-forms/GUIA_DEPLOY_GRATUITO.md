# Guia de implantação gratuita — v9 (convênios, sincronização, e-mail, acessos)

Tudo roda nos planos gratuitos: Supabase Free (banco + Edge Functions), GitHub Pages/Actions, Google Sheets/Apps Script e Brevo (300 e-mails/dia).

## 1. Banco (Supabase SQL Editor ou workflow "Atualizar banco")
1. Rode `supabase/instalacao_completa.sql` inteiro (idempotente; não apaga dados) **ou** o workflow *Atualizar banco* (digite `ATUALIZAR`).
2. Confira: `select public.versao_schema();` → **9**.
3. (Opcional) endereço do site para o botão do e-mail e e-mail do proprietário:
   ```sql
   update public.parametros set valor='https://SEU-USUARIO.github.io/controleguias/' where chave='url_sistema';
   -- dono_email vazio = o perfil mais antigo (o seu). Para fixar: update ... set valor='seu@email' where chave='dono_email';
   -- Sem nomes no e-mail:  update public.parametros set valor='false' where chave='email_com_nomes';
   ```
4. Cada setor só recebe e-mail se tiver usuário ativo com e-mail cadastrado (tela **Acessos**).

## 2. Planilha Google (sincronização imediata)
1. Abra a **planilha de respostas do Form** (conta do dono; não compartilhe). Extensões → Apps Script. Cole `Code.gs` (lotes do Forms) e `Planilha.gs` (guias).
2. Propriedades do script: `SHEETS_HMAC_SECRET` = valor aleatório longo (mesmo que irá para a Edge Function) e, se já usa o Forms da Thalita, `FORMS_HMAC_SECRET` e `FUNCTION_URL`.
3. **Implantar → Nova implantação → App da Web** → Executar como *Eu* → Quem pode acessar *Qualquer pessoa* → copie a URL `https://script.google.com/macros/s/.../exec`. (Segura por assinatura HMAC + horário + nonce; sem a assinatura nada é gravado.)
4. A aba **Guias** é criada sozinha na primeira guia. Linhas são localizadas por "Vínculo" (UUID), então reenviar não duplica e excluir remove a linha certa.
> O Google Forms em si não aceita criar/apagar respostas por programa; a sincronização é na planilha vinculada.

## 3. E-mail (Brevo, gratuito)
Siga o `GUIA_BREVO.md` do protocolo-main: crie a conta, valide o remetente e gere a **chave de API v3**. Sem domínio próprio, use um remetente verificado (Gmail/Outlook) — veja `GUIA_DOMINIO_EMAIL.md` para melhorar a entrega.

## 4. Edge Function `guia-sync` (Supabase → Edge Functions)
Publique `supabase/functions/guia-sync/` (index.ts + email.ts) com **verify_jwt LIGADO**. Em *Edge Functions → Secrets* cadastre (você digita; nunca no chat/repositório):

| Segredo | Valor |
|---|---|
| `APPS_SCRIPT_URL` | URL do App da Web (passo 2.3) |
| `SHEETS_HMAC_SECRET` | o mesmo de `SHEETS_HMAC_SECRET` no Apps Script |
| `BREVO_API_KEY` | chave API v3 do Brevo |
| `MAIL_FROM_EMAIL` | remetente verificado no Brevo |
| `MAIL_FROM_NAME` | `Controle de Guias` |

(`FORMS_HMAC_SECRET` continua sendo o da função `forms-lote`, que segue com verify_jwt desligado.)

## 5. Site (GitHub Pages)
Push no `main` → workflow *Publicar no GitHub Pages*. Variáveis do repositório: `SUPABASE_URL`, `SUPABASE_ANON_KEY` (chave pública `sb_publishable_...`).

## 6. Acessos
Tela **Acessos** (só o proprietário): "Liberar novo acesso" envia o convite por e-mail (Supabase Auth) e grava perfil/PIN. Para o convite sair pelo Brevo (e não pelo limite de 2/h do e-mail padrão do Supabase): Authentication → SMTP → use as credenciais SMTP do Brevo.

## Se algo falhar (sem custo extra)
- Qualquer erro de planilha/e-mail fica na aba **Sincronização** com a mensagem e o botão **Reprocessar** (os envios são idempotentes).
- Cota do Apps Script ou do Brevo estourada: a guia continua salva; reprocesse depois. Nada é perdido.

## Checklist de testes manuais
1. **Remessa:** Destinatários → cadastre Nome + e-mail. Enviar guias → escolha o destinatário, adicione 3 pacientes (cada um com o seu convênio) → Enviar. Confira: e-mail chegou ao destinatário (com nomes e convênios), a aba *Guias* da planilha ganhou 3 linhas, as etiquetas abriram numa única folha com *Para/De*, e a aba Sincronização mostra "enviado".
2. **E-mail:** usuário ativo do setor escolhido recebe "Nova guia para <setor>" com o nome do paciente, quadro formal e botão. Cadastre 3 guias seguidas para o mesmo setor: pode chegar 1 e-mail agrupado.
3. **Exclusão:** guia → Excluir → digite EXCLUIR + PIN. Some das telas e da planilha; no banco o nome vira `[excluído #n]`. Reprocessar não a traz de volta.
4. **Falha controlada:** troque `APPS_SCRIPT_URL` por um valor errado, cadastre uma guia → toast "Sincronização com pendência…" e linha vermelha em Sincronização; corrija o segredo e clique **Reprocessar**.
5. **Convênios:** criar → aparece no cadastro; desativar → some do cadastro (guias antigas mantêm); excluir só sem guias; SUS/Particular não excluem.
6. **Localizar:** *Quem está com o quê* → filtro Convênio + Onde está + busca por nome → clique abre o histórico.
7. **Acessos/RLS:** com outro usuário (Recepção): sem abas Enviar guias/Acessos/Sincronização; `anon` sem acesso (rode `verificar_instalacao.sql`).
8. **Automático:** `bash supabase/tests/run_local.sh`, `node --experimental-strip-types supabase/functions/guia-sync/teste.mjs` e `python3 tests/e2e/run_e2e.py`.

## Rollback
- Pausar a integração: `update public.parametros set valor='false' where chave='sync_ativo';` (a fila deixa de receber) e remova a implantação do Apps Script.
- A exclusão lógica **não é reversível** (o nome é apagado de propósito). Faça backup (`backup.yml`) antes de usar em produção.
- Voltar de versão: restaure o backup anterior à v9; as colunas novas são aditivas e não quebram a v8.


## Atualização v10 (fluxo simples) — o que mudou no deploy
- **Não é preciso Google Form nem `Code.gs`.** No Apps Script da planilha, cole apenas `Planilha.gs`, defina a propriedade `SHEETS_HMAC_SECRET` e implante como App da Web (a URL `/exec` vira o segredo `APPS_SCRIPT_URL` no Supabase).
- Segredos do Supabase necessários: `APPS_SCRIPT_URL`, `SHEETS_HMAC_SECRET`, `BREVO_API_KEY`, `MAIL_FROM_EMAIL`, `MAIL_FROM_NAME`. (`FORMS_HMAC_SECRET` só se for usar o Forms.)
- Permita pop-ups do site no navegador (a aba das etiquetas abre ao clicar em Enviar). Se for bloqueada, use *Reimprimir etiquetas* em *Últimas remessas*.
