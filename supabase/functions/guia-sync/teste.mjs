// node --experimental-strip-types supabase/functions/guia-sync/teste.mjs
import assert from "node:assert/strict";
import { tratar, enviarPlanilha, enviarEmail, hmacHex } from "./index.ts";
import { htmlEmail, textoEmail, assuntoEmail } from "./email.ts";
const env = { url: "http://db", anon: "anon", service: "svc", appsUrl: "http://apps", sheetsSecret: "s".repeat(32), brevo: "k", from: "a@b.com" };
const chamadas = [];
const rotas = { sync_autorizado: true, _sync_reservar: [
  { ids: [1], tipo: "planilha_criar", dados: { sync_id: "x", paciente: "Ana <b>" } },
  { ids: [2], tipo: "planilha_excluir", dados: { sync_id: "y" } },
  { ids: [3, 4], tipo: "email_criar", dados: { setor: "Recepção", destinatarios: ["r@x.com"], itens: [{ numero: "S-1", paciente: "Ana", convenio: "SUS", tipo: "Consulta" }], url: "https://s.io", gerado_em: "21/12/2026 21:00" } }], _sync_marcar: null };
globalThis.fetch = async (u, o) => {
  chamadas.push({ u: String(u), o });
  const m = String(u).match(/rpc\/(\w+)/); if (m) return new Response(JSON.stringify(rotas[m[1]]), { status: 200 });
  if (String(u) === "http://apps") return new Response(JSON.stringify({ ok: true }), { status: 200 });
  if (String(u).includes("brevo")) return new Response("{}", { status: 201 });
  if (String(u).includes("/auth/v1/invite")) return new Response("{}", { status: 200 });
  return new Response("?", { status: 404 });
};
const req = (b, h = { authorization: "Bearer jwt" }) => new Request("http://f", { method: "POST", headers: h, body: JSON.stringify(b) });
let r = await tratar(req({}, {}), env); assert.equal(r.status, 401);
r = await tratar(req({}), env); let j = await r.json();
assert.equal(r.status, 200); assert.equal(j.processados, 3); assert.equal(j.enviados, 3);
assert.ok(!JSON.stringify(j).includes("Ana"), "resposta não pode ecoar nomes");
const marcas = chamadas.filter((c) => c.u.includes("_sync_marcar")).map((c) => JSON.parse(c.o.body));
assert.deepEqual(marcas.map((m) => m.p_ids), [[1], [2], [3, 4]]);
// assinatura da planilha confere com a fórmula que o Apps Script usa
const ap = JSON.parse(chamadas.find((c) => c.u === "http://apps").o.body);
assert.equal(ap.sig, await hmacHex(env.sheetsSecret, `${ap.ts}.${ap.nonce}.${ap.op}.${ap.payload}`));
assert.equal(JSON.parse(ap.payload).sync_id, "x");
// perfil sem permissão
rotas.sync_autorizado = false; r = await tratar(req({}), env); assert.equal(r.status, 403); rotas.sync_autorizado = true;
// convite
rotas.acessos_autorizado = true; r = await tratar(req({ acao: "convidar", email: "novo@x.com" }), env); assert.equal(r.status, 200);
r = await tratar(req({ acao: "convidar", email: "ruim" }), env); assert.equal(r.status, 422);
// falhas de configuração viram erro claro (não exceção)
assert.equal((await enviarPlanilha({ ...env, appsUrl: undefined }, "criar", {})).ok, false);
assert.match((await enviarEmail(env, { setor: "X", destinatarios: [], itens: [], url: null, gerado_em: "" })).erro, /sem usuário|não tem usuário/);
// e-mail: escapa HTML e respeita "sem nomes"
const d = { setor: "Recepção", itens: [{ numero: "S-1", paciente: "<script>x</script>", convenio: "SUS", tipo: "Consulta" }], url: "https://s.io", gerado_em: "agora" };
assert.ok(!htmlEmail(d).includes("<script>") && htmlEmail(d).includes("Abrir o sistema"));
const sem = { ...d, itens: [{ ...d.itens[0], paciente: null }] };
assert.ok(!htmlEmail(sem).includes("Paciente") && !textoEmail(sem).includes("script"));
assert.equal(assuntoEmail({ ...d, itens: [d.itens[0], d.itens[0]] }), "2 novas guias para Recepção");
console.log("guia-sync: todos os testes passaram");
