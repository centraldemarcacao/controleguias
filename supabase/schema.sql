-- =====================================================================
-- CONTROLE DE GUIAS — base (migração 01)
-- Controle de custódia e rastreabilidade de guias físicas de consultas e tratamentos/quimioterapia.
-- Supabase (PostgreSQL 15+). Idempotente: pode ser executada mais de uma vez.
--
-- Esta migração cria a base comum: setores, perfis (papéis + PIN), parâmetros, identidade efetiva
-- (_uid, com verificação em duas etapas), auditoria encadeada por hash e o trancamento de permissões.
-- As guias e as movimentações de custódia estão em 02_guias.sql.
--
-- MODELO DE SEGURANÇA (resumo)
--  1. Nenhum cliente (anon/authenticated) escreve direto em tabela alguma. Toda escrita passa por RPCs
--     SECURITY DEFINER que validam perfil, setor, regra de custódia, PIN e gravam a auditoria.
--  2. RLS ligado em todas as tabelas; leitura por perfil. Dados do paciente nunca saem em listagens abertas
--     (privilégio por coluna: authenticated não lê guides.patient_ref).
--  3. Triggers impedem UPDATE/DELETE/TRUNCATE em movimentações, assinaturas e auditoria (valem até para service_role).
--  4. Data/hora SEMPRE do relógio do servidor (now()); o cliente nunca as envia.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- Fuso da unidade (numeração, turnos, filtros por data)
create or replace function public._fuso() returns text language sql immutable as $$ select 'America/Fortaleza'::text $$;

-- ---------------------------------------------------------------------
-- 1. VERSÃO DO SCHEMA
-- ---------------------------------------------------------------------
create table if not exists public.schema_versao (
  versao      int primary key,
  arquivo     text not null,
  aplicado_em timestamptz not null default now()
);
create or replace function public._versao_esperada() returns int language sql immutable as $$ select 1 $$;
create or replace function public.versao_schema() returns int language sql stable security definer set search_path = public as $$
  select coalesce(max(versao), 0)::int from public.schema_versao $$;

-- ---------------------------------------------------------------------
-- 2. PARÂMETROS
-- ---------------------------------------------------------------------
create table if not exists public.parametros (
  chave         text primary key,
  valor         text not null,
  descricao     text,
  atualizado_em timestamptz not null default now()
);
insert into public.parametros (chave, valor, descricao) values
  ('inatividade_min',                '30',    'Minutos sem uso até a sessão ser encerrada (5 a 1440).'),
  ('mfa_gestor_obrigatorio',         'false', 'Quando "true", todo gestor/admin precisa da verificação em duas etapas para entrar.'),
  ('pin_obrigatorio_transferencia',  'true',  'Exige PIN ao despachar, receber e confirmar devolução (transferência de custódia).'),
  ('pin_obrigatorio_sessao',         'false', 'Exige PIN ao registrar check-in/baixa de sessão na quimioterapia.'),
  ('assinatura_obrigatoria',         'false', 'Exige assinatura desenhada/digitada além do PIN ao RECEBER uma guia.'),
  ('transito_max_horas',             '4',     'Horas máximas de uma guia "em trânsito" (despachada e ainda não recebida) antes do alerta.'),
  ('fim_turnos',                     '13:00,19:00', 'Horários de fim de turno (hora local, separados por vírgula) usados na conciliação.'),
  ('validade_aviso_dias',            '7',     'Dias antes do vencimento da guia para alertar (tratamento).'),
  ('saldo_baixo_sessoes',            '1',     'Alerta quando o saldo de sessões for menor ou igual a este número.'),
  ('suspeita_horas',                 '24',    'Horas sem movimentação (fora da Central) a partir das quais a guia entra na fila como suspeita de extravio.'),
  ('ciclo_parado_dias',              '35',    'Dias sem sessão/movimentação de uma guia em custódia de ciclo na quimioterapia antes do alerta.')
