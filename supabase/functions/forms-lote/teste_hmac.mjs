// Teste local (node >= 22.6): node --experimental-strip-types supabase/functions/forms-lote/teste_hmac.mjs
import assert from "node:assert/strict";
import { tratar, assinar } from "./index.ts";
const segredo = "segredo-de-teste-0123456789";
const agora = Date.now(), ts = String(Math.floor(agora / 1000));
let chamadas = [];
globalThis.fetch = async (u, o) => { chamadas.push({ u, o }); return new Response(JSON.stringify({ ok: true, total: 3 }), { status: 200 }); };
const env = { segredo, url: "http://x", chave: "k" };
const corpo = JSON.stringify({ destinatario: "Thalita", nomes: ["Jurema Brito", "Carolina Silvestre", "Tadeu Silva"] });
const mk = async (b, h = {}) => new Request("http://f", { method: "POST", body: b, headers: { "x-timestamp": ts, "x-nonce": "resp-0001-abc", "x-signature": await assinar(segredo, ts, "resp-0001-abc", b), ...h } });
let r = await tratar(await mk(corpo), env, agora); assert.equal(r.status, 200);
assert.equal(JSON.parse(chamadas[0].o.body).p_chave, "resp-0001-abc");
assert.equal(JSON.parse(chamadas[0].o.body).p_nomes.length, 3);
r = await tratar(await mk(corpo, { "x-signature": "0".repeat(64) }), env, agora); assert.equal(r.status, 401);
r = await tratar(await mk(corpo + " "), env, agora); assert.equal(r.status, 200); // reassinado pelo mk
const adulterado = new Request("http://f", { method: "POST", body: corpo.replace("Thalita", "Outra"), headers: { "x-timestamp": ts, "x-nonce": "resp-0001-abc", "x-signature": await assinar(segredo, ts, "resp-0001-abc", corpo) } });
assert.equal((await tratar(adulterado, env, agora)).status, 401);
assert.equal((await tratar(await mk(corpo), env, agora + 6 * 60000)).status, 401);
assert.equal((await tratar(await mk(corpo, { "x-nonce": "curto" }), env, agora)).status, 401);
assert.equal((await tratar(new Request("http://f"), env, agora)).status, 405);
assert.equal((await tratar(await mk(corpo), {}, agora)).status, 500);
assert.equal((await tratar(await mk("x".repeat(9000)), env, agora)).status, 413);
console.log("HMAC/Edge: todos os testes passaram");
