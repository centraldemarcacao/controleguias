// node --experimental-strip-types supabase/functions/guia-sync/teste.mjs
import assert from "node:assert/strict";
import { tratar, enviarPlanilha, enviarEmailRemessa, hmacHex, jsonAscii } from "./index.ts";
import { htmlRemessa, textoRemessa, assuntoRemessa, htmlConvite, textoConvite, assuntoConvite } from "./email.ts";
const env = { url: "http://db", anon: "anon", service: "svc", appsUrl: "http://apps", sheetsSecret: "s".repeat(32), brevo: "k", from: "a@b.com" };
const chamadas = [];
const rotas = { sync_autorizado: true, acesso_convite_info: { convidado_por: "Rauan", url_sistema: "https://x.github.io/app/" }, _sync_reservar: [
  { ids: [1], tipo: "planilha_criar", dados: { sync_id: "x", paciente: "Ana <b>" } },
  { ids: [5], tipo: "email_remessa", dados: { destinatario: "Thalita", destinatarios: ["t@x.com"], enviado_por: "Rauan", itens: [{ paciente: "Jurema <i>", convenio: "SUS" }, { paciente: "Tadeu", convenio: "Particular" }], url: null, url_planilha: "https://docs.google.com/spreadsheets/d/abc/edit", gerado_em: "23/12/2026 02:00" } },
  { ids: [6, 7], tipo: "planilha_lote", dados: { linhas: [{ sync_id: "a", paciente: "Jurema" }, { sync_id: "b", paciente: "Tadeu" }] } },
  { ids: [2], tipo: "planilha_excluir", dados: { sync_id: "y" } }], _sync_marcar: null };
