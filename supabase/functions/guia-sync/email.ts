// E-mail formal "Nova guia no setor" — mesmo desenho do protocolo-main (20_emails_formais.sql):
// faixa fina, cabeçalho azul, quadro de dados, botão e rodapé; tabelas e estilos em linha (Outlook/Gmail).

export type ItemEmail = { numero: string; paciente: string | null; convenio: string; tipo: string };
export type DadosEmail = { setor: string; itens: ItemEmail[]; url: string | null; gerado_em: string };

export function esc(s: unknown): string {
  return String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c] as string));
}

const F = "font-family:Segoe UI,Helvetica,Arial,sans-serif;";

export function assuntoEmail(d: DadosEmail): string {
  return d.itens.length === 1
    ? `Nova guia para ${d.setor}: ${d.itens[0].numero}`
    : `${d.itens.length} novas guias para ${d.setor}`;
}

export function textoEmail(d: DadosEmail): string {
  const linhas = d.itens.map((i) => `- ${i.paciente ? i.paciente + " | " : ""}Guia ${i.numero} | ${i.tipo} | ${i.convenio}`);
  return [
    `Prezados(as) do setor ${d.setor},`, "",
    d.itens.length === 1 ? "Foi registrada uma nova guia sob a responsabilidade do seu setor:" : "Foram registradas novas guias sob a responsabilidade do seu setor:",
    "", ...linhas, "",
    d.url ? `Acesse o sistema: ${d.url}` : "Acesse o sistema Controle de Guias para conferir e confirmar o recebimento.",
    "", `Gerado em ${d.gerado_em}.`, "Mensagem automática; não responda a este e-mail.",
  ].join("\n");
}

