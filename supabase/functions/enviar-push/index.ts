// Edge Function "enviar-push" — envia avisos Web Push aos aparelhos cadastrados.
// Chamada SOMENTE pelo banco (pg_net) com o cabeçalho x-push-secret. Não recebe descrição de documentos.
// Não precisa de segredos manuais (migração 18): lê a configuração no banco com a chave service_role que o
// Supabase injeta automaticamente (SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY) e, na primeira chamada
// ({"acao":"gerar_chaves"}), gera o par de chaves VAPID e grava no banco.
// Publicar com verify_jwt = false: a autenticação é o x-push-secret conferido contra o banco.
import webpush from "npm:web-push@3.6.7";

const BASE = Deno.env.get("SUPABASE_URL") ?? "";
const CHAVE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";

async function rpc(nome: string, args: Record<string, unknown> = {}) {
  const r = await fetch(`${BASE}/rest/v1/rpc/${nome}`, {
    method: "POST",
    headers: { apikey: CHAVE, Authorization: `Bearer ${CHAVE}`, "Content-Type": "application/json" },
    body: JSON.stringify(args),
  });
  if (!r.ok) throw new Error(`${nome}: ${r.status} ${await r.text()}`);
  return r.json();
}

function iguais(a: string, b: string) {          // comparação em tempo constante
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("método não permitido", { status: 405 });
  if (!BASE || !CHAVE) return new Response("configuração do Supabase ausente", { status: 500 });

  let cfg: { segredo?: string; vapid_publica?: string | null; vapid_privada?: string | null; assunto?: string } | null;
  try { cfg = await rpc("push_config_servico"); } catch { return new Response("banco indisponível", { status: 503 }); }
  const recebido = req.headers.get("x-push-secret") ?? "";
  if (!cfg?.segredo || cfg.segredo.length < 24 || !iguais(recebido, cfg.segredo)) {
    return new Response("não autorizado", { status: 401 });
  }

  let corpo: {
    acao?: string;
    subs?: Array<{ endpoint: string; keys: { p256dh: string; auth: string } }>;
    payload?: Record<string, unknown>;
  };
  try { corpo = await req.json(); } catch { return new Response("json inválido", { status: 400 }); }

  if (corpo.acao === "gerar_chaves") {
    if (cfg.vapid_privada) return Response.json({ ok: true, aviso: "as chaves já existem" });
    const k = webpush.generateVAPIDKeys();
    const r = await rpc("push_salvar_chaves", { p_publica: k.publicKey, p_privada: k.privateKey });
    return Response.json({ ok: true, resultado: r });
  }

  // modo antigo (chaves geradas no painel e guardadas nos segredos da função) continua aceito
  const privada = cfg.vapid_privada ?? Deno.env.get("VAPID_PRIVATE") ?? "";
  if (!cfg.vapid_publica || !privada) return new Response("chaves VAPID ainda não geradas", { status: 409 });
  webpush.setVapidDetails(Deno.env.get("VAPID_SUBJECT") ?? cfg.assunto ?? "mailto:avisos@example.org", cfg.vapid_publica, privada);
  const subs = (corpo.subs ?? []).slice(0, 200);
  const carga = JSON.stringify({
    title: String(corpo.payload?.title ?? "Livro de Protocolo").slice(0, 120),
    body: String(corpo.payload?.body ?? "Toque para abrir o Livro de Protocolo.").slice(0, 200),
    url: "./",
  });
  const resultados = await Promise.allSettled(
    subs.map((s) => webpush.sendNotification(s, carga, { TTL: 86400, urgency: "high" })),
  );
  const enviados = resultados.filter((r) => r.status === "fulfilled").length;
  return Response.json({ enviados, falhas: resultados.length - enviados });
});
