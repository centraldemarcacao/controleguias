// Edge Function: guia-sync — processa a fila de sincronização (planilha Google + e-mail) e convida novos acessos.
// verify_jwt=true: só chama quem está logado; dentro, o banco confere o perfil (sync_autorizado / acessos_autorizado).
// Segredos (Supabase > Edge Functions > Secrets; nunca no site/repositório):
//   APPS_SCRIPT_URL, SHEETS_HMAC_SECRET            -> planilha (Apps Script Web App)
//   BREVO_API_KEY, MAIL_FROM_EMAIL, MAIL_FROM_NAME -> e-mail (Brevo, plano gratuito)
// SUPABASE_URL, SUPABASE_ANON_KEY e SUPABASE_SERVICE_ROLE_KEY são injetados automaticamente (service_role só aqui).
import { assuntoConvite, assuntoRemessa, htmlConvite, htmlRemessa, https, textoConvite, textoRemessa, type DadosConvite, type DadosRemessa } from "./email.ts";

const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const enc = new TextEncoder();

function resp(status: number, corpo: Record<string, unknown>): Response {
  return new Response(JSON.stringify(corpo), { status, headers: { ...CORS, "Content-Type": "application/json", "Cache-Control": "no-store" } });
}

export async function hmacHex(segredo: string, texto: string): Promise<string> {
  const k = await crypto.subtle.importKey("raw", enc.encode(segredo), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const mac = new Uint8Array(await crypto.subtle.sign("HMAC", k, enc.encode(texto)));
  return Array.from(mac, (b) => b.toString(16).padStart(2, "0")).join("");
}

const PERFIS: Record<string, string> = { central_guias: "Controle de Guias (envia e gerencia guias)", gestor: "Gestor (consulta)", admin: "Administrador (consulta e cadastros)", recepcao: "Recepção", quimio: "Quimioterapia / Tratamento" };
function agoraBR(): string {
  return new Intl.DateTimeFormat("pt-BR", { timeZone: "America/Fortaleza", day: "2-digit", month: "2-digit", year: "numeric", hour: "2-digit", minute: "2-digit" }).format(new Date()).replace(",", "");
}

type Env = { url: string; anon: string; service: string; appsUrl?: string; sheetsSecret?: string; brevo?: string; from?: string; fromNome?: string };
type Job = { ids: number[]; tipo: "planilha_criar" | "planilha_lote" | "planilha_excluir" | "email_remessa"; dados: Record<string, unknown> };

async function rpc(env: Env, nome: string, args: unknown, chave: string, jwt?: string): Promise<{ ok: boolean; status: number; json: any }> {
  const r = await fetch(`${env.url}/rest/v1/rpc/${nome}`, {
    method: "POST", headers: { "Content-Type": "application/json", apikey: chave, Authorization: `Bearer ${jwt ?? chave}` }, body: JSON.stringify(args ?? {}),
  });
  const t = await r.text(); let j: any = null; try { j = JSON.parse(t); } catch { /* vazio */ }
  return { ok: r.ok, status: r.status, json: j };
}

// JSON só com caracteres ASCII (acentos viram \uXXXX): a assinatura é calculada sobre os mesmos bytes nos dois lados,
// sem depender de como o Apps Script converte texto para bytes.
export const jsonAscii = (v: unknown): string => JSON.stringify(v).replace(/[\u007f-\uffff]/g, (c) => "\\u" + c.charCodeAt(0).toString(16).padStart(4, "0"));

async function enviarPlanilhaUma(env: Env, op: string, payload: string, agora: number): Promise<{ ok: boolean; erro?: string }> {
  const ts = String(Math.floor(agora / 1000)), nonce = crypto.randomUUID();
  const sig = await hmacHex(env.sheetsSecret!, `${ts}.${nonce}.${op}.${payload}`);
  try {
    const r = await fetch(env.appsUrl!, { method: "POST", redirect: "follow", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ ts, nonce, op, payload, sig }) });
    const t = await r.text(); let j: any = null; try { j = JSON.parse(t); } catch { /* html de erro */ }
    if (j?.ok) return { ok: true };
    return { ok: false, erro: j?.erro ? String(j.erro).slice(0, 200) : `Apps Script respondeu HTTP ${r.status}.` };
  } catch (e) { return { ok: false, erro: `Rede: ${String(e).slice(0, 160)}` }; }
}