export function htmlEmail(d: DadosEmail): string {
  const comNomes = d.itens.some((i) => i.paciente);
  const th = (t: string) => `<th align="left" style="${F}font-size:11px;letter-spacing:.8px;text-transform:uppercase;color:#5c6b79;padding:8px 10px;border-bottom:2px solid #d3dce5;">${t}</th>`;
  const td = (t: string, b = false) => `<td style="${F}font-size:14px;color:#1c2b39;padding:9px 10px;border-bottom:1px solid #e6ecf2;${b ? "font-weight:600;" : ""}">${esc(t)}</td>`;
  const linhas = d.itens.map((i) => `<tr>${comNomes ? td(i.paciente ?? "—", true) : ""}${td(i.numero)}${td(i.tipo)}${td(i.convenio)}</tr>`).join("");
  const botao = d.url && /^https:\/\/[^\s"'<>]+$/.test(d.url)
    ? `<table role="presentation" cellpadding="0" cellspacing="0" border="0" style="margin:22px 0 4px;"><tr><td bgcolor="#0d3b66" style="background:#0d3b66;border-radius:8px;"><a href="${esc(d.url)}" style="${F}display:inline-block;padding:12px 26px;font-size:14px;font-weight:600;color:#ffffff;text-decoration:none;">Abrir o sistema</a></td></tr></table>` : "";
  const previa = d.itens.length === 1 ? `Nova guia ${d.itens[0].numero} para ${d.setor}` : `${d.itens.length} novas guias para ${d.setor}`;
  return `<!DOCTYPE html><html lang="pt-BR"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light"><title>${esc(assuntoEmail(d))}</title></head>`
    + `<body style="margin:0;padding:0;background:#eef2f6;"><div style="display:none;max-height:0;overflow:hidden;opacity:0;">${esc(previa)}</div>`
    + `<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" bgcolor="#eef2f6"><tr><td align="center" style="padding:28px 12px;">`
    + `<table role="presentation" width="600" cellpadding="0" cellspacing="0" border="0" style="width:100%;max-width:600px;background:#ffffff;border-radius:12px;overflow:hidden;border:1px solid #d3dce5;">`
    + `<tr><td height="5" bgcolor="#2e7aa8" style="height:5px;line-height:5px;font-size:0;background:#2e7aa8;">&nbsp;</td></tr>`
    + `<tr><td bgcolor="#0d3b66" style="padding:22px 30px;background:#0d3b66;"><div style="${F}font-size:20px;font-weight:600;color:#ffffff;letter-spacing:.3px;line-height:1.25;">Controle de Guias</div>`
    + `<div style="${F}font-size:12px;color:#cfe0ee;margin-top:4px;letter-spacing:1.2px;">${esc(("Nova guia · " + d.setor).toUpperCase())}</div></td></tr>`
    + `<tr><td style="padding:28px 36px 8px;${F}font-size:15px;line-height:1.6;color:#1c2b39;">`
    + `<p style="margin:0 0 14px;">Prezados(as) do setor <b>${esc(d.setor)}</b>,</p>`
    + `<p style="margin:0 0 18px;">${d.itens.length === 1 ? "Foi registrada uma nova guia sob a responsabilidade do seu setor." : "Foram registradas novas guias sob a responsabilidade do seu setor."} Confira os dados abaixo e confirme o recebimento no sistema.</p>`
    + `<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border:1px solid #d3dce5;border-radius:8px;border-collapse:separate;"><tr>${comNomes ? th("Paciente") : ""}${th("Guia")}${th("Tipo")}${th("Convênio")}</tr>${linhas}</table>`
    + botao + `</td></tr>`
    + `<tr><td style="padding:10px 36px 26px;${F}font-size:12.5px;line-height:1.55;color:#5c6b79;">Gerado em ${esc(d.gerado_em)}. Esta é uma mensagem automática; não responda a este e-mail. Os dados são de uso exclusivo do atendimento (LGPD).</td></tr>`
    + `<tr><td bgcolor="#f4f7fa" style="padding:16px 36px;background:#f4f7fa;border-top:1px solid #e1e8ef;${F}font-size:11.5px;line-height:1.5;color:#7a8896;text-align:center;">Controle de Guias · custódia e rastreabilidade de guias</td></tr>`
    + `</table></td></tr></table></body></html>`;
}

// ---------- E-mail da REMESSA (fluxo simples): "Guias enviadas a <destinatário>" ----------
export type ItemRemessa = { paciente: string | null; convenio: string };
export type DadosRemessa = { destinatario: string; enviado_por: string; itens: ItemRemessa[]; url: string | null; gerado_em: string };

export function assuntoRemessa(d: DadosRemessa): string {
  return d.itens.length === 1 ? `Guia enviada para ${d.destinatario}` : `${d.itens.length} guias enviadas para ${d.destinatario}`;
}

export function textoRemessa(d: DadosRemessa): string {
  const linhas = d.itens.map((i, n) => `${n + 1}. ${i.paciente ?? "(nome oculto)"} - ${i.convenio}`);
  return [
    `Olá, ${d.destinatario}.`, "",
    `${d.enviado_por} enviou ${d.itens.length === 1 ? "a guia" : `${d.itens.length} guias`} dos pacientes abaixo:`, "",
    ...linhas, "",
    `Enviado em ${d.gerado_em}.`, "Mensagem automática; não responda a este e-mail.",
  ].join("\n");
}

export function htmlRemessa(d: DadosRemessa): string {
  const th = (t: string) => `<th align="left" style="${F}font-size:11px;letter-spacing:.8px;text-transform:uppercase;color:#5c6b79;padding:8px 10px;border-bottom:2px solid #d3dce5;">${t}</th>`;
  const td = (t: string, b = false) => `<td style="${F}font-size:14px;color:#1c2b39;padding:9px 10px;border-bottom:1px solid #e6ecf2;${b ? "font-weight:600;" : ""}">${esc(t)}</td>`;
  const linhas = d.itens.map((i, n) => `<tr>${td(String(n + 1))}${td(i.paciente ?? "—", true)}${td(i.convenio)}</tr>`).join("");
  const previa = `${d.enviado_por} enviou ${d.itens.length} guia(s) para você`;
  return `<!DOCTYPE html><html lang="pt-BR"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light"><title>${esc(assuntoRemessa(d))}</title></head>`
    + `<body style="margin:0;padding:0;background:#eef2f6;"><div style="display:none;max-height:0;overflow:hidden;opacity:0;">${esc(previa)}</div>`
    + `<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" bgcolor="#eef2f6"><tr><td align="center" style="padding:28px 12px;">`
    + `<table role="presentation" width="600" cellpadding="0" cellspacing="0" border="0" style="width:100%;max-width:600px;background:#ffffff;border-radius:12px;overflow:hidden;border:1px solid #d3dce5;">`
    + `<tr><td height="5" bgcolor="#2e7aa8" style="height:5px;line-height:5px;font-size:0;background:#2e7aa8;">&nbsp;</td></tr>`
    + `<tr><td bgcolor="#0d3b66" style="padding:22px 30px;background:#0d3b66;"><div style="${F}font-size:20px;font-weight:600;color:#ffffff;letter-spacing:.3px;line-height:1.25;">Controle de Guias</div>`
    + `<div style="${F}font-size:12px;color:#cfe0ee;margin-top:4px;letter-spacing:1.2px;">${esc(("Guias enviadas · " + d.itens.length).toUpperCase())}</div></td></tr>`
    + `<tr><td style="padding:28px 36px 8px;${F}font-size:15px;line-height:1.6;color:#1c2b39;">`
    + `<p style="margin:0 0 14px;">Olá, <b>${esc(d.destinatario)}</b>.</p>`
    + `<p style="margin:0 0 18px;"><b>${esc(d.enviado_por)}</b> enviou ${d.itens.length === 1 ? "a guia do paciente abaixo" : `<b>${d.itens.length}</b> guias dos pacientes abaixo`}. Confira ao receber.</p>`
    + `<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border:1px solid #d3dce5;border-radius:8px;border-collapse:separate;"><tr>${th("#")}${th("Paciente")}${th("Convênio")}</tr>${linhas}</table>`
    + `</td></tr>`
    + `<tr><td style="padding:10px 36px 26px;${F}font-size:12.5px;line-height:1.55;color:#5c6b79;">Enviado em ${esc(d.gerado_em)} por ${esc(d.enviado_por)}. Mensagem automática; não responda a este e-mail. Os dados são de uso exclusivo do atendimento (LGPD).</td></tr>`
    + `<tr><td bgcolor="#f4f7fa" style="padding:16px 36px;background:#f4f7fa;border-top:1px solid #e1e8ef;${F}font-size:11.5px;line-height:1.5;color:#7a8896;text-align:center;">Controle de Guias</td></tr>`
    + `</table></td></tr></table></body></html>`;
}