on conflict (chave) do nothing;

create or replace function public._param(p_chave text, p_padrao text default null) returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select valor from public.parametros where chave = p_chave), p_padrao) $$;

-- ---------------------------------------------------------------------
-- 3. SETORES
-- ---------------------------------------------------------------------
create table if not exists public.sectors (
  id        bigint generated always as identity primary key,
  name      text not null unique check (length(btrim(name)) between 2 and 80),
  code      text not null unique check (code in ('CENTRAL', 'RECEPCAO', 'QUIMIO', 'FATURAMENTO')),
  sla_hours numeric(6,2) not null default 24 check (sla_hours > 0 and sla_hours <= 720),
  active    boolean not null default true
);
insert into public.sectors (name, code, sla_hours) values
  ('Central de Guias',          'CENTRAL',    720),
  ('Recepção',                  'RECEPCAO',     4),
  ('Quimioterapia / Tratamento','QUIMIO',      12),
  ('Faturamento',               'FATURAMENTO', 72)
on conflict (code) do nothing;

-- ---------------------------------------------------------------------
-- 4. PERFIS (um por usuário do Supabase Auth)
--    central_guias: Central de Guias (pode ficar na CENTRAL ou no FATURAMENTO) · recepcao · quimio
--    gestor: acompanha, concilia, fecha turno · admin: gestão de usuários e parâmetros
-- ---------------------------------------------------------------------
create table if not exists public.perfis (
  user_id           uuid primary key references auth.users(id) on delete restrict,
  nome              text not null check (length(btrim(nome)) between 2 and 120),
  email             text,
  papel             text not null check (papel in ('central_guias', 'recepcao', 'quimio', 'gestor', 'admin')),
  sector_id         bigint references public.sectors(id),
  ativo             boolean not null default true,
  pin_hash          text,                                 -- bcrypt; NUNCA exposto ao cliente (privilégio por coluna)
  pin_falhas        int not null default 0,
  pin_bloqueado_ate timestamptz,
  deve_trocar_pin   boolean not null default false,
  created_at        timestamptz not null default now(),
  check (papel in ('gestor', 'admin') or sector_id is not null)
);
create index if not exists ix_perfis_setor on public.perfis(sector_id) where ativo;

-- ---------------------------------------------------------------------
-- 5. IDENTIDADE EFETIVA (verificação em duas etapas)
--    Policies e funções usam public._uid() no lugar de auth.uid(): devolve NULL quando o usuário tem o fator TOTP
--    verificado (ou é gestor/admin e o parâmetro está ligado) e a sessão ainda não passou pelo código (aal1).
-- ---------------------------------------------------------------------
create or replace function public._uid() returns uuid
language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_aal text; v_exige boolean := false;
begin
  if v_uid is null then return null; end if;
  begin
    v_aal := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'aal', 'aal1');
  exception when others then v_aal := 'aal1'; end;
  if v_aal = 'aal2' then return v_uid; end if;
  if exists (select 1 from auth.mfa_factors where user_id = v_uid and status::text = 'verified') then return null; end if;
  select (valor = 'true') into v_exige from public.parametros where chave = 'mfa_gestor_obrigatorio';
  if coalesce(v_exige, false) and exists (select 1 from public.perfis where user_id = v_uid and ativo and papel in ('gestor', 'admin')) then
    return null;
  end if;
  return v_uid;
end $$;

create or replace function public.meu_papel() returns text
language sql stable security definer set search_path = public as $$
  select papel from public.perfis where user_id = public._uid() and ativo $$;

create or replace function public.meu_setor() returns bigint
language sql stable security definer set search_path = public as $$
  select sector_id from public.perfis where user_id = public._uid() and ativo $$;

create or replace function public.meu_setor_codigo() returns text
language sql stable security definer set search_path = public as $$
  select s.code from public.perfis p join public.sectors s on s.id = p.sector_id where p.user_id = public._uid() and p.ativo $$;

