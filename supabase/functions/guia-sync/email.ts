// E-mails do sistema (remessa de guias e acesso): mesmo padrão formal e sóbrio em todos —
// faixa fina, cabeçalho azul-marinho, quadro de dados, botão, aviso de confidencialidade e rodapé.
// Tabelas e estilos em linha, para funcionar no Outlook, no Gmail e no celular.

export function esc(s: unknown): string {
  return String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c] as string));
}

const F = "font-family:Segoe UI,Helvetica,Arial,sans-serif;";
const AVISO_LGPD = "Mensagem automática; não responda a este e-mail. Os dados são de uso exclusivo do atendimento (LGPD).";

// Só aceita endereço https (os valores vêm do banco ou do Auth; nunca montar link com outro esquema).
export function https(u: unknown): string | null {
  const v = String(u ?? "").trim();
  return /^https:\/\/[^\s"'<>]+$/.test(v) ? v : null;
}

function botao(texto: string, url: string): string {
  return `<table role="presentation" cellpadding="0" cellspacing="0" border="0"><tr>`
    + `<td bgcolor="#0d3b66" style="background:#0d3b66;border-radius:8px;"><a href="${esc(url)}" target="_blank" style="display:inline-block;padding:11px 22px;${F}font-size:14px;font-weight:600;color:#ffffff;text-decoration:none;">${esc(texto)}</a></td>`
    + `</tr></table>`;
}

// Moldura comum a todos os e-mails. `miolo` e `rodapeTexto` já chegam escapados/montados por quem chama.
function moldura(titulo: string, faixa: string, previa: string, miolo: string, rodapeTexto: string): string {
  return `<!DOCTYPE html><html lang="pt-BR"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light"><title>${esc(titulo)}</title></head>`
    + `<body style="margin:0;padding:0;background:#eef2f6;"><div style="display:none;max-height:0;overflow:hidden;opacity:0;">${esc(previa)}</div>`
    + `<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" bgcolor="#eef2f6"><tr><td align="center" style="padding:28px 12px;">`
    + `<table role="presentation" width="600" cellpadding="0" cellspacing="0" border="0" style="width:100%;max-width:600px;background:#ffffff;border-radius:12px;overflow:hidden;border:1px solid #d3dce5;">`
    + `<tr><td height="5" bgcolor="#2e7aa8" style="height:5px;line-height:5px;font-size:0;background:#2e7aa8;">&nbsp;</td></tr>`
    + `<tr><td bgcolor="#0d3b66" style="padding:22px 30px;background:#0d3b66;"><div style="${F}font-size:20px;font-weight:600;color:#ffffff;letter-spacing:.3px;line-height:1.25;">Controle de Guias</div>`
    + `<div style="${F}font-size:12px;color:#cfe0ee;margin-top:4px;letter-spacing:1.2px;">${esc(faixa.toUpperCase())}</div></td></tr>`
    + miolo
    + `<tr><td style="padding:10px 36px 26px;${F}font-size:12.5px;line-height:1.55;color:#5c6b79;">${rodapeTexto}</td></tr>`
    + `<tr><td bgcolor="#f4f7fa" style="padding:16px 36px;background:#f4f7fa;border-top:1px solid #e1e8ef;${F}font-size:11.5px;line-height:1.5;color:#7a8896;text-align:center;">Controle de Guias</td></tr>`
    + `</table></td></tr></table></body></html>`;
}

const corpo = (html: string) => `<tr><td style="padding:28px 36px 8px;${F}font-size:15px;line-height:1.6;color:#1c2b39;">${html}</td></tr>`;
const assinatura = () => `<tr><td style="padding:20px 36px 6px;${F}font-size:14px;line-height:1.6;color:#1c2b39;">Atenciosamente,<br><b>Controle de Guias</b></td></tr>`;
const linhaBotao = (b: string) => `<tr><td style="padding:18px 36px 4px;">${b}</td></tr>`;

// ---------- E-mail da REMESSA: "Guias enviadas a <destinatário>" ----------
export type ItemRemessa = { paciente: string | null; convenio: string; tipo?: string };
export type DadosRemessa = { destinatario: string; enviado_por: string; itens: ItemRemessa[]; url: string | null; url_planilha?: string | null; gerado_em: string };

export function linkPlanilha(d: DadosRemessa): string | null { return https(d.url_planilha); }

export function assuntoRemessa(d: DadosRemessa): string {
  return d.itens.length === 1 ? `Envio de guia - ${d.destinatario}` : `Envio de ${d.itens.length} guias - ${d.destinatario}`;
}

export function textoRemessa(d: DadosRemessa): string {
  const linhas = d.itens.map((i, n) => `${n + 1}. ${i.paciente ?? "(nome oculto)"} - ${i.convenio}${i.tipo ? ` - ${i.tipo}` : ""}`);
  return [
    `Prezado(a) ${d.destinatario},`, "",
    `Comunicamos que ${d.enviado_por} encaminhou ${d.itens.length === 1 ? "a guia física do paciente relacionado" : `${d.itens.length} guias físicas dos pacientes relacionados`} abaixo. Solicitamos a conferência no momento do recebimento.`, "",
    ...linhas, "",
    ...(linkPlanilha(d) ? [`Planilha de controle: ${linkPlanilha(d)}`, ""] : []),
    "Atenciosamente,", "Controle de Guias", "",
    `Enviado em ${d.gerado_em}.`, "Mensagem automática; não responda a este e-mail. Informações de uso exclusivo do atendimento (LGPD).",
  ].join("\n");
}

export function htmlRemessa(d: DadosRemessa): string {
  const th = (t: string) => `<th align="left" style="${F}font-size:11px;letter-spacing:.8px;text-transform:uppercase;color:#5c6b79;padding:8px 10px;border-bottom:2px solid #d3dce5;">${t}</th>`;
  const td = (t: string, b = false) => `<td style="${F}font-size:14px;color:#1c2b39;padding:9px 10px;border-bottom:1px solid #e6ecf2;${b ? "font-weight:600;" : ""}">${esc(t)}</td>`;
  const linhas = d.itens.map((i, n) => `<tr>${td(String(n + 1))}${td(i.paciente ?? "—", true)}${td(i.convenio)}${td(i.tipo ?? "")}</tr>`).join("");
  const u = linkPlanilha(d);
  const miolo = corpo(
    `<p style="margin:0 0 14px;">Prezado(a) <b>${esc(d.destinatario)}</b>,</p>`
    + `<p style="margin:0 0 18px;">Comunicamos que <b>${esc(d.enviado_por)}</b> encaminhou ${d.itens.length === 1 ? "a guia física do paciente relacionado" : `<b>${d.itens.length}</b> guias físicas dos pacientes relacionados`} abaixo. Solicitamos a conferência no momento do recebimento.</p>`
    + `<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border:1px solid #d3dce5;border-radius:8px;border-collapse:separate;"><tr>${th("#")}${th("Paciente")}${th("Convênio")}${th("Tipo")}</tr>${linhas}</table>`)
    + (u ? linhaBotao(botao("Abrir planilha", u)) : "")
    + assinatura();
  return moldura(assuntoRemessa(d), `Guias enviadas · ${d.itens.length}`, `${d.enviado_por} encaminhou ${d.itens.length} guia(s) para você`, miolo,
    `Enviado em ${esc(d.gerado_em)} por ${esc(d.enviado_por)}. ${AVISO_LGPD}`);
}

// ---------- E-mail de ACESSO: convite (primeiro acesso) e redefinição de senha ----------
export type DadosConvite = { nome: string; email: string; perfil: string; convidado_por: string; link: string; url_sistema: string | null; tipo: "invite" | "recovery"; gerado_em: string };

export function assuntoConvite(d: DadosConvite): string {
  return d.tipo === "invite" ? "Boas-vindas ao Controle de Guias - acesso liberado" : "Redefinição de senha - Controle de Guias";
}

export function textoConvite(d: DadosConvite): string {
  const novo = d.tipo === "invite";
  return [
    `Prezado(a) ${d.nome},`, "",
    novo ? `Seja bem-vindo(a) ao Controle de Guias. ${d.convidado_por} liberou o seu acesso ao sistema, que registra e acompanha o envio de guias físicas aos setores de destino.` : `${d.convidado_por} enviou um novo link para que você redefina a sua senha de acesso ao Controle de Guias.`, "",
    `Nome: ${d.nome}`, `Perfil: ${d.perfil}`, `E-mail de acesso: ${d.email}`, ...(d.url_sistema ? [`Endereço do sistema: ${d.url_sistema}`] : []), "",
    "Para definir a sua senha, abra o endereço abaixo:", d.link, "",
    "Como acessar:", "1. Abra o link e defina uma senha com pelo menos 8 caracteres.",
    "2. Entre no sistema com o seu e-mail e a senha.",
    ...(novo ? [`3. No primeiro acesso, troque o PIN inicial, que foi informado a você por ${d.convidado_por}. O novo PIN tem 4 números.`] : []), "",
    "O link tem validade limitada e pode ser usado uma única vez. Se vencer, peça um novo ao responsável.",
    "Por segurança, não compartilhe a sua senha nem o seu PIN. Se você não esperava este e-mail, ignore-o.", "",
    "Atenciosamente,", "Controle de Guias", "",
    `Enviado em ${d.gerado_em}.`, "Mensagem automática; não responda a este e-mail.",
  ].join("\n");
}

export function htmlConvite(d: DadosConvite): string {
  const novo = d.tipo === "invite";
  const dado = (rot: string, val: string) => `<tr><td style="${F}font-size:11px;letter-spacing:.8px;text-transform:uppercase;color:#5c6b79;padding:9px 12px;border-bottom:1px solid #e6ecf2;width:38%;">${rot}</td>`
    + `<td style="${F}font-size:14px;color:#1c2b39;padding:9px 12px;border-bottom:1px solid #e6ecf2;font-weight:600;">${esc(val)}</td></tr>`;
  const passos = [
    "Clique em <b>Definir minha senha</b> e escolha uma senha com pelo menos 8 caracteres.",
    "Entre no sistema com o seu e-mail e a senha criada.",
    ...(novo ? [`No primeiro acesso, troque o <b>PIN inicial</b>, informado a você por ${esc(d.convidado_por)}. O novo PIN tem 4 números.`] : []),
  ].map((p, n) => `<tr><td valign="top" style="${F}font-size:14px;color:#0d3b66;font-weight:700;padding:4px 10px 4px 0;">${n + 1}.</td><td style="${F}font-size:14px;line-height:1.5;color:#1c2b39;padding:4px 0;">${p}</td></tr>`).join("");
  const miolo = corpo(
    `<p style="margin:0 0 14px;">Prezado(a) <b>${esc(d.nome)}</b>,</p>`
    + `<p style="margin:0 0 18px;">${novo ? `<b>Seja bem-vindo(a) ao Controle de Guias.</b> <b>${esc(d.convidado_por)}</b> liberou o seu acesso ao sistema, que registra e acompanha o envio de guias físicas aos setores de destino.` : `<b>${esc(d.convidado_por)}</b> enviou um novo link para que você redefina a sua senha de acesso ao <b>Controle de Guias</b>.`} Seguem os seus dados de acesso:</p>`
    + `<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border:1px solid #d3dce5;border-radius:8px;border-collapse:separate;">${dado("Nome", d.nome)}${dado("Perfil", d.perfil)}${dado("E-mail de acesso", d.email)}${d.url_sistema ? dado("Sistema", d.url_sistema) : ""}</table>`
    + `<p style="margin:22px 0 8px;font-weight:600;">Como acessar</p>`
    + `<table role="presentation" cellpadding="0" cellspacing="0" border="0">${passos}</table>`)
    + linhaBotao(botao("Definir minha senha", d.link))
    + `<tr><td style="padding:14px 36px 4px;${F}font-size:12.5px;line-height:1.55;color:#5c6b79;">Se o botão não abrir, copie e cole este endereço no navegador:<br><span style="word-break:break-all;color:#2e7aa8;">${esc(d.link)}</span></td></tr>`
    + assinatura();
  return moldura(assuntoConvite(d), novo ? "Boas-vindas" : "Redefinição de senha", novo ? `Seja bem-vindo(a): ${d.convidado_por} liberou o seu acesso` : "Redefina a sua senha",
    miolo,
    `O link tem validade limitada e só pode ser usado uma vez; se vencer, peça um novo ao responsável. Não compartilhe a sua senha nem o seu PIN. Se você não esperava este e-mail, ignore-o. Enviado em ${esc(d.gerado_em)}. ${AVISO_LGPD}`);
}