globalThis.fetch = async (u, o) => {
  chamadas.push({ u: String(u), o });
  const m = String(u).match(/rpc\/(\w+)/); if (m) return new Response(JSON.stringify(rotas[m[1]]), { status: 200 });
  if (String(u) === "http://apps") return new Response(JSON.stringify({ ok: true }), { status: 200 });
  if (String(u).includes("brevo")) return new Response("{}", { status: 201 });
  if (String(u).includes("/auth/v1/admin/generate_link")) {
    const t = JSON.parse(o.body).type;
    if (globalThis.__falharInvite && t === "invite") return new Response('{"msg":"already registered"}', { status: 422 });
    return new Response(JSON.stringify({ hashed_token: "tok123", verification_type: t }), { status: 200 });
  }
  return new Response("?", { status: 404 });
};
const req = (b, h = { authorization: "Bearer jwt" }) => new Request("http://f", { method: "POST", headers: h, body: JSON.stringify(b) });
let r = await tratar(req({}, {}), env); assert.equal(r.status, 401);
r = await tratar(req({}), env); let j = await r.json();
assert.equal(r.status, 200); assert.equal(j.processados, 4); assert.equal(j.enviados, 4);
assert.ok(!JSON.stringify(j).includes("Ana"), "resposta não pode ecoar nomes");
const marcas = chamadas.filter((c) => c.u.includes("_sync_marcar")).map((c) => JSON.parse(c.o.body));
assert.deepEqual(marcas.map((m) => m.p_ids), [[1], [5], [6, 7], [2]]);
// assinatura da planilha confere com a fórmula que o Apps Script usa
const ap = JSON.parse(chamadas.find((c) => c.u === "http://apps").o.body);
assert.equal(ap.sig, await hmacHex(env.sheetsSecret, `${ap.ts}.${ap.nonce}.${ap.op}.${ap.payload}`));
assert.equal(JSON.parse(ap.payload).sync_id, "x");
// lote da planilha: uma única chamada com todas as linhas
const lote = chamadas.filter((c) => c.u === "http://apps").map((c) => JSON.parse(c.o.body)).find((b) => b.op === "criar_lote");
assert.equal(JSON.parse(lote.payload).linhas.length, 2);
assert.equal(lote.sig, await hmacHex(env.sheetsSecret, `${lote.ts}.${lote.nonce}.criar_lote.${lote.payload}`));
// e-mail da remessa: vai ao destinatário, com nomes escapados e remetente
const brev = JSON.parse(chamadas.find((c) => c.u.includes("brevo") && c.o.body.includes("Thalita")).o.body);
assert.deepEqual(brev.to, [{ email: "t@x.com" }]); assert.equal(brev.subject, "Envio de 2 guias - Thalita");
assert.ok(brev.htmlContent.includes("Rauan") && brev.htmlContent.includes("Jurema &lt;i&gt;") && !brev.htmlContent.includes("<i>"));
assert.ok(brev.textContent.includes("1. Jurema <i> - SUS") && brev.textContent.includes("2. Tadeu - Particular"));
// link da planilha: botão no HTML e linha no texto; endereço que não é https não vira link
assert.ok(brev.htmlContent.includes('href="https://docs.google.com/spreadsheets/d/abc/edit"') && brev.htmlContent.includes("Abrir planilha"));
assert.ok(brev.textContent.includes("Planilha de controle: https://docs.google.com/spreadsheets/d/abc/edit"));
const semLink = { destinatario: "T", enviado_por: "R", itens: [{ paciente: "A", convenio: "SUS" }], url: null, gerado_em: "x" };
assert.ok(!htmlRemessa(semLink).includes("Abrir planilha"));
assert.ok(!htmlRemessa({ ...semLink, url_planilha: 'javascript:alert(1)' }).includes("Abrir planilha"));
assert.ok(!htmlRemessa({ ...semLink, url_planilha: 'http://x.com/' }).includes("Abrir planilha"));
// perfil sem permissão
rotas.sync_autorizado = false; r = await tratar(req({}), env); assert.equal(r.status, 403); rotas.sync_autorizado = true;
// convite: o Supabase só gera o código; o e-mail sai pelo Brevo no padrão do sistema (nada de e-mail padrão do Supabase)
rotas.acessos_autorizado = true;
let n0 = chamadas.length;
r = await tratar(req({ acao: "convidar", email: "novo@x.com", nome: "Maria <b>", papel: "central_guias" }), env); j = await r.json(); assert.equal(r.status, 200); assert.equal(j.tipo, "invite");
assert.ok(!chamadas.slice(n0).some((c) => c.u.includes("/auth/v1/invite")), "não pode usar o e-mail padrão do Supabase");
let cv = JSON.parse(chamadas.slice(n0).find((c) => c.u.includes("brevo")).o.body);
assert.deepEqual(cv.to, [{ email: "novo@x.com" }]); assert.equal(cv.subject, "Boas-vindas ao Controle de Guias - acesso liberado");
assert.ok(cv.htmlContent.includes("https://x.github.io/app/#acesso=tok123&amp;tipo=invite") && cv.htmlContent.includes("Definir minha senha") && cv.htmlContent.includes("Controle de Guias (envia e gerencia guias)") && cv.htmlContent.includes("Maria &lt;b&gt;") && !cv.htmlContent.includes("Maria <b>"));
assert.ok(cv.textContent.includes("https://x.github.io/app/#acesso=tok123&tipo=invite") && cv.textContent.includes("PIN inicial") && !/senha[^\n]*:\s*\S+@/.test(cv.textContent));
// e-mail já cadastrado: cai para a redefinição de senha
globalThis.__falharInvite = true; n0 = chamadas.length;
r = await tratar(req({ acao: "convidar", email: "velho@x.com", nome: "João", papel: "gestor" }), env); j = await r.json(); assert.equal(j.tipo, "recovery");
cv = JSON.parse(chamadas.slice(n0).find((c) => c.u.includes("brevo")).o.body);
assert.equal(cv.subject, "Redefinição de senha - Controle de Guias"); assert.ok(cv.htmlContent.includes("tipo=recovery") && !cv.htmlContent.includes("PIN inicial"));
globalThis.__falharInvite = false;
r = await tratar(req({ acao: "convidar", email: "ruim" }), env); assert.equal(r.status, 422);
rotas.acessos_autorizado = false; r = await tratar(req({ acao: "convidar", email: "novo@x.com" }), env); assert.equal(r.status, 403); rotas.acessos_autorizado = true;
rotas.acesso_convite_info = { convidado_por: "Rauan", url_sistema: null }; r = await tratar(req({ acao: "convidar", email: "novo@x.com" }), env); assert.equal(r.status, 422);
rotas.acesso_convite_info = { convidado_por: "Rauan", url_sistema: "https://x.github.io/app/" };
// falhas de configuração viram erro claro (não exceção)
assert.equal((await enviarPlanilha({ ...env, appsUrl: undefined }, "criar", {})).ok, false);
assert.match((await enviarEmailRemessa(env, { destinatario: "T", destinatarios: [], enviado_por: "R", itens: [], url: null, gerado_em: "" })).erro, /não tem e-mail/);
assert.equal(assuntoRemessa({ destinatario: "T", enviado_por: "R", itens: [{ paciente: "A", convenio: "SUS" }], url: null, gerado_em: "" }), "Envio de guia - T");
// payload só em ASCII (acentos escapados) e nova tentativa quando o Apps Script acusa assinatura inválida
assert.equal(jsonAscii({ n: "João ç" }), '{"n":"Jo\\u00e3o \\u00e7"}'); assert.deepEqual(JSON.parse(jsonAscii({ n: "João ç" })), { n: "João ç" });
{
  const corpos = []; const orig = globalThis.fetch;
  globalThis.fetch = async (u, o) => { corpos.push(JSON.parse(o.body)); return new Response(JSON.stringify(corpos.length === 1 ? { ok: false, erro: "Assinatura inválida." } : { ok: true }), { status: 200 }); };
  const rr = await enviarPlanilha({ appsUrl: "http://apps", sheetsSecret: "segredo-teste" }, "criar", { paciente: "João", tipo: "Quimioterapia" });
  globalThis.fetch = orig;
  assert.equal(rr.ok, true); assert.equal(corpos.length, 2); assert.notEqual(corpos[0].nonce, corpos[1].nonce);
  assert.ok(/^[\x20-\x7e]*$/.test(corpos[0].payload), "payload deve ser ASCII");
  assert.equal(corpos[1].sig, await hmacHex("segredo-teste", `${corpos[1].ts}.${corpos[1].nonce}.criar.${corpos[1].payload}`));
}
console.log("guia-sync: todos os testes passaram");
