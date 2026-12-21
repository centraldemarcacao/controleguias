// Edge Function: forms-lote — recebe o lote enviado pelo Google Apps Script (onFormSubmit).
// Deploy com verify_jwt=false (a autenticação é a assinatura HMAC, não o JWT do Supabase).
// Segredos: FORMS_HMAC_SECRET (definido pelo dono no painel do Supabase; nunca no chat/repositório).
// SUPABASE_URL e SUPABASE_SERVICE_ROLE_KEY são injetados automaticamente e ficam só aqui (servidor).
//
// Requisição: POST JSON {"destinatario":"Thalita","nomes":["..."],"tipo":"envio"}
// Cabeçalhos: X-Timestamp (epoch em segundos, ±5 min), X-Nonce (>=8 caracteres = chave de idempotência),
//             X-Signature = hex(HMAC-SHA256(secret, `${timestamp}.${nonce}.${corpo}`)).
// Resposta: apenas contagens (nunca devolve nomes).

const MAX_CORPO = 8 * 1024;
const JANELA_S = 300;

const enc = new TextEncoder();

export async function assinar(segredo: string, ts: string, nonce: string, corpo: string): Promise<string> {
  const k = await crypto.subtle.importKey("raw", enc.encode(segredo), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const mac = new Uint8Array(await crypto.subtle.sign("HMAC", k, enc.encode(`${ts}.${nonce}.${corpo}`)));
  return Array.from(mac, (b) => b.toString(16).padStart(2, "0")).join("");
}

export function iguais(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}

function resp(status: number, corpo: Record<string, unknown>): Response {
  return new Response(JSON.stringify(corpo), { status, headers: { "Content-Type": "application/json", "Cache-Control": "no-store" } });
}

export async function tratar(req: Request, env: { segredo?: string; url?: string; chave?: string }, agora = Date.now()): Promise<Response> {
  if (req.method !== "POST") return resp(405, { ok: false, erro: "Método não permitido." });
  if (!env.segredo || !env.url || !env.chave) return resp(500, { ok: false, erro: "Função não configurada." });

  const ts = req.headers.get("x-timestamp") ?? "";
  const nonce = req.headers.get("x-nonce") ?? "";
  const sig = (req.headers.get("x-signature") ?? "").toLowerCase();
  if (!/^\d{10}$/.test(ts) || !/^[A-Za-z0-9_.:-]{8,100}$/.test(nonce) || !/^[0-9a-f]{64}$/.test(sig)) {
    return resp(401, { ok: false, erro: "Assinatura ausente ou malformada." });
  }
  if (Math.abs(Math.floor(agora / 1000) - Number(ts)) > JANELA_S) {
    return resp(401, { ok: false, erro: "Timestamp fora da janela." });
  }
  const corpo = await req.text();
  if (corpo.length === 0 || corpo.length > MAX_CORPO) return resp(413, { ok: false, erro: "Corpo inválido ou grande demais." });

  const esperado = await assinar(env.segredo, ts, nonce, corpo);
  if (!iguais(esperado, sig)) return resp(401, { ok: false, erro: "Assinatura inválida." });

  let dados: { destinatario?: unknown; nomes?: unknown; tipo?: unknown };
  try { dados = JSON.parse(corpo); } catch { return resp(400, { ok: false, erro: "JSON inválido." }); }
  const nomes = Array.isArray(dados.nomes) ? dados.nomes.filter((n) => typeof n === "string") as string[] : [];
  if (typeof dados.destinatario !== "string" || nomes.length === 0 || nomes.length > 50) {
    return resp(422, { ok: false, erro: "Informe o destinatário e de 1 a 50 nomes." });
  }
  const tipo = dados.tipo === "recebimento" ? "recebimento" : "envio";

  const r = await fetch(`${env.url}/rest/v1/rpc/_forms_ingerir_lote`, {
    method: "POST",
    headers: { "Content-Type": "application/json", apikey: env.chave, Authorization: `Bearer ${env.chave}` },
    body: JSON.stringify({ p_chave: nonce, p_destinatario: dados.destinatario, p_tipo: tipo, p_nomes: nomes }),
  });
  const txt = await r.text();
  let j: any = null;
  try { j = JSON.parse(txt); } catch { /* ignora */ }
  if (!r.ok) {
    const msg = String(j?.message ?? "");
    if (/destinat/i.test(msg)) return resp(403, { ok: false, erro: "Destinatário não autorizado." });
    if (/Nenhum nome v/i.test(msg)) return resp(422, { ok: false, erro: "Nenhum nome válido no lote." });
    if (/desativad|forms_ativo/i.test(msg)) return resp(503, { ok: false, erro: "Integração desativada." });
    return resp(422, { ok: false, erro: msg ? msg.slice(0, 160) : "Falha ao gravar o lote." });
  }
  return resp(200, j ?? { ok: true });
}

if (typeof Deno !== "undefined" && (import.meta as any).main !== false) {
  // deno-lint-ignore no-explicit-any
  (globalThis as any).Deno.serve((req: Request) =>
    tratar(req, {
      segredo: Deno.env.get("FORMS_HMAC_SECRET"),
      url: Deno.env.get("SUPABASE_URL"),
      chave: Deno.env.get("SUPABASE_SERVICE_ROLE_KEY"),
    })
  );
}