export async function enviarPlanilha(env: Env, op: "criar" | "criar_lote" | "excluir", dados: unknown, agora = Date.now()): Promise<{ ok: boolean; erro?: string }> {
  if (!env.appsUrl || !env.sheetsSecret) return { ok: false, erro: "Planilha não configurada (APPS_SCRIPT_URL / SHEETS_HMAC_SECRET)." };
  const payload = jsonAscii(dados);
  let r = await enviarPlanilhaUma(env, op, payload, agora);
  // Falha passageira de assinatura/relógio: uma nova tentativa com data, código e assinatura novos (a operação é idempotente).
  if (!r.ok && /Assinatura inv|fora da janela|repetida/i.test(r.erro ?? "")) r = await enviarPlanilhaUma(env, op, payload, Date.now());
  return r;
}

async function enviarBrevo(env: Env, para: string[], assunto: string, html: string, texto: string, semDest: string): Promise<{ ok: boolean; erro?: string }> {
  if (!env.brevo || !env.from) return { ok: false, erro: "E-mail não configurado (BREVO_API_KEY / MAIL_FROM_EMAIL)." };
  if (!para.length) return { ok: false, erro: semDest };
  try {
    const r = await fetch("https://api.brevo.com/v3/smtp/email", {
      method: "POST", headers: { "api-key": env.brevo, "Content-Type": "application/json", accept: "application/json" },
      body: JSON.stringify({ sender: { name: env.fromNome || "Controle de Guias", email: env.from }, to: para.map((email) => ({ email })), subject: assunto, htmlContent: html, textContent: texto }),
    });
    if (r.ok) return { ok: true };
    return { ok: false, erro: `Brevo ${r.status}: ${(await r.text()).slice(0, 160)}` };
  } catch (e) { return { ok: false, erro: `Rede: ${String(e).slice(0, 160)}` }; }
}

export function enviarEmailRemessa(env: Env, d: DadosRemessa & { destinatarios: string[] }): Promise<{ ok: boolean; erro?: string }> {
  return enviarBrevo(env, d.destinatarios, assuntoRemessa(d), htmlRemessa(d), textoRemessa(d), "O destinatário não tem e-mail cadastrado.");
}