-- Exige perfil ativo (e, se informado, um dos papéis). Devolve a linha do perfil.
create or replace function public._exigir_perfil(p_papeis text[] default null) returns public.perfis
language plpgsql stable security definer set search_path = public as $$
declare v public.perfis%rowtype; v_uid uuid := public._uid();
begin
  if v_uid is null then raise exception 'Sessão inválida ou verificação em duas etapas pendente.' using errcode = '28000'; end if;
  select * into v from public.perfis where user_id = v_uid and ativo;
  if not found then raise exception 'Usuário sem perfil ativo neste sistema.' using errcode = '42501'; end if;
  if p_papeis is not null and not (v.papel = any (p_papeis)) then
    raise exception 'Seu perfil (%) não permite esta operação.', v.papel using errcode = '42501';
  end if;
  return v;
end $$;

-- ---------------------------------------------------------------------
-- 6. IMUTABILIDADE
-- ---------------------------------------------------------------------
create or replace function public._bloquear_alteracao() returns trigger
language plpgsql as $$
begin
  raise exception 'Registro imutável: % em % não é permitido.', tg_op, tg_table_name using errcode = '42501';
end $$;

-- ---------------------------------------------------------------------
-- 7. AUDITORIA ENCADEADA (SHA-256 verificável)
-- ---------------------------------------------------------------------
create table if not exists public.auditoria (
  id            bigint generated always as identity primary key,
  ocorrido_em   timestamptz not null default now(),
  usuario_id    uuid,
  usuario_nome  text,
  acao          text not null,
  guide_id      bigint,
  detalhes      jsonb not null default '{}'::jsonb,
  hash_anterior text not null,
  hash          text not null
);
create index if not exists ix_auditoria_guide on public.auditoria(guide_id) where guide_id is not null;
create index if not exists ix_auditoria_quando on public.auditoria(ocorrido_em desc);

create or replace function public._hash_auditoria(
  p_anterior text, p_quando timestamptz, p_uid uuid, p_acao text, p_gid bigint, p_det jsonb)
returns text language sql immutable set search_path = public, extensions as $$
  select encode(digest(concat_ws('|', p_anterior,
           to_char(p_quando at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US'),
           coalesce(p_uid::text, ''), p_acao, coalesce(p_gid::text, ''), p_det::text), 'sha256'), 'hex') $$;

create or replace function public._auditar(p_uid uuid, p_nome text, p_acao text, p_gid bigint, p_det jsonb)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare v_ant text; v_quando timestamptz := clock_timestamp(); v_det jsonb := coalesce(p_det, '{}'::jsonb);
begin
  perform pg_advisory_xact_lock(7355609);                 -- serializa a cadeia de hash
  select hash into v_ant from public.auditoria order by id desc limit 1;
  v_ant := coalesce(v_ant, repeat('0', 64));
  insert into public.auditoria (ocorrido_em, usuario_id, usuario_nome, acao, guide_id, detalhes, hash_anterior, hash)
  values (v_quando, p_uid, p_nome, p_acao, p_gid, v_det, v_ant,
          public._hash_auditoria(v_ant, v_quando, p_uid, p_acao, p_gid, v_det));
end $$;

-- Confere a cadeia inteira. Devolve {ok, registros, primeiro_erro}
create or replace function public._auditoria_conferir() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare r record; v_ant text := repeat('0', 64); v_n int := 0; v_erro bigint;
begin
  for r in select * from public.auditoria order by id loop
    v_n := v_n + 1;
    if r.hash_anterior <> v_ant or r.hash <> public._hash_auditoria(v_ant, r.ocorrido_em, r.usuario_id, r.acao, r.guide_id, r.detalhes) then
      v_erro := r.id; exit;
    end if;
    v_ant := r.hash;
  end loop;
  return jsonb_build_object('ok', v_erro is null, 'registros', v_n, 'primeiro_erro', v_erro);
end $$;

create or replace function public.auditoria_verificar() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['gestor', 'admin']);
  return public._auditoria_conferir();
