#!/usr/bin/env python3
"""
Mini "Supabase" SÓ PARA TESTES: serve o site (dist/) e implementa o mínimo de Auth (GoTrue) + um proxy genérico de
/rest/v1/rpc/<função>, repassando cada chamada ao PostgreSQL real sob o papel `authenticated`. RLS, triggers e RPCs
são os de verdade; só o transporte HTTP é simulado. O frontend usa apenas RPCs, por isso não há rotas de tabela.

  python3 mock_supabase.py PORTA BANCO
"""
import json, os, re, shlex, subprocess, sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

PORTA, BANCO = int(sys.argv[1]), sys.argv[2]
DIST = Path(__file__).resolve().parents[2] / "dist"
PSQL = shlex.split(os.environ.get("PSQL", f"psql -d {BANCO} -tA -v ON_ERROR_STOP=1 -q"))
UUID = re.compile(r"^[0-9a-f-]{36}$")
TIPOS = {".html": "text/html; charset=utf-8", ".js": "text/javascript", ".css": "text/css", ".png": "image/png", ".svg": "image/svg+xml", ".webmanifest": "application/manifest+json"}
SEM_RETORNO = {"registrar_acesso", "mfa_registrar_evento", "integracao_marcar"}
LOCK = threading.Lock()


def sql(texto):
    r = subprocess.run(PSQL, input=texto, capture_output=True, text=True)
    if r.returncode != 0:
        m = re.search(r"ERROR:\s+(.*)", r.stderr)
        raise RuntimeError(m.group(1).strip() if m else r.stderr.strip()[:300])
    linhas = [l for l in r.stdout.splitlines() if l.strip()]
    return linhas[-1] if linhas else "null"


def lit(v):
    if v is None: return "null"
    if isinstance(v, bool): return "true" if v else "false"
    if isinstance(v, (int, float)): return str(v)
    if isinstance(v, list) and v and all(isinstance(x, int) and not isinstance(x, bool) for x in v): return "array[" + ",".join(map(str, v)) + "]::bigint[]"
    if isinstance(v, (dict, list)): return "'" + json.dumps(v).replace("'", "''") + "'::jsonb"
    return "'" + str(v).replace("'", "''") + "'"


def como(uid, consulta):
    return sql(f"begin;\nset local role authenticated;\nselect set_config('request.jwt.claim.sub','{uid}',true) \\g /dev/null\n"
               f"select set_config('request.jwt.claims','{json.dumps({'sub': uid, 'aal': 'aal1'})}',true) \\g /dev/null\n{consulta};\ncommit;\n")


class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass

    def responder(self, status, corpo, tipo="application/json"):
        dados = corpo if isinstance(corpo, bytes) else (corpo if isinstance(corpo, str) else json.dumps(corpo)).encode()
        self.send_response(status); self.send_header("Content-Type", tipo)
        self.send_header("Content-Length", str(len(dados))); self.end_headers(); self.wfile.write(dados)

    def uid(self):
        m = re.match(r"Bearer mock\.([0-9a-f-]{36})$", self.headers.get("Authorization", ""))
        return m.group(1) if m else None

    def corpo(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}") if n else {}

    def do_GET(self):
        u = urlparse(self.path)
        arq = DIST / (u.path.lstrip("/") or "index.html")
        if arq.is_file() and DIST in arq.resolve().parents:
            return self.responder(200, arq.read_bytes(), TIPOS.get(arq.suffix, "application/octet-stream"))
        self.responder(404, b"nao encontrado", "text/plain")

    def do_PUT(self):
        u = urlparse(self.path); uid = self.uid()
        if u.path == "/auth/v1/user" and uid:         # define a senha
            sql(f"update auth.users set encrypted_password = extensions.crypt({lit(str(self.corpo().get('password', '')))}, extensions.gen_salt('bf')) where id = {lit(uid)}::uuid")
            return self.responder(200, {"id": uid})
        self.responder(404, {"message": "rota fora do mock"})

    def do_POST(self):
        u = urlparse(self.path)
        if u.path == "/auth/v1/token":
            c = self.corpo(); gr = parse_qs(u.query).get("grant_type", [""])[0]
            if gr == "password":
                r = sql(f"select id from auth.users where lower(email) = lower({lit(str(c.get('email', '')))}) "
                        f"and encrypted_password = extensions.crypt({lit(str(c.get('password', '')))}, encrypted_password)")
                if not UUID.match(r): return self.responder(400, {"error_code": "invalid_credentials", "msg": "Invalid login credentials"})
                uid = r
            else:
                uid = str(c.get("refresh_token", "")).removeprefix("r.")
                if not UUID.match(uid): return self.responder(400, {"error_code": "invalid_grant"})
            return self.responder(200, {"access_token": f"mock.{uid}", "refresh_token": f"r.{uid}", "expires_in": 3600, "user": {"id": uid, "factors": []}})
        if u.path == "/auth/v1/logout": return self.responder(204, b"")
        if u.path == "/auth/v1/verify":              # link de convite/redefinição: token_hash de teste = "e2e:<e-mail>"
            c = self.corpo(); mail = str(c.get("token_hash", "")).removeprefix("e2e:")
            r = sql(f"select id from auth.users where lower(email) = lower({lit(mail)})")
            if not UUID.match(r) or c.get("type") not in ("invite", "recovery", "magiclink"): return self.responder(403, {"error_code": "otp_expired", "msg": "Token has expired or is invalid"})
            return self.responder(200, {"access_token": f"mock.{r}", "refresh_token": f"r.{r}", "expires_in": 3600, "user": {"id": r, "factors": []}})
        if u.path == "/functions/v1/guia-sync":     # imita a Edge Function: reserva a fila como service_role e marca tudo como enviado
            uid = self.uid()
            if not uid: return self.responder(401, {"message": "JWT inválido"})
            try:
                with LOCK:
                    if como(uid, "select to_jsonb(public.sync_autorizado())::text") != "true": return self.responder(403, {"ok": False, "erro": "Seu perfil não pode sincronizar."})
                    jobs = json.loads(sql("select public._sync_reservar(20)::text") or "[]")
                    for j in jobs:
                        open("/tmp/e2e_sync.log", "a").write(json.dumps(j, ensure_ascii=False) + "\n")
                        sql(f"select public._sync_marcar({lit([int(i) for i in j['ids']])}, true, null)")
                return self.responder(200, {"ok": True, "processados": len(jobs), "enviados": len(jobs), "com_erro": 0, "detalhes": [{"tipo": j["tipo"], "ok": True} for j in jobs]})
            except Exception as e:
                return self.responder(500, {"ok": False, "erro": str(e)})
        m = re.match(r"^/rest/v1/rpc/([a-z_]+)$", u.path)
        if m:
            uid = self.uid()
            if not uid: return self.responder(401, {"message": "JWT inválido"})
            fn, args = m.group(1), self.corpo()
            chamada = f"public.{fn}(" + ", ".join(f"{k} := {lit(v)}" for k, v in args.items()) + ")"
            try:
                with LOCK:
                    if fn in SEM_RETORNO:
                        como(uid, f"select {chamada}"); return self.responder(204, b"")
                    return self.responder(200, como(uid, f"select to_jsonb({chamada})::text"))
            except Exception as e:
                return self.responder(400, {"message": str(e)})
        self.responder(404, {"message": "rota fora do mock"})


print(f"mock em http://127.0.0.1:{PORTA}", flush=True)
ThreadingHTTPServer(("127.0.0.1", PORTA), H).serve_forever()