export async function tratar(req: Request, env: Env): Promise<Response> {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS });
  if (req.method !== "POST") return resp(405, { ok: false, erro: "Método não permitido." });
  const auth = req.headers.get("authorization") ?? "";
  if (!/^Bearer\s+\S+$/.test(auth)) return resp(401, { ok: false, erro: "Entre no sistema para sincronizar." });
  const jwt = auth.replace(/^Bearer\s+/, "");
  let corpo: { acao?: string; email?: string; nome?: string; papel?: string } = {};
  try { corpo = await req.json(); } catch { /* corpo vazio = processar */ }
  const acao = corpo.acao === "convidar" ? "convidar" : "processar";

  const ver = await rpc(env, acao === "convidar" ? "acessos_autorizado" : "sync_autorizado", {}, env.anon, jwt);
  if (!ver.ok || ver.json !== true) return resp(403, { ok: false, erro: acao === "convidar" ? "Somente o proprietário convida acessos." : "Seu perfil não pode sincronizar." });

  if (acao === "convidar") {
    const email = String(corpo.email ?? "").trim().toLowerCase();
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email) || email.length > 120) return resp(422, { ok: false, erro: "E-mail inválido." });
    const info = await rpc(env, "acesso_convite_info", {}, env.anon, jwt);
    if (!info.ok || !info.json) return resp(403, { ok: false, erro: "Somente o proprietário convida acessos." });
    const site = https(info.json.url_sistema);
    if (!site) return resp(422, { ok: false, erro: "Informe o endereço do sistema (parâmetro url_sistema) antes de convidar." });
    // O Supabase só cria o usuário e devolve o código do link: o e-mail é enviado por aqui (Brevo), no padrão do sistema.
    let tipo: "invite" | "recovery" = "invite", verificacao = "invite", token = "";
    for (const t of ["invite", "recovery", "magiclink"]) {
      const g = await fetch(`${env.url}/auth/v1/admin/generate_link`, { method: "POST", headers: { "Content-Type": "application/json", apikey: env.service, Authorization: `Bearer ${env.service}` }, body: JSON.stringify({ type: t, email }) });
      if (g.ok) { const j: any = await g.json().catch(() => null); if (j?.hashed_token) { token = String(j.hashed_token); verificacao = t; tipo = t === "invite" ? "invite" : "recovery"; break; } }
    }
    if (!token) return resp(422, { ok: false, erro: "Não foi possível gerar o link de acesso para esse e-mail." });
    const nome = String(corpo.nome ?? "").trim().slice(0, 80) || email.split("@")[0];
    const d: DadosConvite = { nome, email, perfil: PERFIS[String(corpo.papel ?? "")] ?? "Usuário do sistema", convidado_por: String(info.json.convidado_por ?? "O proprietário do sistema"),
      link: `${site}#acesso=${encodeURIComponent(token)}&tipo=${verificacao}`, url_sistema: site, tipo, gerado_em: agoraBR() };
    const e = await enviarBrevo(env, [email], assuntoConvite(d), htmlConvite(d), textoConvite(d), "E-mail inválido.");
    if (!e.ok) return resp(422, { ok: false, erro: e.erro ?? "Não foi possível enviar o e-mail." });
    return resp(200, { ok: true, convidado: email, tipo });
  }

  const res = await rpc(env, "_sync_reservar", { p_limite: 20 }, env.service);
  if (!res.ok) return resp(500, { ok: false, erro: "Falha ao ler a fila." });
  const jobs: Job[] = Array.isArray(res.json) ? res.json : [];
  let ok = 0, erro = 0; const detalhes: { tipo: string; ok: boolean; erro?: string }[] = [];
  for (const j of jobs) {
    let r: { ok: boolean; erro?: string };
    if (j.tipo === "planilha_criar") r = await enviarPlanilha(env, "criar", j.dados);
    else if (j.tipo === "planilha_lote") r = await enviarPlanilha(env, "criar_lote", j.dados);
    else if (j.tipo === "email_remessa") r = await enviarEmailRemessa(env, j.dados as unknown as DadosRemessa & { destinatarios: string[] });
    else if (j.tipo === "planilha_excluir") r = await enviarPlanilha(env, "excluir", j.dados);
    else r = { ok: false, erro: "Tipo de envio desconhecido." };
    await rpc(env, "_sync_marcar", { p_ids: j.ids, p_ok: r.ok, p_erro: r.erro ?? null }, env.service);
    if (r.ok) ok++; else erro++;
    detalhes.push({ tipo: j.tipo, ok: r.ok, ...(r.erro ? { erro: r.erro } : {}) });
  }
  return resp(200, { ok: true, processados: jobs.length, enviados: ok, com_erro: erro, detalhes });
}

if (typeof Deno !== "undefined") {
  Deno.serve((req: Request) => tratar(req, {
    url: Deno.env.get("SUPABASE_URL")!, anon: Deno.env.get("SUPABASE_ANON_KEY")!, service: Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
    appsUrl: Deno.env.get("APPS_SCRIPT_URL"), sheetsSecret: Deno.env.get("SHEETS_HMAC_SECRET"),
    brevo: Deno.env.get("BREVO_API_KEY"), from: Deno.env.get("MAIL_FROM_EMAIL"), fromNome: Deno.env.get("MAIL_FROM_NOME") ?? Deno.env.get("MAIL_FROM_NAME"),
  }));
}