end $$;

drop trigger if exists trg_auditoria_imutavel on public.auditoria;
create trigger trg_auditoria_imutavel before update or delete on public.auditoria
  for each row execute function public._bloquear_alteracao();
drop trigger if exists trg_auditoria_sem_truncate on public.auditoria;
create trigger trg_auditoria_sem_truncate before truncate on public.auditoria
  for each statement execute function public._bloquear_alteracao();

-- ---------------------------------------------------------------------
-- 8. PIN (bcrypt) — não levanta exceção na falha, para o contador de tentativas ser gravado
-- ---------------------------------------------------------------------
create or replace function public._checar_pin(p_uid uuid, p_pin text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare v public.perfis%rowtype;
begin
  select * into v from public.perfis where user_id = p_uid for update;
  if v.pin_hash is null then return 'PIN ainda não cadastrado. Peça ao gestor para definir o seu PIN.'; end if;
  if v.pin_bloqueado_ate is not null and v.pin_bloqueado_ate > now() then
    return 'Confirmação por PIN bloqueada temporariamente por tentativas inválidas. Aguarde alguns minutos.';
  end if;
  if p_pin is not null and p_pin ~ '^\d{4,6}$' and v.pin_hash = crypt(p_pin, v.pin_hash) then
    if v.pin_falhas > 0 or v.pin_bloqueado_ate is not null then
      update public.perfis set pin_falhas = 0, pin_bloqueado_ate = null where user_id = p_uid;
    end if;
    return null;
  end if;
  if v.pin_falhas + 1 >= 5 then
    update public.perfis set pin_falhas = 0, pin_bloqueado_ate = now() + interval '5 minutes' where user_id = p_uid;
    perform public._auditar(p_uid, v.nome, 'USUARIO_BLOQUEADO', null, '{"motivo":"pin"}');
  else
    update public.perfis set pin_falhas = pin_falhas + 1 where user_id = p_uid;
    perform public._auditar(p_uid, v.nome, 'FALHA_PIN', null, '{}');
  end if;
  return 'PIN inválido.';
end $$;

-- Confirmação do ato: PIN quando exigido (ou quando informado); senão vale a sessão autenticada.
-- Devolve (erro, metodo): erro nulo = confirmado; metodo = 'pin' | 'sessao'.
create or replace function public._confirmar(p_uid uuid, p_pin text, p_exige boolean, out erro text, out metodo text)
language plpgsql security definer set search_path = public, extensions as $$
begin
  if coalesce(btrim(p_pin), '') <> '' then
    erro := public._checar_pin(p_uid, btrim(p_pin)); metodo := 'pin';
  elsif p_exige then
    erro := 'Informe o seu PIN para confirmar.'; metodo := 'pin';
  else
    erro := null; metodo := 'sessao';
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 9. RPCs DA SESSÃO
-- ---------------------------------------------------------------------
create or replace function public.ping() returns boolean language sql stable as $$ select true $$;

create or replace function public.meu_perfil() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v public.perfis%rowtype := public._exigir_perfil(); s public.sectors%rowtype;
begin
  select * into s from public.sectors where id = v.sector_id;
  return jsonb_build_object(
    'user_id', v.user_id, 'nome', v.nome, 'email', v.email, 'papel', v.papel,
    'sector_id', v.sector_id, 'sector_code', s.code, 'sector_name', s.name,
    'deve_trocar_pin', v.deve_trocar_pin,
    'params', jsonb_build_object(
      'pin_obrigatorio_transferencia', public._param('pin_obrigatorio_transferencia', 'true') = 'true',
      'pin_obrigatorio_sessao',        public._param('pin_obrigatorio_sessao', 'false') = 'true',
      'assinatura_obrigatoria',        public._param('assinatura_obrigatoria', 'false') = 'true',
      'inatividade_min',               public._param('inatividade_min', '30')::int,
      'fim_turnos',                    public._param('fim_turnos', '13:00,19:00')));
end $$;

create or replace function public.sessao_config() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('inatividade_min', greatest(5, least(1440, coalesce(nullif(public._param('inatividade_min', '30'), '')::int, 30)))) $$;

create or replace function public.registrar_acesso(p_evento text) returns void
language plpgsql security definer set search_path = public as $$
declare v public.perfis%rowtype := public._exigir_perfil();
begin
  if p_evento not in ('LOGIN', 'LOGOUT', 'LOGOUT_INATIVIDADE') then raise exception 'Evento inválido.'; end if;
  perform public._auditar(v.user_id, v.nome, p_evento, null, '{}'::jsonb);
end $$;

create or replace function public.listar_setores() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'code', code, 'sla_hours', sla_hours) order by id), '[]')
    from public.sectors where active and public._uid() is not null and exists (select 1 from public.perfis where user_id = public._uid() and ativo) $$;

