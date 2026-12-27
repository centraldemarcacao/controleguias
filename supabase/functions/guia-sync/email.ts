// E-mail formal da remessa de guias:
// faixa fina, cabeçalho azul, quadro de dados, botão e rodapé; tabelas e estilos em linha (Outlook/Gmail).

export function esc(s: unknown): string {
  return String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c] as string));
}

const F = "font-family:Segoe UI,Helvetica,Arial,sans-serif;";

// ---------- E-mail da REMESSA (fluxo simples): "Guias enviadas a <destinatário>" ----------
export type ItemRemessa = { paciente: string | null; convenio: string };
export type DadosRemessa = { destinatario: string; enviado_por: string; itens: ItemRemessa[]; url: string | null; url_planilha?: string | null; gerado_em: string };

// Só aceita endereço https (o valor vem do banco; nunca montar link com outro esquema).
export function linkPlanilha(d: DadosRemessa): string | null {
  const u = (d.url_planilha ?? "").trim();
  return /^https:\/\/[^\s"'<>]+$/.test(u) ? u : null;
}

export function assuntoRemessa(d: DadosRemessa): string {
  return d.itens.length === 1 ? `Guia enviada para ${d.destinatario}` : `${d.itens.length} guias enviadas para ${d.destinatario}`;
}

export function textoRemessa(d: DadosRemessa): string {
  const linhas = d.itens.map((i, n) => `${n + 1}. ${i.paciente ?? "(nome oculto)"} - ${i.convenio}`);
  return [
    `Olá, ${d.destinatario}.`, "",
    `${d.enviado_por} enviou ${d.itens.length === 1 ? "a guia" : `${d.itens.length} guias`} dos pacientes abaixo:`, "",
    ...linhas, "",
    ...(linkPlanilha(d) ? [`Planilha: ${linkPlanilha(d)}`, ""] : []),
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
    + botaoPlanilha(d)
    + `<tr><td style="padding:10px 36px 26px;${F}font-size:12.5px;line-height:1.55;color:#5c6b79;">Enviado em ${esc(d.gerado_em)} por ${esc(d.enviado_por)}. Mensagem automática; não responda a este e-mail. Os dados são de uso exclusivo do atendimento (LGPD).</td></tr>`
    + `<tr><td bgcolor="#f4f7fa" style="padding:16px 36px;background:#f4f7fa;border-top:1px solid #e1e8ef;${F}font-size:11.5px;line-height:1.5;color:#7a8896;text-align:center;">Controle de Guias</td></tr>`
    + `</table></td></tr></table></body></html>`;
}

function botaoPlanilha(d: DadosRemessa): string {
  const u = linkPlanilha(d);
  if (!u) return "";
  return `<tr><td style="padding:18px 36px 4px;"><table role="presentation" cellpadding="0" cellspacing="0" border="0"><tr>`
    + `<td bgcolor="#0d3b66" style="background:#0d3b66;border-radius:8px;"><a href="${esc(u)}" target="_blank" style="display:inline-block;padding:11px 22px;${F}font-size:14px;font-weight:600;color:#ffffff;text-decoration:none;">Abrir planilha</a></td>`
    + `</tr></table></td></tr>`;
}