create or replace function public.trocar_pin(p_atual text, p_novo text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare v public.perfis%rowtype := public._exigir_perfil(); v_msg text;
begin
  if p_novo is null or p_novo !~ '^\d{4,6}$' then raise exception 'O novo PIN deve ter de 4 a 6 dígitos numéricos.'; end if;
  if p_novo ~ '^(\d)\1+$' or p_novo in ('1234', '12345', '123456', '4321', '0123') then raise exception 'Escolha um PIN menos óbvio.'; end if;
  if v.pin_hash is not null then
    v_msg := public._checar_pin(v.user_id, p_atual);
    if v_msg is not null then return jsonb_build_object('ok', false, 'erro', v_msg); end if;
  end if;
  update public.perfis set pin_hash = crypt(p_novo, gen_salt('bf', 10)), deve_trocar_pin = false, pin_falhas = 0, pin_bloqueado_ate = null
   where user_id = v.user_id;
  perform public._auditar(v.user_id, v.nome, 'PIN_ALTERADO', null, '{}'::jsonb);
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
-- 10. CADASTRO DE PERFIS (SQL Editor, rodado pelo dono do projeto)
-- ---------------------------------------------------------------------
create or replace function public.admin_cadastrar_perfil(p_email text, p_nome text, p_papel text, p_setor text, p_pin text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid; v_setor bigint;
begin
  select id into v_uid from auth.users where lower(email) = lower(btrim(p_email));
  if v_uid is null then raise exception 'Usuário % não existe em Authentication → Users.', p_email; end if;
  if p_pin is null or p_pin !~ '^\d{4,6}$' then raise exception 'PIN deve ter de 4 a 6 dígitos numéricos.'; end if;
  if p_papel not in ('gestor', 'admin') then
    select id into v_setor from public.sectors where code = upper(p_setor) and active;
    if v_setor is null then raise exception 'Setor "%" inválido (use CENTRAL, RECEPCAO, QUIMIO ou FATURAMENTO).', p_setor; end if;
    if (p_papel = 'recepcao' and upper(p_setor) <> 'RECEPCAO') or (p_papel = 'quimio' and upper(p_setor) <> 'QUIMIO')
       or (p_papel = 'central_guias' and upper(p_setor) not in ('CENTRAL', 'FATURAMENTO')) then
      raise exception 'O papel % não combina com o setor %.', p_papel, p_setor;
    end if;
  end if;
  insert into public.perfis (user_id, nome, email, papel, sector_id, pin_hash)
  values (v_uid, btrim(p_nome), lower(btrim(p_email)), p_papel, v_setor, crypt(p_pin, gen_salt('bf', 10)))
  on conflict (user_id) do update
    set nome = excluded.nome, email = excluded.email, papel = excluded.papel, sector_id = excluded.sector_id,
        pin_hash = excluded.pin_hash, ativo = true, pin_falhas = 0, pin_bloqueado_ate = null, deve_trocar_pin = false;
  perform public._auditar(null, 'admin (SQL Editor)', 'PERFIL_CADASTRADO', null,
            jsonb_build_object('email', lower(btrim(p_email)), 'papel', p_papel, 'setor', upper(p_setor)));
  return 'Perfil de ' || p_email || ' (' || p_papel || ') cadastrado.';
end $$;

create or replace function public.admin_desativar_perfil(p_email text, p_ativo boolean default false) returns text
language plpgsql security definer set search_path = public as $$
begin
  update public.perfis set ativo = p_ativo where user_id = (select id from auth.users where lower(email) = lower(btrim(p_email)));
  if not found then raise exception 'Perfil não encontrado.'; end if;
  perform public._auditar(null, 'admin (SQL Editor)', case when p_ativo then 'PERFIL_ATIVADO' else 'PERFIL_DESATIVADO' end, null,
            jsonb_build_object('email', lower(btrim(p_email))));
  return 'OK';
end $$;

-- ---------------------------------------------------------------------
-- 11. PERMISSÕES: RLS + privilégios por coluna + trancamento das funções
-- ---------------------------------------------------------------------
alter table public.sectors       enable row level security;
alter table public.perfis        enable row level security;
alter table public.parametros    enable row level security;
alter table public.auditoria     enable row level security;
alter table public.schema_versao enable row level security;

drop policy if exists sectors_ler on public.sectors;
create policy sectors_ler on public.sectors for select to authenticated using (public.meu_papel() is not null);
drop policy if exists perfis_ler on public.perfis;
create policy perfis_ler on public.perfis for select to authenticated
  using (user_id = public._uid() or public.meu_papel() in ('gestor', 'admin'));
drop policy if exists auditoria_ler on public.auditoria;
create policy auditoria_ler on public.auditoria for select to authenticated using (public.meu_papel() in ('gestor', 'admin'));
-- parametros e schema_versao: sem política = nenhum acesso direto (só pelas RPCs)

revoke all on public.sectors, public.perfis, public.parametros, public.auditoria, public.schema_versao from anon, authenticated;
grant select on public.sectors to authenticated;
grant select (user_id, nome, email, papel, sector_id, ativo, deve_trocar_pin, created_at) on public.perfis to authenticated;
grant select on public.auditoria to authenticated;

-- Funções: ninguém executa por padrão; nome com "_" = interna (só service_role); as demais, usuários autenticados.
-- Exceção: helpers puros usados por views/RPCs de leitura que rodam com os direitos de quem chama (_param, _hoje, _fuso, _verificar_cadeia_guia).
-- Chamada ao fim de CADA migração (idempotente). Públicas (anon): ping e as integracao_* (protegidas por segredo próprio).
create or replace function public._travar_permissoes() returns void language plpgsql as $$
declare f record;
begin
  for f in select p.oid::regprocedure as assinatura, p.proname from pg_proc p
             join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.prokind = 'f'
              and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.assinatura);
    execute format('grant execute on function %s to service_role', f.assinatura);
    if (f.proname !~ '^_' or f.proname in ('_param', '_hoje', '_fuso', '_verificar_cadeia_guia', '_norm_nome')) and f.proname not in ('push_config_servico', 'push_salvar_chaves', 'admin_cadastrar_perfil', 'admin_desativar_perfil',
         'admin_preparar_push', 'admin_definir_segredo_integracao', 'ping', 'integracao_verificar', 'integracao_fila', 'integracao_marcar') then
      execute format('grant execute on function %s to authenticated', f.assinatura);
    end if;
    if f.proname in ('ping', 'integracao_verificar', 'integracao_fila', 'integracao_marcar') then
      execute format('grant execute on function %s to anon, authenticated', f.assinatura);
    end if;
  end loop;
end $$;

insert into public.schema_versao (versao, arquivo) values (1, 'schema.sql') on conflict (versao) do nothing;
select public._travar_permissoes();
