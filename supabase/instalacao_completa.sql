-- =====================================================================
-- INSTALAÇÃO COMPLETA (gerado por scripts/gerar_instalacao.py — não edite à mão)
-- Ordem: schema.sql → 02_guias.sql → 03_alertas_conciliacao.sql → 04_painel_gestor.sql → 05_lote_etiquetas.sql → 06_mfa.sql → 07_push_integracao.sql → 08_forms_lotes.sql → 09_convenios_sync.sql → 10_remessas.sql → 11_enxugar.sql → 12_link_planilha.sql → 13_pin_convite.sql → 14_perfis_tipo.sql → 15_nomes_titulo.sql → 16_email_opcional.sql → 17_etiqueta_medico.sql → 18_situacao_medicos.sql → 19_proprietario.sql → 20_protecao_dados.sql
-- =====================================================================

-- >>>>>>>>>> schema.sql >>>>>>>>>>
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

-- >>>>>>>>>> 02_guias.sql >>>>>>>>>>
-- =====================================================================
-- 02 · GUIAS E CADEIA DE CUSTÓDIA
-- Rode DEPOIS de schema.sql. Idempotente.
--
-- REGRAS DE CUSTÓDIA (garantidas pelo banco, não pela tela)
--  1. Dono único: toda guia tem exatamente 1 setor atual e 1 responsável atual (NOT NULL + CHECK).
--  2. Nenhuma transferência silenciosa: despachar e receber são atos separados, cada um com PIN/assinatura do
--     próprio usuário (identidade vem do login, nunca digitada). Mudou de setor = movimentação com
--     quem entregou, quem recebeu, setor de origem, setor de destino, data/hora do servidor e confirmação.
--     Enquanto está "em trânsito", o dono continua sendo quem despachou.
--  3. guide_movements é append-only (trigger bloqueia UPDATE/DELETE/TRUNCATE) e cada linha encadeia o hash da anterior.
--  4. Ciclo de quimioterapia: a guia de tratamento fica em CUSTÓDIA DE CICLO na Quimio, com check-in e baixa por sessão,
--     sem voltar à Central a cada ida.
--  5. LGPD (minimização): a guia é identificada pelo NOME do paciente (patient_name) e pelo código de pasta gerado pelo sistema.
--     Não se guarda matrícula, CPF, iniciais, diagnóstico nem outro dado pessoal. Só quem tem perfil ativo lê o nome
--     (anon nunca lê); e-mails/push/alertas levam apenas o código da guia, nunca o nome.
--
-- Ações além das 8 pedidas: session_checkin (check-in da sessão), mark_found (localização de guia suspeita) e
-- dispatch_cancel (despacho errado desfeito pelo remetente antes de ser recebido). Status extra: no_faturamento.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. UTILIDADES
-- ---------------------------------------------------------------------
create or replace function public._hoje() returns date language sql stable as $$
  select (now() at time zone public._fuso())::date $$;

create or replace function public._fmt_data(p date) returns text language sql immutable as $$
  select to_char(p, 'DD/MM/YYYY') $$;

-- código curto da pasta (vai no QR): 8 caracteres sem I, L, O, 0, 1
create or replace function public._novo_codigo_pasta() returns text
language plpgsql volatile security definer set search_path = public, extensions as $$
declare alfabeto constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'; r bytea; s text; i int;
begin
  loop
    r := gen_random_bytes(8); s := '';
    for i in 0..7 loop s := s || substr(alfabeto, (get_byte(r, i) % 31) + 1, 1); end loop;
    exit when not exists (select 1 from public.guides where folder_code = s);
  end loop;
  return s;
end $$;

-- Normalização para busca: minúsculas, sem acentos, espaços colapsados (imutável, usada em coluna gerada)
create or replace function public._norm_nome(p text) returns text language sql immutable as $$
  select btrim(regexp_replace(lower(translate(coalesce(p, ''),
    'ÁÀÂÃÄÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇÑáàâãäéèêëíìîïóòôõöúùûüçñ', 'AAAAAEEEEIIIIOOOOOUUUUCNaaaaaeeeeiiiiooooouuuucn')), '\s+', ' ', 'g')) $$;

-- Nome do paciente (única identificação pessoal guardada): 2 a 120 caracteres, só letras, espaço, apóstrofo, hífen e ponto.
-- Recusa dígitos (CPF, matrícula, telefone) e anotações. Devolve o nome com espaços normalizados e capitalização preservada.
create or replace function public._validar_nome_paciente(p text) returns text
language plpgsql immutable as $$
declare v text := btrim(regexp_replace(coalesce(p, ''), '\s+', ' ', 'g'));
begin
  if length(v) < 3 or length(v) > 120 or v !~ '^[[:alpha:]][[:alpha:]'' .-]*$' or v !~ '[[:alpha:]]{2}' then
    raise exception 'Nome do paciente inválido: informe somente o nome (letras), sem números, CPF, matrícula ou observações.';
  end if;
  return v;
end $$;

create or replace function public._validar_assinatura(p text) returns text
language plpgsql immutable as $$
begin
  if p is null or p = '' then return null; end if;
  if length(p) > 270000 or p !~ '^data:image/png;base64,iVBORw0KGgo[A-Za-z0-9+/=]*$' then
    raise exception 'Assinatura inválida ou grande demais.';
  end if;
  return p;
end $$;

create or replace function public._status_por_setor(p_code text) returns text language sql immutable as $$
  select case p_code when 'CENTRAL' then 'na_central' when 'RECEPCAO' then 'na_recepcao'
                     when 'QUIMIO' then 'em_tratamento' when 'FATURAMENTO' then 'no_faturamento' end $$;

-- Fluxos permitidos: consulta (Central → Recepção → Atendimento/Retorno → Central/Faturamento) e tratamento
create or replace function public._destino_permitido(p_tipo text, p_de text, p_para text) returns boolean
language sql immutable as $$
  select case p_tipo
    when 'consultation' then (p_de, p_para) in (('CENTRAL','RECEPCAO'), ('CENTRAL','FATURAMENTO'), ('RECEPCAO','CENTRAL'),
                                                ('RECEPCAO','FATURAMENTO'), ('FATURAMENTO','CENTRAL'))
    when 'treatment'    then (p_de, p_para) in (('CENTRAL','RECEPCAO'), ('CENTRAL','QUIMIO'), ('CENTRAL','FATURAMENTO'),
                                                ('RECEPCAO','QUIMIO'), ('RECEPCAO','CENTRAL'), ('QUIMIO','CENTRAL'),
                                                ('QUIMIO','RECEPCAO'), ('FATURAMENTO','CENTRAL'))
    else false end $$;

-- ---------------------------------------------------------------------
-- 2. TABELAS
-- ---------------------------------------------------------------------
-- Banco criado com a versão anterior (iniciais + matrícula): sem guias, troca as colunas; com guias, exige migração manual.
do $$
begin
  if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'guides' and column_name = 'patient_ref') then
    if exists (select 1 from public.guides) then
      raise exception 'Já existem guias no formato antigo (patient_ref). Migre manualmente: informe o nome de cada paciente antes de aplicar esta versão.';
    end if;
    drop view if exists public.v_guias_custodia;
    alter table public.guides drop column patient_mask, drop column patient_ref;
    alter table public.guides add column patient_name text not null;
    alter table public.guides add column patient_search text generated always as (public._norm_nome(patient_name)) stored;
  end if;
end $$;
drop function if exists public.guia_revelar_paciente(bigint, text);

create table if not exists public.guides (
  id                     bigint generated always as identity primary key,
  guide_number           text not null unique check (guide_number ~ '^[A-Z0-9][A-Z0-9./-]{2,39}$'),
  folder_code            text not null unique default public._novo_codigo_pasta() check (folder_code ~ '^[A-Z0-9]{8}$'),
  patient_name           text not null check (length(patient_name) between 3 and 120),   -- única identificação do paciente (LGPD)
  patient_search         text generated always as (public._norm_nome(patient_name)) stored,
  guide_type             text not null check (guide_type in ('consultation', 'treatment')),
  payer_type             text not null check (payer_type in ('SUS', 'convenio', 'particular')),
  payer_name             text check (payer_name is null or length(btrim(payer_name)) between 2 and 60),
  valid_until            date,
  total_sessions         int not null default 0 check (total_sessions between 0 and 500),
  used_sessions          int not null default 0 check (used_sessions >= 0),
  remaining_sessions     int generated always as (total_sessions - used_sessions) stored,
  current_status         text not null default 'na_central' check (current_status in
                           ('na_central', 'em_transito', 'na_recepcao', 'em_tratamento', 'aguardando_retorno',
                            'extraviada_suspeita', 'concluida', 'no_faturamento')),
  current_sector_id      bigint not null references public.sectors(id),
  current_holder_name    text not null check (length(btrim(current_holder_name)) >= 2),
  current_holder_user_id uuid references auth.users(id),
  -- trânsito (despachada e ainda não recebida)
  dispatch_to_sector_id  bigint references public.sectors(id),
  dispatched_at          timestamptz,
  dispatched_by_name     text,
  dispatched_by_user_id  uuid references auth.users(id),
  dispatch_is_return     boolean not null default false,
  status_antes_transito  text,
  -- retorno pendente
  return_to_sector_id    bigint references public.sectors(id),
  -- ciclo de quimioterapia
  cycle_custody          boolean not null default false,
  open_session_at        timestamptz,
  last_session_at        timestamptz,
  -- extravio
  missing_since          timestamptz,
  last_moved_at          timestamptz not null default now(),
  closed_at              timestamptz,
  created_at             timestamptz not null default now(),
  created_by             uuid references auth.users(id),
  check (used_sessions <= total_sessions),
  check (guide_type = 'treatment' or (total_sessions = 0 and used_sessions = 0)),
  check (guide_type = 'consultation' or total_sessions >= 1),
  check ((current_status = 'em_transito') = (dispatch_to_sector_id is not null)),
  check ((current_status = 'concluida') = (closed_at is not null)),
  check ((current_status = 'extraviada_suspeita') = (missing_since is not null)),
  check (not cycle_custody or guide_type = 'treatment'),
  check (open_session_at is null or cycle_custody)
);
create index if not exists ix_guides_status  on public.guides(current_status);
create index if not exists ix_guides_nome    on public.guides(patient_search text_pattern_ops);
create index if not exists ix_guides_setor   on public.guides(current_sector_id, current_status);
create index if not exists ix_guides_valid   on public.guides(valid_until) where current_status <> 'concluida';
create index if not exists ix_guides_moved   on public.guides(last_moved_at);

create table if not exists public.guide_movements (
  id                     bigint generated always as identity primary key,
  guide_id               bigint not null references public.guides(id),
  action                 text not null check (action in
                           ('create', 'dispatch', 'receive', 'session_checkin', 'session_consume', 'return_request',
                            'return_confirm', 'mark_missing', 'mark_found', 'close', 'dispatch_cancel')),
  from_sector_id         bigint references public.sectors(id),
  to_sector_id           bigint references public.sectors(id),
  handed_over_by         text,                                   -- quem entregou
  handed_over_by_user_id uuid,
  received_by            text,                                   -- quem recebeu
  received_by_user_id    uuid,
  actor_user_id          uuid not null,                          -- quem executou o ato no sistema
  actor_name             text not null,
  session_delta          int not null default 0,
  confirm_method         text not null check (confirm_method in ('pin', 'sessao')),
  signature_ref          text not null check (signature_ref ~ '^(pin|sessao)(\+png)?:[0-9a-f]{32}$'),
  notes                  text check (notes is null or length(notes) <= 500),
  status_after           text not null,
  holder_after           text not null,
  created_at             timestamptz not null default clock_timestamp(),
  prev_hash              text not null default repeat('0', 64),
  hash                   text not null default repeat('0', 64),
  check (action <> 'create' or (to_sector_id is not null and received_by is not null)),
  check (action <> 'dispatch' or (from_sector_id is not null and to_sector_id is not null and from_sector_id <> to_sector_id
                                  and handed_over_by is not null and received_by is null)),
  check (action not in ('receive', 'return_confirm', 'mark_found') or (from_sector_id is not null and to_sector_id is not null
                                  and handed_over_by is not null and received_by is not null)),
  check (action not in ('mark_missing', 'return_request', 'dispatch_cancel', 'close', 'session_checkin', 'session_consume')
         or from_sector_id is not null),
  check (action in ('mark_found', 'dispatch_cancel') or handed_over_by_user_id is null or received_by_user_id is null
         or handed_over_by_user_id <> received_by_user_id),
  check (action <> 'session_consume' or session_delta = 1),
  check (action = 'session_consume' or session_delta = 0)
);
create index if not exists ix_mov_guia  on public.guide_movements(guide_id, id);
create index if not exists ix_mov_quando on public.guide_movements(created_at desc);
create index if not exists ix_mov_ator  on public.guide_movements(actor_user_id, created_at desc);

create table if not exists public.guide_signatures (
  id          bigint generated always as identity primary key,
  movement_id bigint not null unique references public.guide_movements(id),
  mode        text not null check (mode in ('desenhada', 'digitada')),
  png         text not null check (length(png) <= 270000 and png ~ '^data:image/png;base64,iVBORw0KGgo[A-Za-z0-9+/=]*$'),
  created_at  timestamptz not null default now()
);

-- Pendências, SLA e notificações (a lógica que as gera está em 03_alertas_conciliacao.sql)
create table if not exists public.guide_alerts (
  id              bigint generated always as identity primary key,
  guide_id        bigint not null references public.guides(id),
  kind            text not null check (kind in ('sla_estourado', 'transito_parado', 'sessao_sem_baixa', 'saldo_zerado', 'saldo_baixo',
                    'validade_proxima', 'guia_vencida', 'fim_turno_sem_retorno', 'parada_longa', 'extraviada_suspeita',
                    'ciclo_parado', 'pendencia_manual')),
  severity        text not null default 'atencao' check (severity in ('info', 'atencao', 'critico')),
  sector_id       bigint references public.sectors(id),          -- setor responsável por agir
  message         text not null check (length(message) <= 300),  -- sem dados do paciente
  created_at      timestamptz not null default now(),
  resolved_at     timestamptz,
  resolved_by     uuid,
  resolution      text check (resolution is null or resolution in ('auto', 'manual')),
  resolution_note text,
  email_status    text not null default 'pendente' check (email_status in ('pendente', 'enviado', 'erro', 'nao_aplica')),
  email_tentativas int not null default 0,
  email_erro      text,
  push_enviado_em timestamptz
);
create unique index if not exists ux_alert_aberto on public.guide_alerts(guide_id, kind) where resolved_at is null;
create index if not exists ix_alert_abertos on public.guide_alerts(sector_id) where resolved_at is null;

-- ---------------------------------------------------------------------
-- 3. TRIGGERS
-- ---------------------------------------------------------------------
-- guides: campos originais imutáveis, concluída é terminal, sessões nunca diminuem, sem DELETE/TRUNCATE
create or replace function public._guides_guarda() returns trigger language plpgsql as $$
begin
  if new.id is distinct from old.id or new.guide_number is distinct from old.guide_number
     or new.folder_code is distinct from old.folder_code or new.guide_type is distinct from old.guide_type
     or new.created_at is distinct from old.created_at or new.created_by is distinct from old.created_by then
    raise exception 'Campos originais da guia (número, código da pasta, tipo, criação) são imutáveis.' using errcode = '42501';
  end if;
  if old.current_status = 'concluida' then
    raise exception 'Guia concluída não pode mais ser alterada.' using errcode = '42501';
  end if;
  if new.used_sessions < old.used_sessions then
    raise exception 'O número de sessões utilizadas não pode diminuir.' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists trg_guides_guarda on public.guides;
create trigger trg_guides_guarda before update on public.guides for each row execute function public._guides_guarda();
drop trigger if exists trg_guides_sem_delete on public.guides;
create trigger trg_guides_sem_delete before delete on public.guides for each row execute function public._bloquear_alteracao();
drop trigger if exists trg_guides_sem_truncate on public.guides;
create trigger trg_guides_sem_truncate before truncate on public.guides for each statement execute function public._bloquear_alteracao();

-- guide_movements: hash encadeado por guia + imutável
create or replace function public._mov_hash() returns trigger language plpgsql security definer set search_path = public, extensions as $$
declare v_prev text;
begin
  select hash into v_prev from public.guide_movements where guide_id = new.guide_id order by id desc limit 1;
  new.prev_hash := coalesce(v_prev, repeat('0', 64));
  new.created_at := coalesce(new.created_at, clock_timestamp());
  new.hash := encode(digest(concat_ws('|', new.prev_hash, new.guide_id, new.action, coalesce(new.from_sector_id::text, ''),
      coalesce(new.to_sector_id::text, ''), coalesce(new.handed_over_by, ''), coalesce(new.received_by, ''), new.actor_user_id,
      new.session_delta, new.signature_ref, coalesce(new.notes, ''), new.status_after, new.holder_after,
      to_char(new.created_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US')), 'sha256'), 'hex');
  return new;
end $$;
drop trigger if exists trg_mov_hash on public.guide_movements;
create trigger trg_mov_hash before insert on public.guide_movements for each row execute function public._mov_hash();

do $$
declare t text;
begin
  foreach t in array array['guide_movements', 'guide_signatures'] loop
    execute format('drop trigger if exists trg_%1$s_imutavel on public.%1$s', t);
    execute format('create trigger trg_%1$s_imutavel before update or delete on public.%1$s
                    for each row execute function public._bloquear_alteracao()', t);
    execute format('drop trigger if exists trg_%1$s_sem_truncate on public.%1$s', t);
    execute format('create trigger trg_%1$s_sem_truncate before truncate on public.%1$s
                    for each statement execute function public._bloquear_alteracao()', t);
  end loop;
end $$;
drop trigger if exists trg_alert_sem_delete on public.guide_alerts;
create trigger trg_alert_sem_delete before delete on public.guide_alerts for each row execute function public._bloquear_alteracao();

-- alertas: só os campos de resolução/notificação mudam
create or replace function public._alert_guarda() returns trigger language plpgsql as $$
begin
  if new.guide_id is distinct from old.guide_id or new.kind is distinct from old.kind or new.created_at is distinct from old.created_at then
    raise exception 'Campos originais do alerta são imutáveis.' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists trg_alert_guarda on public.guide_alerts;
create trigger trg_alert_guarda before update on public.guide_alerts for each row execute function public._alert_guarda();

-- ---------------------------------------------------------------------
-- 4. RLS E PRIVILÉGIOS (só perfil ativo lê; anon nunca)
-- ---------------------------------------------------------------------
alter table public.guides           enable row level security;
alter table public.guide_movements  enable row level security;
alter table public.guide_signatures enable row level security;
alter table public.guide_alerts     enable row level security;

drop policy if exists guides_ler on public.guides;
create policy guides_ler on public.guides for select to authenticated using (public.meu_papel() is not null);
drop policy if exists mov_ler on public.guide_movements;
create policy mov_ler on public.guide_movements for select to authenticated using (public.meu_papel() is not null);
drop policy if exists assin_ler on public.guide_signatures;
create policy assin_ler on public.guide_signatures for select to authenticated
  using (public.meu_papel() in ('central_guias', 'gestor', 'admin'));
drop policy if exists alert_ler on public.guide_alerts;
create policy alert_ler on public.guide_alerts for select to authenticated using (public.meu_papel() is not null);

revoke all on public.guides, public.guide_movements, public.guide_signatures, public.guide_alerts from anon, authenticated;
grant select (id, guide_number, folder_code, patient_name, patient_search, guide_type, payer_type, payer_name, valid_until, total_sessions, used_sessions,
              remaining_sessions, current_status, current_sector_id, current_holder_name, current_holder_user_id, dispatch_to_sector_id,
              dispatched_at, dispatched_by_name, dispatch_is_return, return_to_sector_id, cycle_custody, open_session_at, last_session_at,
              missing_since, last_moved_at, closed_at, created_at, created_by) on public.guides to authenticated;
grant select on public.guide_movements, public.guide_signatures, public.guide_alerts to authenticated;

-- ---------------------------------------------------------------------
-- 5. VISÃO DA CUSTÓDIA ("quem está com o quê"), sem dados do paciente
-- ---------------------------------------------------------------------
drop view if exists public.v_guias_custodia;
create view public.v_guias_custodia with (security_invoker = true) as
select g.id, g.guide_number, g.folder_code, g.patient_name, g.patient_search, g.guide_type, g.payer_type, g.payer_name, g.valid_until,
       g.total_sessions, g.used_sessions, g.remaining_sessions, g.current_status,
       g.current_sector_id, s.code as sector_code, s.name as sector_name,
       g.current_holder_name, g.current_holder_user_id,
       g.dispatch_to_sector_id, ds.code as dispatch_to_code, ds.name as dispatch_to_name, g.dispatched_at, g.dispatched_by_name,
       g.dispatch_is_return, g.return_to_sector_id, rs.code as return_to_code,
       g.cycle_custody, g.open_session_at, g.last_session_at, g.missing_since, g.last_moved_at, g.created_at, g.closed_at,
       round((extract(epoch from (now() - g.last_moved_at)) / 3600.0)::numeric, 1) as horas_parada,
       (g.valid_until - public._hoje()) as dias_para_vencer,
       case when g.current_status = 'concluida' then null
            when g.current_status = 'em_transito' then public._param('transito_max_horas', '4')::numeric
            when g.cycle_custody and g.open_session_at is not null then s.sla_hours
            when g.cycle_custody then null
            when g.current_status = 'extraviada_suspeita' then null
            else s.sla_hours end as limite_horas,
       (select count(*) from public.guide_alerts a where a.guide_id = g.id and a.resolved_at is null)::int as alertas_abertos
  from public.guides g
  join public.sectors s on s.id = g.current_sector_id
  left join public.sectors ds on ds.id = g.dispatch_to_sector_id
  left join public.sectors rs on rs.id = g.return_to_sector_id;
grant select on public.v_guias_custodia to authenticated;

-- ---------------------------------------------------------------------
-- 6. NÚCLEO DAS MOVIMENTAÇÕES (funções internas)
-- ---------------------------------------------------------------------
create or replace function public._travar_guia(p_id bigint) returns public.guides
language plpgsql security definer set search_path = public as $$
declare g public.guides%rowtype;
begin
  select * into g from public.guides where id = p_id for update;
  if not found then raise exception 'Guia não encontrada.'; end if;
  return g;
end $$;

-- grava a movimentação (+ assinatura desenhada/digitada) e a auditoria global; devolve o id da movimentação
create or replace function public._registrar_mov(
  p_g public.guides, p_action text, p_from bigint, p_to bigint,
  p_entregue text, p_entregue_uid uuid, p_recebido text, p_recebido_uid uuid,
  p_ator public.perfis, p_delta int, p_metodo text, p_png text, p_notas text, p_status_depois text, p_holder_depois text,
  p_modo_assin text default 'desenhada')
returns bigint language plpgsql security definer set search_path = public, extensions as $$
declare v_id bigint; v_selo text; v_ref text; v_modo text;
begin
  v_selo := encode(digest(concat_ws('|', p_g.id, p_action, p_ator.user_id, clock_timestamp()::text, coalesce(md5(p_png), '')), 'sha256'), 'hex');
  v_ref := p_metodo || case when p_png is not null then '+png' else '' end || ':' || substr(v_selo, 1, 32);
  insert into public.guide_movements (guide_id, action, from_sector_id, to_sector_id, handed_over_by, handed_over_by_user_id,
         received_by, received_by_user_id, actor_user_id, actor_name, session_delta, confirm_method, signature_ref, notes,
         status_after, holder_after)
  values (p_g.id, p_action, p_from, p_to, p_entregue, p_entregue_uid, p_recebido, p_recebido_uid, p_ator.user_id, p_ator.nome,
          p_delta, p_metodo, v_ref, nullif(btrim(p_notas), ''), p_status_depois, p_holder_depois)
  returning id into v_id;
  if p_png is not null then
    v_modo := case when p_modo_assin = 'digitada' then 'digitada' else 'desenhada' end;
    insert into public.guide_signatures (movement_id, mode, png) values (v_id, v_modo, p_png);
  end if;
  perform public._auditar(p_ator.user_id, p_ator.nome, 'GUIA_' || upper(p_action), p_g.id,
            jsonb_build_object('guia', p_g.guide_number, 'de', p_from, 'para', p_to, 'status', p_status_depois, 'mov', v_id));
  return v_id;
end $$;

-- recalcula os alertas da guia, se a migração 03 já estiver instalada
create or replace function public._pos_movimento(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if to_regprocedure('public._sync_alertas(bigint)') is not null then
    execute 'select public._sync_alertas($1)' using p_id;
  end if;
end $$;

create or replace function public._guia_json(p_id bigint) returns jsonb
language sql stable security definer set search_path = public as $$
  select to_jsonb(v) from public.v_guias_custodia v where v.id = p_id $$;

-- só o setor que está com a guia pode movimentá-la
create or replace function public._exigir_detentor(p_a public.perfis, p_g public.guides) returns void
language plpgsql stable security definer set search_path = public as $$
declare v_setor text; v_dest text;
begin
  if p_g.current_status = 'concluida' then raise exception 'A guia % já foi concluída.', p_g.guide_number; end if;
  if p_g.current_status = 'extraviada_suspeita' then
    raise exception 'A guia % está marcada como EXTRAVIADA (suspeita). Localize-a antes de movimentar.', p_g.guide_number;
  end if;
  if p_g.current_status = 'em_transito' then
    select name into v_dest from public.sectors where id = p_g.dispatch_to_sector_id;
    raise exception 'A guia % está em trânsito para % (entregue por %). Aguarde o recebimento.', p_g.guide_number, v_dest, p_g.dispatched_by_name;
  end if;
  if p_a.sector_id is distinct from p_g.current_sector_id then
    select name into v_setor from public.sectors where id = p_g.current_sector_id;
    raise exception 'A guia % está em % com %. Só o setor que a detém pode movimentá-la.', p_g.guide_number, v_setor, p_g.current_holder_name;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 7. CRIAR GUIA
-- ---------------------------------------------------------------------
create or replace function public._criar_guia(
  a public.perfis, p_numero text, p_paciente text, p_tipo text, p_pagador text, p_pagador_nome text,
  p_validade date, p_sessoes int, p_metodo text, p_notas text) returns public.guides
language plpgsql security definer set search_path = public, extensions as $$
declare v_num text := upper(btrim(coalesce(p_numero, ''))); v_ref text; g public.guides%rowtype; v_central bigint; v_sess int; v_pasta text;
begin
  v_pasta := public._novo_codigo_pasta();
  if v_num = '' then v_num := 'S-' || v_pasta;      -- número do papel é opcional: o sistema gera o identificador
  elsif v_num !~ '^[A-Z0-9][A-Z0-9./-]{2,39}$' then
    raise exception 'Número da guia inválido (3 a 40 caracteres: letras, números, ponto, barra ou hífen).';
  end if;
  v_ref := public._validar_nome_paciente(p_paciente);
  if p_tipo not in ('consultation', 'treatment') then raise exception 'Tipo da guia inválido (consulta ou tratamento).'; end if;
  if p_pagador not in ('SUS', 'convenio', 'particular') then raise exception 'Origem do pagamento inválida (SUS, convênio ou particular).'; end if;
  if p_validade is not null and p_validade < public._hoje() then
    raise exception 'A validade (%) já passou.', public._fmt_data(p_validade);
  end if;
  v_sess := case when p_tipo = 'treatment' then coalesce(p_sessoes, 0) else 0 end;
  if p_tipo = 'treatment' and v_sess not between 1 and 500 then raise exception 'Informe o total de sessões do tratamento (1 a 500).'; end if;
  if exists (select 1 from public.guides where guide_number = v_num) then
    raise exception 'Já existe uma guia com o número %.', v_num;
  end if;
  select id into v_central from public.sectors where code = 'CENTRAL';
  insert into public.guides (guide_number, folder_code, patient_name, guide_type, payer_type, payer_name, valid_until, total_sessions,
                             current_status, current_sector_id, current_holder_name, current_holder_user_id, created_by)
  values (v_num, v_pasta, v_ref, p_tipo, p_pagador, nullif(btrim(p_pagador_nome), ''), p_validade, v_sess,
          'na_central', v_central, a.nome, a.user_id, a.user_id)
  returning * into g;
  -- convênio padrão pelo tipo de pagador (SUS / Particular); a coluna convenio_id nasce na migração 09
  begin
    execute 'update public.guides set convenio_id = (select id from public.convenios where nome_norm = $1) where id = $2 and $1 is not null'
      using case p_pagador when 'SUS' then 'sus' when 'particular' then 'particular' end, g.id;
  exception when undefined_table or undefined_column then null; end;
  perform public._registrar_mov(g, 'create', null, v_central, null, null, a.nome, a.user_id, a, 0, p_metodo, null, p_notas, 'na_central', a.nome);
  perform public._pos_movimento(g.id);
  return g;
end $$;

create or replace function public.guia_criar(
  p_patient_name text, p_guide_type text, p_payer_type text, p_guide_number text default null, p_payer_name text default null,
  p_valid_until date default null, p_total_sessions int default null, p_pin text default null, p_notas text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias']); c record; g public.guides%rowtype;
begin
  if public.meu_setor_codigo() <> 'CENTRAL' then raise exception 'Só a Central de Guias abre guias.'; end if;
  select * into c from public._confirmar(a.user_id, p_pin, false);
  if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
  g := public._criar_guia(a, p_guide_number, p_patient_name, p_guide_type, p_payer_type, p_payer_name, p_valid_until, p_total_sessions, c.metodo, p_notas);
  return jsonb_build_object('ok', true, 'guia', public._guia_json(g.id));
end $$;

-- ---------------------------------------------------------------------
-- 8. DESPACHAR (quem entrega assina)
-- ---------------------------------------------------------------------
create or replace function public._despachar(
  a public.perfis, g public.guides, p_destino text, p_metodo text, p_png text, p_notas text, p_eh_retorno boolean,
  p_modo_assin text default 'desenhada') returns void
language plpgsql security definer set search_path = public as $$
declare v_dest public.sectors%rowtype; v_cur public.sectors%rowtype;
begin
  select * into v_cur  from public.sectors where id = g.current_sector_id;
  select * into v_dest from public.sectors where code = upper(coalesce(p_destino, '')) and active;
  if not found then raise exception 'Setor de destino inválido.'; end if;
  if v_dest.id = v_cur.id then raise exception 'A guia já está em %.', v_cur.name; end if;
  if not public._destino_permitido(g.guide_type, v_cur.code, v_dest.code) then
    raise exception 'Fluxo não permitido para guia de %: % → %.', case g.guide_type when 'treatment' then 'tratamento' else 'consulta' end, v_cur.name, v_dest.name;
  end if;
  if g.current_status = 'aguardando_retorno' and g.return_to_sector_id is distinct from v_dest.id then
    raise exception 'Esta guia aguarda retorno para %.', (select name from public.sectors where id = g.return_to_sector_id);
  end if;
  if g.open_session_at is not null then
    raise exception 'Há uma sessão com check-in aberto desde %. Registre a baixa antes de despachar.', to_char(g.open_session_at at time zone public._fuso(), 'DD/MM HH24:MI');
  end if;
  if v_dest.code = 'QUIMIO' then
    if g.remaining_sessions <= 0 then raise exception 'A guia % está com saldo de sessões ZERADO; não pode ir à Quimioterapia.', g.guide_number; end if;
    if g.valid_until is not null and g.valid_until < public._hoje() then
      raise exception 'A guia % VENCEU em %; renove-a antes de enviar à Quimioterapia.', g.guide_number, public._fmt_data(g.valid_until);
    end if;
  end if;
  update public.guides set current_status = 'em_transito', status_antes_transito = g.current_status,
         dispatch_to_sector_id = v_dest.id, dispatched_at = clock_timestamp(), dispatched_by_name = a.nome,
         dispatched_by_user_id = a.user_id, dispatch_is_return = p_eh_retorno,
         current_holder_name = a.nome, current_holder_user_id = a.user_id, cycle_custody = false,
         last_moved_at = clock_timestamp()
   where id = g.id;
  perform public._registrar_mov(g, 'dispatch', v_cur.id, v_dest.id, a.nome, a.user_id, null, null, a, 0, p_metodo, p_png, p_notas, 'em_transito', a.nome, p_modo_assin);
end $$;

create or replace function public.guia_despachar(p_guide bigint, p_destino text, p_pin text default null, p_notas text default null, p_png text default null,
                                                 p_modo_assin text default 'desenhada') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'recepcao', 'quimio']);
        g public.guides%rowtype; c record; v_png text := public._validar_assinatura(p_png);
begin
  g := public._travar_guia(p_guide);
  perform public._exigir_detentor(a, g);
  select * into c from public._confirmar(a.user_id, p_pin, public._param('pin_obrigatorio_transferencia', 'true') = 'true');
  if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
  perform public._despachar(a, g, p_destino, c.metodo, v_png, p_notas, g.current_status = 'aguardando_retorno', p_modo_assin);
  perform public._pos_movimento(g.id);
  return jsonb_build_object('ok', true, 'guia', public._guia_json(g.id));
end $$;

-- ---------------------------------------------------------------------
-- 9. RECEBER (quem recebe assina; é aqui que a custódia muda de dono)
-- ---------------------------------------------------------------------
create or replace function public.guia_receber(p_guide bigint, p_pin text default null, p_png text default null, p_notas text default null,
                                               p_modo_assin text default 'desenhada') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'recepcao', 'quimio']);
        g public.guides%rowtype; c record; v_png text := public._validar_assinatura(p_png);
        v_dest public.sectors%rowtype; v_orig public.sectors%rowtype; v_status text; v_acao text; v_ciclo boolean;
begin
  g := public._travar_guia(p_guide);
  if g.current_status <> 'em_transito' then
    raise exception 'A guia % não está em trânsito (situação: %); não há o que receber.', g.guide_number, g.current_status;
  end if;
  select * into v_dest from public.sectors where id = g.dispatch_to_sector_id;
  select * into v_orig from public.sectors where id = g.current_sector_id;
  if a.sector_id is distinct from v_dest.id then
    raise exception 'A guia % está a caminho de % (entregue por %); o seu setor não é o destino.', g.guide_number, v_dest.name, g.dispatched_by_name;
  end if;
  if a.user_id = g.dispatched_by_user_id then raise exception 'Quem despachou a guia não pode recebê-la: o recebimento precisa de outra pessoa.'; end if;
  if public._param('assinatura_obrigatoria', 'false') = 'true' and v_png is null then
    raise exception 'O recebimento exige assinatura (desenhada ou digitada).';
  end if;
  select * into c from public._confirmar(a.user_id, p_pin, public._param('pin_obrigatorio_transferencia', 'true') = 'true');
  if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
  v_status := public._status_por_setor(v_dest.code);
  v_ciclo  := v_dest.code = 'QUIMIO' and g.guide_type = 'treatment';
  v_acao   := case when g.dispatch_is_return then 'return_confirm' else 'receive' end;
  update public.guides set current_status = v_status, current_sector_id = v_dest.id, current_holder_name = a.nome,
         current_holder_user_id = a.user_id, dispatch_to_sector_id = null, dispatched_at = null, dispatched_by_name = null,
         dispatched_by_user_id = null, dispatch_is_return = false, status_antes_transito = null, return_to_sector_id = null,
         cycle_custody = v_ciclo, last_moved_at = clock_timestamp()
   where id = g.id;
  perform public._registrar_mov(g, v_acao, v_orig.id, v_dest.id, g.dispatched_by_name, g.dispatched_by_user_id, a.nome, a.user_id,
                                a, 0, c.metodo, v_png, p_notas, v_status, a.nome, p_modo_assin);
  perform public._pos_movimento(g.id);
  return jsonb_build_object('ok', true, 'acao', v_acao, 'guia', public._guia_json(g.id));
end $$;

-- desfaz um despacho errado (só antes de ser recebido; quem despachou ou colega do mesmo setor)
create or replace function public.guia_cancelar_despacho(p_guide bigint, p_motivo text, p_pin text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'recepcao', 'quimio']);
        g public.guides%rowtype; c record; v_status text; v_ciclo boolean;
begin
  g := public._travar_guia(p_guide);
  if g.current_status <> 'em_transito' then raise exception 'A guia não está em trânsito.'; end if;
  if a.sector_id is distinct from g.current_sector_id then raise exception 'Só o setor que despachou pode cancelar o despacho.'; end if;
  if length(btrim(coalesce(p_motivo, ''))) < 5 then raise exception 'Informe o motivo do cancelamento (mínimo 5 caracteres).'; end if;
  select * into c from public._confirmar(a.user_id, p_pin, public._param('pin_obrigatorio_transferencia', 'true') = 'true');
  if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
  -- despacho de retorno cancelado: volta à custódia normal do setor (o retorno pode ser pedido de novo, com outro destino)
  v_status := case when g.dispatch_is_return then public._status_por_setor((select code from public.sectors where id = g.current_sector_id))
                   else coalesce(g.status_antes_transito, public._status_por_setor((select code from public.sectors where id = g.current_sector_id))) end;
  v_ciclo := v_status = 'em_tratamento' and g.guide_type = 'treatment';
  update public.guides set current_status = v_status, dispatch_to_sector_id = null, dispatched_at = null, dispatched_by_name = null,
         dispatched_by_user_id = null, dispatch_is_return = false, status_antes_transito = null, cycle_custody = v_ciclo,
         return_to_sector_id = case when g.dispatch_is_return then null else g.return_to_sector_id end, current_holder_name = a.nome, current_holder_user_id = a.user_id, last_moved_at = clock_timestamp()
   where id = g.id;
  perform public._registrar_mov(g, 'dispatch_cancel', g.current_sector_id, g.dispatch_to_sector_id, g.dispatched_by_name, g.dispatched_by_user_id,
                                a.nome, a.user_id, a, 0, c.metodo, null, p_motivo, v_status, a.nome);
  perform public._pos_movimento(g.id);
  return jsonb_build_object('ok', true, 'guia', public._guia_json(g.id));
end $$;

-- ---------------------------------------------------------------------
-- 10. RETORNO (solicitar / devolver de uma vez)
-- ---------------------------------------------------------------------
create or replace function public._solicitar_retorno(a public.perfis, g public.guides, p_destino text, p_metodo text, p_notas text) returns void
language plpgsql security definer set search_path = public as $$
declare v_dest public.sectors%rowtype; v_cur public.sectors%rowtype;
begin
  select * into v_cur  from public.sectors where id = g.current_sector_id;
  select * into v_dest from public.sectors where code = upper(coalesce(p_destino, 'CENTRAL')) and active;
  if not found then raise exception 'Setor de retorno inválido.'; end if;
  if v_dest.code not in ('CENTRAL', 'FATURAMENTO') then raise exception 'A guia só retorna à Central ou ao Faturamento.'; end if;
  if v_cur.code = 'CENTRAL' then raise exception 'A guia já está na Central.'; end if;
  if not public._destino_permitido(g.guide_type, v_cur.code, v_dest.code) then
    raise exception 'Retorno não permitido: % → %.', v_cur.name, v_dest.name;
  end if;
  if g.open_session_at is not null then raise exception 'Há uma sessão com check-in aberto. Registre a baixa antes de devolver.'; end if;
  update public.guides set current_status = 'aguardando_retorno', return_to_sector_id = v_dest.id,
         current_holder_name = a.nome, current_holder_user_id = a.user_id, last_moved_at = clock_timestamp() where id = g.id;
  perform public._registrar_mov(g, 'return_request', v_cur.id, v_dest.id, null, null, null, null, a, 0, p_metodo, null, p_notas, 'aguardando_retorno', a.nome);
end $$;

create or replace function public.guia_solicitar_retorno(p_guide bigint, p_destino text default 'CENTRAL', p_notas text default null, p_pin text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'recepcao', 'quimio']);
        g public.guides%rowtype; c record;
begin
  g := public._travar_guia(p_guide);
  perform public._exigir_detentor(a, g);
  if g.current_status = 'aguardando_retorno' then raise exception 'A guia já aguarda retorno.'; end if;
  select * into c from public._confirmar(a.user_id, p_pin, false);
  if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
  perform public._solicitar_retorno(a, g, p_destino, c.metodo, p_notas);
  perform public._pos_movimento(g.id);
  return jsonb_build_object('ok', true, 'guia', public._guia_json(g.id));
end $$;

-- botão "Devolver p/ Central": solicita o retorno (se ainda não pedido) e despacha, num só ato e com um só PIN
create or replace function public.guia_devolver(p_guide bigint, p_destino text default 'CENTRAL', p_pin text default null, p_notas text default null, p_png text default null,
                                                p_modo_assin text default 'desenhada') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'recepcao', 'quimio']);
        g public.guides%rowtype; c record; v_png text := public._validar_assinatura(p_png);
begin
  g := public._travar_guia(p_guide);
  perform public._exigir_detentor(a, g);
  select * into c from public._confirmar(a.user_id, p_pin, public._param('pin_obrigatorio_transferencia', 'true') = 'true');
  if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
  if g.current_status <> 'aguardando_retorno' then
    perform public._solicitar_retorno(a, g, p_destino, c.metodo, p_notas);
    g := public._travar_guia(p_guide);
  end if;
  perform public._despachar(a, g, p_destino, c.metodo, v_png, p_notas, true, p_modo_assin);
  perform public._pos_movimento(g.id);
  return jsonb_build_object('ok', true, 'guia', public._guia_json(g.id));
end $$;

-- ---------------------------------------------------------------------
-- 11. QUIMIOTERAPIA: CHECK-IN E BAIXA DE SESSÃO (custódia de ciclo)
-- ---------------------------------------------------------------------
create or replace function public.guia_registrar_sessao(p_guide bigint, p_modo text default 'baixa', p_pin text default null,
                                                        p_notas text default null, p_forcar boolean default false) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['quimio']);
        g public.guides%rowtype; c record; v_central bigint; v_status text; v_rest int;
begin
  if p_modo not in ('checkin', 'baixa') then raise exception 'Modo inválido (checkin ou baixa).'; end if;
  g := public._travar_guia(p_guide);
  perform public._exigir_detentor(a, g);
  if g.guide_type <> 'treatment' or not g.cycle_custody or g.current_status <> 'em_tratamento' then
    raise exception 'A guia % não está em custódia de ciclo na Quimioterapia.', g.guide_number;
  end if;
  if g.remaining_sessions <= 0 then raise exception 'A guia % não tem saldo de sessões.', g.guide_number; end if;
  if g.valid_until is not null and g.valid_until < public._hoje() then
    raise exception 'A guia % VENCEU em %. Devolva à Central para renovação.', g.guide_number, public._fmt_data(g.valid_until);
  end if;
  if p_modo = 'checkin' and g.open_session_at is not null then
    raise exception 'A sessão já tem check-in desde % (por %).', to_char(g.open_session_at at time zone public._fuso(), 'DD/MM HH24:MI'), g.current_holder_name;
  end if;
  if p_modo = 'baixa' and not coalesce(p_forcar, false) and g.last_session_at is not null
     and g.last_session_at > now() - interval '10 minutes' then
    raise exception 'Já houve baixa de sessão nesta guia às % (há menos de 10 minutos). Confirme para registrar outra.',
      to_char(g.last_session_at at time zone public._fuso(), 'HH24:MI');
  end if;
  select * into c from public._confirmar(a.user_id, p_pin, public._param('pin_obrigatorio_sessao', 'false') = 'true');
  if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;

  if p_modo = 'checkin' then
    update public.guides set open_session_at = clock_timestamp(), current_holder_name = a.nome, current_holder_user_id = a.user_id,
           last_moved_at = clock_timestamp() where id = g.id;
    perform public._registrar_mov(g, 'session_checkin', g.current_sector_id, g.current_sector_id, null, null, null, null, a, 0, c.metodo, null,
                                  p_notas, 'em_tratamento', a.nome);
  else
    v_rest := g.remaining_sessions - 1;
    v_status := case when v_rest = 0 then 'aguardando_retorno' else 'em_tratamento' end;
    select id into v_central from public.sectors where code = 'CENTRAL';
    update public.guides set used_sessions = used_sessions + 1, open_session_at = null, last_session_at = clock_timestamp(),
           current_status = v_status, return_to_sector_id = case when v_rest = 0 then v_central else null end,
           current_holder_name = a.nome, current_holder_user_id = a.user_id, last_moved_at = clock_timestamp()
     where id = g.id;
    perform public._registrar_mov(g, 'session_consume', g.current_sector_id, g.current_sector_id, null, null, null, null, a, 1, c.metodo, null,
                                  p_notas, v_status, a.nome);
  end if;
  perform public._pos_movimento(g.id);
  return jsonb_build_object('ok', true, 'saldo', (select remaining_sessions from public.guides where id = g.id), 'guia', public._guia_json(g.id));
end $$;

-- ---------------------------------------------------------------------
-- 12. EXTRAVIO / PENDÊNCIA / LOCALIZAÇÃO
-- ---------------------------------------------------------------------
-- marca a guia como extraviada (suspeita); o último responsável continua registrado como dono conhecido
create or replace function public._marcar_extravio(a public.perfis, g public.guides, p_metodo text, p_notas text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if g.current_status = 'extraviada_suspeita' then raise exception 'A guia já está marcada como extraviada.'; end if;
  if g.current_status = 'concluida' then raise exception 'A guia já foi concluída.'; end if;
  update public.guides set current_status = 'extraviada_suspeita', missing_since = clock_timestamp(), status_antes_transito = null,
         dispatch_to_sector_id = null, dispatched_at = null, dispatched_by_name = null, dispatched_by_user_id = null,
         dispatch_is_return = false, cycle_custody = false, open_session_at = null, last_moved_at = clock_timestamp()
   where id = g.id;
  perform public._registrar_mov(g, 'mark_missing', g.current_sector_id, g.current_sector_id, g.current_holder_name, g.current_holder_user_id,
                                null, null, a, 0, p_metodo, null, p_notas, 'extraviada_suspeita', g.current_holder_name);
end $$;

create or replace function public.guia_reportar(p_guide bigint, p_tipo text, p_notas text, p_pin text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(); g public.guides%rowtype; c record;
begin
  if p_tipo not in ('extravio', 'pendencia') then raise exception 'Tipo inválido (extravio ou pendência).'; end if;
  if length(btrim(coalesce(p_notas, ''))) < 5 then raise exception 'Descreva o que aconteceu (mínimo 5 caracteres).'; end if;
  g := public._travar_guia(p_guide);
  if g.current_status = 'concluida' then raise exception 'A guia já foi concluída.'; end if;
  select * into c from public._confirmar(a.user_id, p_pin, false);
  if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
  if p_tipo = 'pendencia' then
    insert into public.guide_alerts (guide_id, kind, severity, sector_id, message)
    values (g.id, 'pendencia_manual', 'atencao', g.current_sector_id, left('Pendência informada por ' || a.nome || ': ' || btrim(p_notas), 300))
    on conflict (guide_id, kind) where resolved_at is null do update set message = excluded.message, email_status = 'pendente';
    perform public._auditar(a.user_id, a.nome, 'GUIA_PENDENCIA', g.id, jsonb_build_object('guia', g.guide_number));
    return jsonb_build_object('ok', true, 'guia', public._guia_json(g.id));
  end if;
  perform public._marcar_extravio(a, g, c.metodo, p_notas);
  perform public._pos_movimento(g.id);
  return jsonb_build_object('ok', true, 'guia', public._guia_json(g.id));
end $$;

-- quem encontra a guia passa a ser o dono (registra último dono conhecido → quem achou)
create or replace function public.guia_localizar(p_guide bigint, p_notas text default null, p_pin text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'recepcao', 'quimio']);
        g public.guides%rowtype; c record; v_dest public.sectors%rowtype; v_status text;
begin
  g := public._travar_guia(p_guide);
  if g.current_status <> 'extraviada_suspeita' then raise exception 'A guia não está marcada como extraviada.'; end if;
  select * into v_dest from public.sectors where id = a.sector_id;
  if v_dest.code = 'QUIMIO' and g.guide_type <> 'treatment' then raise exception 'Guia de consulta não pode ficar na Quimioterapia.'; end if;
  select * into c from public._confirmar(a.user_id, p_pin, public._param('pin_obrigatorio_transferencia', 'true') = 'true');
  if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
  v_status := public._status_por_setor(v_dest.code);
  update public.guides set current_status = v_status, current_sector_id = v_dest.id, current_holder_name = a.nome, current_holder_user_id = a.user_id,
         missing_since = null, return_to_sector_id = null, cycle_custody = (v_dest.code = 'QUIMIO' and g.guide_type = 'treatment'),
         last_moved_at = clock_timestamp()
   where id = g.id;
  perform public._registrar_mov(g, 'mark_found', g.current_sector_id, v_dest.id, g.current_holder_name, g.current_holder_user_id, a.nome, a.user_id,
                                a, 0, c.metodo, null, p_notas, v_status, a.nome);
  perform public._pos_movimento(g.id);
  return jsonb_build_object('ok', true, 'guia', public._guia_json(g.id));
end $$;

-- ---------------------------------------------------------------------
-- 13. FECHAR (Central) E AJUSTAR (Central/gestor)
-- ---------------------------------------------------------------------
create or replace function public.guia_fechar(p_guide bigint, p_motivo text default null, p_pin text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias']); g public.guides%rowtype; c record;
begin
  g := public._travar_guia(p_guide);
  perform public._exigir_detentor(a, g);
  if g.current_status not in ('na_central', 'no_faturamento') then
    raise exception 'A guia só pode ser fechada na Central ou no Faturamento (situação atual: %).', g.current_status;
  end if;
  if g.guide_type = 'treatment' and g.remaining_sessions > 0 and (g.valid_until is null or g.valid_until >= public._hoje())
     and length(btrim(coalesce(p_motivo, ''))) < 10 then
    raise exception 'A guia ainda tem % sessão(ões) e está válida: informe o motivo do encerramento antecipado (mínimo 10 caracteres).', g.remaining_sessions;
  end if;
  select * into c from public._confirmar(a.user_id, p_pin, public._param('pin_obrigatorio_transferencia', 'true') = 'true');
  if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
  update public.guides set current_status = 'concluida', closed_at = clock_timestamp(), current_holder_name = a.nome,
         current_holder_user_id = a.user_id, return_to_sector_id = null, last_moved_at = clock_timestamp() where id = g.id;
  perform public._registrar_mov(g, 'close', g.current_sector_id, g.current_sector_id, null, null, null, null, a, 0, c.metodo, null, p_motivo, 'concluida', a.nome);
  perform public._pos_movimento(g.id);
  return jsonb_build_object('ok', true, 'guia', public._guia_json(g.id));
end $$;

create or replace function public.guia_ajustar(p_guide bigint, p_total_sessions int default null, p_valid_until date default null,
                                               p_payer_type text default null, p_payer_name text default null, p_justificativa text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'gestor', 'admin']); g public.guides%rowtype; v_antes jsonb;
begin
  if length(btrim(coalesce(p_justificativa, ''))) < 10 then raise exception 'Informe a justificativa do ajuste (mínimo 10 caracteres).'; end if;
  g := public._travar_guia(p_guide);
  if g.current_status = 'concluida' then raise exception 'Guia concluída não pode ser ajustada.'; end if;
  if p_total_sessions is not null and (g.guide_type <> 'treatment' or p_total_sessions < g.used_sessions or p_total_sessions > 500) then
    raise exception 'Total de sessões inválido (precisa ser tratamento e maior ou igual às % já utilizadas).', g.used_sessions;
  end if;
  if p_payer_type is not null and p_payer_type not in ('SUS', 'convenio', 'particular') then raise exception 'Origem do pagamento inválida.'; end if;
  v_antes := jsonb_build_object('total_sessions', g.total_sessions, 'valid_until', g.valid_until, 'payer_type', g.payer_type, 'payer_name', g.payer_name);
  update public.guides set total_sessions = coalesce(p_total_sessions, total_sessions), valid_until = coalesce(p_valid_until, valid_until),
         payer_type = coalesce(p_payer_type, payer_type), payer_name = coalesce(nullif(btrim(p_payer_name), ''), payer_name) where id = g.id;
  perform public._auditar(a.user_id, a.nome, 'GUIA_AJUSTADA', g.id, jsonb_build_object('guia', g.guide_number, 'antes', v_antes,
            'depois', (select jsonb_build_object('total_sessions', total_sessions, 'valid_until', valid_until, 'payer_type', payer_type, 'payer_name', payer_name)
                         from public.guides where id = g.id), 'justificativa', btrim(p_justificativa)));
  perform public._pos_movimento(g.id);
  return jsonb_build_object('ok', true, 'guia', public._guia_json(g.id));
end $$;

-- ---------------------------------------------------------------------
-- 14. LEITURA (security invoker: a RLS vale; nada de dados do paciente)
-- ---------------------------------------------------------------------
create or replace function public.guia_buscar(p_q text, p_limite int default 20) returns jsonb
language plpgsql stable set search_path = public as $$
declare v text := upper(btrim(regexp_replace(coalesce(p_q, ''), '^(CG:|CG-)', '', 'i')));
        v_n text := replace(replace(public._norm_nome(p_q), '%', ''), '_', '');
begin
  if public.meu_papel() is null then raise exception 'Acesso negado.' using errcode = '42501'; end if;
  if length(v) < 3 or length(v_n) < 3 then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(to_jsonb(x) order by x.rank, x.horas_parada desc) from (
    select v2.*, (v2.limite_horas is not null and v2.horas_parada > v2.limite_horas) as sla_estourado,
           case when v2.patient_search = v_n then 0 when v2.patient_search like v_n || '%' then 1 when v2.folder_code = v then 2 else 3 end as rank
      from public.v_guias_custodia v2
     where v2.patient_search like '%' || v_n || '%' or v2.folder_code = v or v2.guide_number = v
     order by rank, v2.horas_parada desc
     limit greatest(1, least(coalesce(p_limite, 20), 50))) x), '[]'::jsonb);
end $$;

create or replace function public.guias_custodia(p_filtros jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable set search_path = public as $$
declare f jsonb := coalesce(p_filtros, '{}'::jsonb);
        v_tipo text := nullif(f ->> 'tipo', ''); v_setor text := nullif(upper(f ->> 'setor'), ''); v_status text := nullif(f ->> 'status', ''); v_conv bigint := nullif(f ->> 'convenio_id', '')::bigint;
        v_venc int := nullif(f ->> 'venc_dias', '')::int; v_sla boolean := coalesce((f ->> 'sla')::boolean, false);
        v_saldo text := nullif(f ->> 'saldo', ''); v_q text := nullif(upper(btrim(f ->> 'q')), ''); v_qn text := nullif(public._norm_nome(f ->> 'q'), '');
        v_inc boolean := coalesce((f ->> 'incluir_concluidas')::boolean, false);
        v_lim int := greatest(1, least(coalesce(nullif(f ->> 'limite', '')::int, 300), 2000));
        v_baixo int := coalesce(nullif(public._param('saldo_baixo_sessoes', '1'), '')::int, 1);
        v_r jsonb;
begin
  if public.meu_papel() is null then raise exception 'Acesso negado.' using errcode = '42501'; end if;
  with base as (
    select v.*, (v.limite_horas is not null and v.horas_parada > v.limite_horas) as sla_estourado
      from public.v_guias_custodia v
     where (v_tipo is null or v.guide_type = v_tipo)
       and (v_setor is null or v.sector_code = v_setor)
       and (v_status is null or v.current_status = v_status)
       and (v_conv is null or v.convenio_id = v_conv)
       and (v_inc or v_status = 'concluida' or v.current_status <> 'concluida')
       and (v_venc is null or (v.dias_para_vencer is not null and v.dias_para_vencer <= v_venc and v.current_status <> 'concluida'))
       and (v_saldo is null or (v.guide_type = 'treatment' and ((v_saldo = 'zerado' and v.remaining_sessions = 0)
              or (v_saldo = 'baixo' and v.remaining_sessions <= v_baixo))))
       and (v_q is null or v.patient_search like '%' || v_qn || '%' or v.guide_number like '%' || v_q || '%' or v.folder_code = v_q
            or upper(v.current_holder_name) like '%' || v_q || '%')
  ), filtrada as (select * from base where not v_sla or sla_estourado),
  pagina as (select * from filtrada order by sla_estourado desc, (current_status = 'extraviada_suspeita') desc, alertas_abertos desc, horas_parada desc, id limit v_lim)
  select jsonb_build_object('total', (select count(*) from filtrada),
                            'itens', coalesce((select jsonb_agg(to_jsonb(p)) from pagina p), '[]'::jsonb)) into v_r;
  return v_r;
end $$;

-- cadeia de hash de UMA guia: confere se nenhuma movimentação foi alterada
create or replace function public._verificar_cadeia_guia(p_id bigint) returns boolean
language plpgsql stable security definer set search_path = public, extensions as $$
declare r record; v_prev text := repeat('0', 64); v_h text;
begin
  for r in select * from public.guide_movements where guide_id = p_id order by id loop
    v_h := encode(digest(concat_ws('|', v_prev, r.guide_id, r.action, coalesce(r.from_sector_id::text, ''), coalesce(r.to_sector_id::text, ''),
      coalesce(r.handed_over_by, ''), coalesce(r.received_by, ''), r.actor_user_id, r.session_delta, r.signature_ref, coalesce(r.notes, ''),
      r.status_after, r.holder_after, to_char(r.created_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US')), 'sha256'), 'hex');
    if r.prev_hash <> v_prev or r.hash <> v_h then return false; end if;
    v_prev := r.hash;
  end loop;
  return true;
end $$;

create or replace function public.guia_detalhe(p_id bigint) returns jsonb
language plpgsql stable set search_path = public as $$
declare v jsonb;
begin
  if public.meu_papel() is null then raise exception 'Acesso negado.' using errcode = '42501'; end if;
  select to_jsonb(x) into v from (select v2.*, (v2.limite_horas is not null and v2.horas_parada > v2.limite_horas) as sla_estourado
                                    from public.v_guias_custodia v2 where v2.id = p_id) x;
  if v is null then raise exception 'Guia não encontrada.'; end if;
  return jsonb_build_object(
    'guia', v,
    'cadeia_ok', public._verificar_cadeia_guia(p_id),
    'linha_do_tempo', coalesce((select jsonb_agg(jsonb_build_object(
        'id', m.id, 'action', m.action, 'quando', m.created_at, 'de', sf.name, 'de_code', sf.code, 'para', st.name, 'para_code', st.code,
        'entregue_por', m.handed_over_by, 'recebido_por', m.received_by, 'executado_por', m.actor_name,
        'session_delta', m.session_delta, 'metodo', m.confirm_method, 'assinatura_ref', m.signature_ref,
        'tem_assinatura', exists (select 1 from public.guide_signatures gs where gs.movement_id = m.id),
        'notas', m.notes, 'status_depois', m.status_after, 'hash', m.hash) order by m.id)
        from public.guide_movements m left join public.sectors sf on sf.id = m.from_sector_id left join public.sectors st on st.id = m.to_sector_id
       where m.guide_id = p_id), '[]'::jsonb),
    'alertas', coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'kind', a.kind, 'severity', a.severity, 'message', a.message,
        'created_at', a.created_at, 'resolved_at', a.resolved_at) order by a.created_at desc)
        from public.guide_alerts a where a.guide_id = p_id), '[]'::jsonb));
end $$;

-- assinatura (PNG) de uma movimentação — só Central/gestor/admin
create or replace function public.guia_assinatura(p_movimento bigint) returns jsonb
language plpgsql stable set search_path = public as $$
declare v record;
begin
  if public.meu_papel() not in ('central_guias', 'gestor', 'admin') then raise exception 'Seu perfil não consulta assinaturas.' using errcode = '42501'; end if;
  select png, mode into v from public.guide_signatures where movement_id = p_movimento;
  return jsonb_build_object('png', v.png, 'mode', v.mode);
end $$;

-- ---------------------------------------------------------------------
-- 15. VERSÃO E PERMISSÕES
-- ---------------------------------------------------------------------
create or replace function public._versao_esperada() returns int language sql immutable as $$ select 2 $$;
insert into public.schema_versao (versao, arquivo) values (2, '02_guias.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 03_alertas_conciliacao.sql >>>>>>>>>>
-- =====================================================================
-- 03 · ALERTAS DE SLA/CICLO E CONCILIAÇÃO DE FIM DE TURNO
-- Rode DEPOIS de 02_guias.sql. Idempotente.
--
--  • _alertas_calculados(): a verdade sobre "o que está errado agora" (regras de SLA, trânsito, ciclo de quimio, validade, saldo, extravio).
--  • _sync_alertas(): grava em guide_alerts o que falta e encerra sozinho (resolution='auto') o que deixou de valer.
--  • _rotina_guias(): chamada pelo pg_cron a cada 15 min (e pelo gatilho do GitHub, se preferir): recalcula tudo e manda push.
--  • Conciliação: fila de conferência de fim de turno (quem foi o último recebedor, tempo parado) + fechamento de turno imutável.
-- Mensagens de alerta NUNCA levam dados do paciente.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. REGRAS
-- ---------------------------------------------------------------------
-- último fim de turno já ocorrido (hora local da unidade): lê "13:00,19:00" do parâmetro fim_turnos
create or replace function public._ultimo_fim_turno() returns timestamptz
language plpgsql stable security definer set search_path = public as $$
declare h text; v_dia date; v_ts timestamptz; v_melhor timestamptz;
begin
  foreach h in array string_to_array(replace(public._param('fim_turnos', '13:00,19:00'), ' ', ''), ',') loop
    continue when h !~ '^([01]?\d|2[0-3]):[0-5]\d$';
    for v_dia in select public._hoje() - 1 union all select public._hoje() loop
      v_ts := ((v_dia::text || ' ' || h)::timestamp) at time zone public._fuso();
      if v_ts <= now() and (v_melhor is null or v_ts > v_melhor) then v_melhor := v_ts; end if;
    end loop;
  end loop;
  return v_melhor;
end $$;

create or replace function public._alertas_calculados(p_guide bigint default null)
returns table (guide_id bigint, kind text, severity text, sector_id bigint, message text)
language plpgsql stable security definer set search_path = public as $$
declare v_transito numeric := coalesce(nullif(public._param('transito_max_horas', '4'), '')::numeric, 4);
        v_susp numeric := coalesce(nullif(public._param('suspeita_horas', '24'), '')::numeric, 24);
        v_aviso int := coalesce(nullif(public._param('validade_aviso_dias', '7'), '')::int, 7);
        v_baixo int := coalesce(nullif(public._param('saldo_baixo_sessoes', '1'), '')::int, 1);
        v_ciclo int := coalesce(nullif(public._param('ciclo_parado_dias', '35'), '')::int, 35);
        v_fim timestamptz := public._ultimo_fim_turno();
begin
  return query
  with g as (
    select x.*, s.code as scode, s.name as sname, s.sla_hours,
           extract(epoch from (now() - x.last_moved_at)) / 3600.0 as h_parada,
           extract(epoch from (now() - x.dispatched_at)) / 3600.0 as h_transito,
           extract(epoch from (now() - x.open_session_at)) / 3600.0 as h_sessao,
           (select name from public.sectors d where d.id = x.dispatch_to_sector_id) as dname
      from public.guides x join public.sectors s on s.id = x.current_sector_id
     where x.current_status <> 'concluida' and (p_guide is null or x.id = p_guide))
  -- trânsito parado: o DESTINO é quem precisa agir
  select g.id, 'transito_parado', case when g.h_transito > 2 * v_transito then 'critico' else 'atencao' end, g.dispatch_to_sector_id,
         format('Guia %s despachada por %s para %s e ainda não recebida (limite %sh).', g.guide_number, g.dispatched_by_name, g.dname, v_transito)
    from g where g.current_status = 'em_transito' and g.h_transito > v_transito
  union all
  -- SLA do setor (fora trânsito, extravio, ciclo sem sessão aberta e a sessão aberta, que tem regra própria)
  select g.id, 'sla_estourado', case when g.h_parada > 2 * g.sla_hours then 'critico' else 'atencao' end, g.current_sector_id,
         format('Guia %s parada em %s com %s acima do limite de %sh do setor.', g.guide_number, g.sname, g.current_holder_name, g.sla_hours::numeric(6,1))
    from g where g.current_status not in ('em_transito', 'extraviada_suspeita') and not g.cycle_custody and g.h_parada > g.sla_hours
  union all
  select g.id, 'sessao_sem_baixa', case when g.h_sessao > 2 * g.sla_hours then 'critico' else 'atencao' end, g.current_sector_id,
         format('Check-in de sessão da guia %s sem baixa acima do turno (%sh). Registrar a baixa ou devolver.', g.guide_number, g.sla_hours::numeric(6,1))
    from g where g.cycle_custody and g.open_session_at is not null and g.h_sessao > g.sla_hours
  union all
  select g.id, 'ciclo_parado', 'atencao', g.current_sector_id,
         format('Guia %s em custódia de ciclo sem sessão há mais de %s dias (saldo %s). Conferir se continua o tratamento.', g.guide_number, v_ciclo, g.total_sessions - g.used_sessions)
    from g where g.cycle_custody and g.open_session_at is null and g.total_sessions - g.used_sessions > 0
             and greatest(coalesce(g.last_session_at, g.last_moved_at), g.last_moved_at) < now() - make_interval(days => v_ciclo)
  union all
  select g.id, 'saldo_zerado', 'atencao', g.current_sector_id,
         format('Guia %s com saldo de sessões ZERADO: devolver à Central para fechamento/renovação.', g.guide_number)
    from g where g.guide_type = 'treatment' and g.total_sessions - g.used_sessions = 0
  union all
  select g.id, 'saldo_baixo', 'info', g.current_sector_id,
         format('Guia %s com %s sessão(ões) restante(s): providenciar renovação.', g.guide_number, g.total_sessions - g.used_sessions)
    from g where g.guide_type = 'treatment' and g.total_sessions - g.used_sessions between 1 and v_baixo
  union all
  select g.id, 'guia_vencida', case when g.guide_type = 'treatment' and g.total_sessions - g.used_sessions > 0 then 'critico' else 'atencao' end, g.current_sector_id,
         format('Guia %s VENCIDA em %s.', g.guide_number, public._fmt_data(g.valid_until))
    from g where g.valid_until is not null and g.valid_until < public._hoje()
  union all
  select g.id, 'validade_proxima', 'atencao', g.current_sector_id,
         format('Guia %s vence em %s.', g.guide_number, public._fmt_data(g.valid_until))
    from g where g.valid_until is not null and g.valid_until >= public._hoje() and g.valid_until - public._hoje() <= v_aviso
  union all
  -- paradas onde a guia só deveria estar de passagem (Recepção e Quimio fora de custódia de ciclo)
  select g.id, 'parada_longa', 'critico', g.current_sector_id,
         format('Guia %s parada há mais de %sh fora da Central (%s, com %s). Conferir fisicamente; se não achar, marcar como extraviada.', g.guide_number, v_susp::numeric(6,1), g.sname, g.current_holder_name)
    from g where g.scode in ('RECEPCAO', 'QUIMIO') and not g.cycle_custody and g.current_status not in ('em_transito', 'extraviada_suspeita') and g.h_parada > v_susp
  union all
  select g.id, 'extraviada_suspeita', 'critico', (select id from public.sectors where code = 'CENTRAL'),
         format('Guia %s marcada como EXTRAVIADA (suspeita). Último responsável: %s em %s.', g.guide_number, g.current_holder_name, g.sname)
    from g where g.current_status = 'extraviada_suspeita'
  union all
  -- fora da Central desde antes do último fim de turno e sem movimentação depois dele
  select g.id, 'fim_turno_sem_retorno', 'atencao', g.current_sector_id,
         format('Guia %s ficou em %s (com %s) após o fim do turno das %s sem retorno à Central.', g.guide_number, g.sname, g.current_holder_name,
                to_char(v_fim at time zone public._fuso(), 'HH24:MI'))
    from g where v_fim is not null and g.last_moved_at <= v_fim
             and ((g.scode in ('RECEPCAO', 'QUIMIO') and (not g.cycle_custody or g.open_session_at is not null)) or g.current_status = 'em_transito')
             and g.current_status <> 'extraviada_suspeita';
end $$;

-- ---------------------------------------------------------------------
-- 2. SINCRONIA (cria o que falta, encerra o que deixou de valer)
-- ---------------------------------------------------------------------
create or replace function public._sync_alertas(p_guide bigint default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_novos int := 0; v_resolvidos int := 0;
begin
  with ins as (
    insert into public.guide_alerts (guide_id, kind, severity, sector_id, message)
    select c.guide_id, c.kind, c.severity, c.sector_id, c.message from public._alertas_calculados(p_guide) c
    on conflict (guide_id, kind) where resolved_at is null do update
      set severity = excluded.severity, message = excluded.message, sector_id = excluded.sector_id,
          email_status = case when public.guide_alerts.severity is distinct from excluded.severity then 'pendente' else public.guide_alerts.email_status end,
          push_enviado_em = case when public.guide_alerts.severity is distinct from excluded.severity then null else public.guide_alerts.push_enviado_em end
      where public.guide_alerts.severity is distinct from excluded.severity or public.guide_alerts.message is distinct from excluded.message
         or public.guide_alerts.sector_id is distinct from excluded.sector_id
    returning (xmax = 0) as inserido)
  select count(*) filter (where inserido) into v_novos from ins;

  with res as (
    update public.guide_alerts a set resolved_at = now(), resolution = 'auto'
     where a.resolved_at is null and (p_guide is null or a.guide_id = p_guide)
       and ((a.kind <> 'pendencia_manual' and not exists (select 1 from public._alertas_calculados(a.guide_id) c where c.kind = a.kind))
            or exists (select 1 from public.guides g where g.id = a.guide_id and g.current_status = 'concluida'))
    returning 1)
  select count(*) into v_resolvidos from res;
  return jsonb_build_object('novos', v_novos, 'resolvidos', v_resolvidos);
end $$;

-- ---------------------------------------------------------------------
-- 3. LEITURA E RESOLUÇÃO MANUAL
-- ---------------------------------------------------------------------
-- alertas abertos. Recepção/Quimio/Central veem os do próprio setor (e os que ele precisa tratar); gestor/admin veem todos.
create or replace function public.alertas_listar(p_filtros jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable set search_path = public as $$
declare f jsonb := coalesce(p_filtros, '{}'::jsonb); v_papel text := public.meu_papel(); v_meu bigint := public.meu_setor();
        v_setor text := nullif(upper(f ->> 'setor'), ''); v_sev text := nullif(f ->> 'severidade', ''); v_todos boolean := coalesce((f ->> 'todos')::boolean, false);
begin
  if v_papel is null then raise exception 'Acesso negado.' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', a.id, 'kind', a.kind, 'severity', a.severity, 'message', a.message, 'created_at', a.created_at,
      'sector_code', s.code, 'sector_name', s.name,
      'guia', jsonb_build_object('id', g.id, 'guide_number', g.guide_number, 'patient_name', g.patient_name, 'guide_type', g.guide_type,
                                 'sector_code', g.sector_code, 'current_status', g.current_status, 'current_holder_name', g.current_holder_name,
                                 'horas_parada', g.horas_parada)
    ) order by case a.severity when 'critico' then 0 when 'atencao' then 1 else 2 end, a.created_at)
    from public.guide_alerts a
    join public.v_guias_custodia g on g.id = a.guide_id
    left join public.sectors s on s.id = a.sector_id
   where a.resolved_at is null
     and (v_sev is null or a.severity = v_sev)
     and (v_setor is null or s.code = v_setor)
     and (v_papel in ('gestor', 'admin') or v_todos or a.sector_id = v_meu or g.current_sector_id = v_meu)), '[]'::jsonb);
end $$;

-- só pendências informadas manualmente se resolvem à mão; as demais somem quando a causa é tratada
create or replace function public.alerta_resolver(p_alerta bigint, p_nota text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(); r public.guide_alerts%rowtype;
begin
  select * into r from public.guide_alerts where id = p_alerta for update;
  if not found or r.resolved_at is not null then raise exception 'Alerta não encontrado ou já resolvido.'; end if;
  if r.kind <> 'pendencia_manual' then
    raise exception 'Este alerta é automático e some sozinho quando a causa for resolvida (movimente ou ajuste a guia).';
  end if;
  if length(btrim(coalesce(p_nota, ''))) < 3 then raise exception 'Informe como a pendência foi resolvida.'; end if;
  update public.guide_alerts set resolved_at = now(), resolved_by = a.user_id, resolution = 'manual', resolution_note = left(btrim(p_nota), 300) where id = r.id;
  perform public._auditar(a.user_id, a.nome, 'ALERTA_RESOLVIDO', r.guide_id, jsonb_build_object('alerta', r.id, 'kind', r.kind));
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
-- 4. CONCILIAÇÃO DE FIM DE TURNO
-- ---------------------------------------------------------------------
create table if not exists public.turno_fechamentos (
  id               bigint generated always as identity primary key,
  fechado_em       timestamptz not null default now(),
  fechado_por      uuid not null,
  fechado_por_nome text not null,
  sector_scope     bigint references public.sectors(id),          -- null = todos os setores
  observacao       text check (observacao is null or length(observacao) <= 500),
  total_fila       int not null,
  localizadas      int not null,
  nao_localizadas  int not null,
  nao_conferidas   int not null,
  snapshot         jsonb not null
);
alter table public.turno_fechamentos enable row level security;
drop policy if exists turno_ler on public.turno_fechamentos;
create policy turno_ler on public.turno_fechamentos for select to authenticated using (public.meu_papel() in ('central_guias', 'gestor', 'admin'));
revoke all on public.turno_fechamentos from anon, authenticated;
grant select on public.turno_fechamentos to authenticated;
drop trigger if exists trg_turno_imutavel on public.turno_fechamentos;
create trigger trg_turno_imutavel before update or delete on public.turno_fechamentos for each row execute function public._bloquear_alteracao();
drop trigger if exists trg_turno_sem_truncate on public.turno_fechamentos;
create trigger trg_turno_sem_truncate before truncate on public.turno_fechamentos for each statement execute function public._bloquear_alteracao();

-- Fila: tudo o que NÃO está em repouso na Central (nem concluído) e precisa de conferência física.
-- escopo: central_guias/gestor/admin = todos os setores; recepcao/quimio = só o próprio.
create or replace function public._fila_conciliacao(p_escopo bigint) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(to_jsonb(x) order by x.prioridade, x.horas_parada desc), '[]'::jsonb) from (
    select g.id as guide_id, g.guide_number, g.folder_code, g.patient_name, g.guide_type, g.current_status, g.sector_code, g.sector_name,
           g.current_holder_name as responsavel_atual, g.horas_parada, g.dispatch_to_name, g.dispatched_by_name,
           ur.received_by as ultimo_recebedor, ur.created_at as recebido_em,
           round((extract(epoch from (now() - ur.created_at)) / 3600.0)::numeric, 1) as horas_com_ultimo_recebedor,
           g.remaining_sessions, g.cycle_custody,
           case when g.current_status = 'extraviada_suspeita' then 'extraviada'
                when g.current_status = 'em_transito' then 'em_transito'
                when g.cycle_custody and g.open_session_at is not null then 'sessao_aberta'
                when g.cycle_custody then 'ciclo_quimio'
                when g.sector_code = 'FATURAMENTO' then 'sla_estourado'
                else 'fora_da_central' end as motivo,
           case when g.current_status = 'extraviada_suspeita' then 0 when g.current_status = 'em_transito' then 1
                when g.cycle_custody and g.open_session_at is not null then 2 when g.sector_code in ('RECEPCAO', 'QUIMIO') and not g.cycle_custody then 3
                when g.sector_code = 'FATURAMENTO' then 4 else 5 end as prioridade
      from public.v_guias_custodia g
      left join lateral (select m.received_by, m.created_at from public.guide_movements m
                          where m.guide_id = g.id and m.received_by is not null order by m.id desc limit 1) ur on true
     where g.current_status <> 'concluida' and (g.sector_code <> 'CENTRAL' or g.current_status = 'em_transito')
       and (g.sector_code <> 'FATURAMENTO' or g.current_status = 'em_transito' or (g.limite_horas is not null and g.horas_parada > g.limite_horas))
       and (p_escopo is null or g.current_sector_id = p_escopo or g.dispatch_to_sector_id = p_escopo)
    union all
    -- na Central, mas marcada como extraviada ou aguardando ser localizada
    select g.id, g.guide_number, g.folder_code, g.patient_name, g.guide_type, g.current_status, g.sector_code, g.sector_name,
           g.current_holder_name, g.horas_parada, g.dispatch_to_name, g.dispatched_by_name, ur.received_by, ur.created_at,
           round((extract(epoch from (now() - ur.created_at)) / 3600.0)::numeric, 1), g.remaining_sessions, g.cycle_custody, 'extraviada', 0
      from public.v_guias_custodia g
      left join lateral (select m.received_by, m.created_at from public.guide_movements m
                          where m.guide_id = g.id and m.received_by is not null order by m.id desc limit 1) ur on true
     where g.current_status = 'extraviada_suspeita' and g.sector_code = 'CENTRAL' and (p_escopo is null or g.current_sector_id = p_escopo)
  ) x $$;

create or replace function public.conciliacao_fila() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'recepcao', 'quimio', 'gestor', 'admin']); v_escopo bigint;
begin
  v_escopo := case when a.papel in ('recepcao', 'quimio') then a.sector_id else null end;
  return jsonb_build_object('escopo', case when v_escopo is null then 'todos' else (select code from public.sectors where id = v_escopo) end,
                            'ultimo_fim_turno', public._ultimo_fim_turno(), 'agora', now(), 'itens', public._fila_conciliacao(v_escopo));
end $$;

-- resultados: [{"guide_id": 1, "resultado": "localizada"|"nao_localizada", "nota": "..."}]
create or replace function public.turno_fechar(p_resultados jsonb, p_observacao text default null, p_pin text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'recepcao', 'quimio', 'gestor', 'admin']);
        c record; v_escopo bigint; v_fila jsonb; v_item jsonb; v_res jsonb; v_snap jsonb := '[]'::jsonb; v_r text; v_nota text;
        v_loc int := 0; v_nao int := 0; v_sem int := 0; g public.guides%rowtype; v_id bigint; v_total int;
begin
  v_escopo := case when a.papel in ('recepcao', 'quimio') then a.sector_id else null end;
  select * into c from public._confirmar(a.user_id, p_pin, public._param('pin_obrigatorio_transferencia', 'true') = 'true');
  if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
  v_fila := public._fila_conciliacao(v_escopo);
  v_total := jsonb_array_length(v_fila);
  for v_item in select * from jsonb_array_elements(v_fila) loop
    select r into v_res from jsonb_array_elements(coalesce(p_resultados, '[]'::jsonb)) r where (r ->> 'guide_id')::bigint = (v_item ->> 'guide_id')::bigint limit 1;
    v_r := coalesce(v_res ->> 'resultado', 'nao_conferida'); v_nota := nullif(btrim(v_res ->> 'nota'), '');
    if v_r not in ('localizada', 'nao_localizada', 'nao_conferida') then raise exception 'Resultado inválido: %.', v_r; end if;
    if v_r = 'nao_localizada' then
      g := public._travar_guia((v_item ->> 'guide_id')::bigint);
      if g.current_status <> 'extraviada_suspeita' then
        perform public._marcar_extravio(a, g, c.metodo, coalesce(v_nota, 'Não localizada na conferência de fim de turno.'));
        perform public._pos_movimento(g.id);
      end if;
      v_nao := v_nao + 1;
    elsif v_r = 'localizada' then v_loc := v_loc + 1;
    else v_sem := v_sem + 1; end if;
    v_snap := v_snap || jsonb_build_array(v_item || jsonb_build_object('resultado', v_r, 'nota', v_nota));
  end loop;
  insert into public.turno_fechamentos (fechado_por, fechado_por_nome, sector_scope, observacao, total_fila, localizadas, nao_localizadas, nao_conferidas, snapshot)
  values (a.user_id, a.nome, v_escopo, nullif(btrim(p_observacao), ''), v_total, v_loc, v_nao, v_sem, v_snap) returning id into v_id;
  perform public._auditar(a.user_id, a.nome, 'TURNO_FECHADO', null, jsonb_build_object('fechamento', v_id, 'fila', v_total, 'localizadas', v_loc, 'nao_localizadas', v_nao, 'nao_conferidas', v_sem));
  return jsonb_build_object('ok', true, 'id', v_id, 'total', v_total, 'localizadas', v_loc, 'nao_localizadas', v_nao, 'nao_conferidas', v_sem);
end $$;

create or replace function public.turnos_listar(p_limite int default 30) returns jsonb
language plpgsql stable set search_path = public as $$
begin
  if public.meu_papel() not in ('central_guias', 'gestor', 'admin') then raise exception 'Seu perfil não consulta fechamentos de turno.' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'fechado_em', t.fechado_em, 'fechado_por', t.fechado_por_nome,
      'escopo', coalesce(s.code, 'TODOS'), 'observacao', t.observacao, 'total_fila', t.total_fila, 'localizadas', t.localizadas,
      'nao_localizadas', t.nao_localizadas, 'nao_conferidas', t.nao_conferidas) order by t.id desc)
    from (select * from public.turno_fechamentos order by id desc limit greatest(1, least(coalesce(p_limite, 30), 200))) t
    left join public.sectors s on s.id = t.sector_scope), '[]'::jsonb);
end $$;

create or replace function public.turno_detalhe(p_id bigint) returns jsonb
language plpgsql stable set search_path = public as $$
declare t public.turno_fechamentos%rowtype;
begin
  if public.meu_papel() not in ('central_guias', 'gestor', 'admin') then raise exception 'Seu perfil não consulta fechamentos de turno.' using errcode = '42501'; end if;
  select * into t from public.turno_fechamentos where id = p_id;
  if not found then raise exception 'Fechamento não encontrado.'; end if;
  return to_jsonb(t);
end $$;

-- ---------------------------------------------------------------------
-- 5. ROTINA AGENDADA (pg_cron) E AVISOS NO APARELHO
-- ---------------------------------------------------------------------
create or replace function public._notificar_alertas() returns int
language plpgsql security definer set search_path = public as $$
declare r record; v_emails text[]; v_n int := 0;
begin
  if to_regprocedure('public._enviar_push(text[],text,text)') is null then return 0; end if;
  for r in select a.sector_id, count(*) filter (where a.severity = 'critico') as criticos, count(*) as total,
                  array_agg(a.id) as ids
             from public.guide_alerts a
            where a.resolved_at is null and a.push_enviado_em is null and a.severity in ('atencao', 'critico')
              and a.created_at > now() - interval '12 hours'
            group by a.sector_id loop
    select array_agg(distinct p.email) into v_emails from public.perfis p
     where p.ativo and p.email is not null and (p.sector_id = r.sector_id or p.papel in ('gestor'));
    if v_emails is not null then
      execute 'select public._enviar_push($1, $2, $3)' using v_emails,
        case when r.criticos > 0 then 'Guias: pendência CRÍTICA' else 'Guias: pendências' end,
        format('%s pendência(s) de guia aguardam o seu setor. Toque para abrir.', r.total);
    end if;
    update public.guide_alerts set push_enviado_em = now() where id = any (r.ids);
    v_n := v_n + r.total;
  end loop;
  return v_n;
end $$;

create or replace function public._rotina_guias() returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_sync jsonb; v_push int;
begin
  v_sync := public._sync_alertas(null);
  v_push := public._notificar_alertas();
  return v_sync || jsonb_build_object('push', v_push);
end $$;

-- agenda a cada 15 minutos, 24 h (hospital). Sem pg_cron (testes locais) só avisa.
do $$
begin
  begin
    create extension if not exists pg_cron;
  exception when others then
    raise notice 'pg_cron indisponível (%): a rotina de alertas não foi agendada. Ative em Database > Extensions e rode de novo, ou use o workflow notificacoes.yml.', sqlerrm;
  end;
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule('controle-guias-alertas') where exists (select 1 from cron.job where jobname = 'controle-guias-alertas');
    perform cron.schedule('controle-guias-alertas', '*/15 * * * *', 'select public._rotina_guias()');
  end if;
exception when others then
  raise notice 'Não foi possível agendar a rotina: %', sqlerrm;
end $$;

-- ---------------------------------------------------------------------
-- 6. VERSÃO E PERMISSÕES
-- ---------------------------------------------------------------------
create or replace function public._versao_esperada() returns int language sql immutable as $$ select 3 $$;
insert into public.schema_versao (versao, arquivo) values (3, '03_alertas_conciliacao.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 04_painel_gestor.sql >>>>>>>>>>
-- =====================================================================
-- 04 · PAINEL DO GESTOR (indicadores, produtividade, gargalos) E ADMINISTRAÇÃO
-- Rode DEPOIS de 03. Idempotente. Nenhuma saída contém dados do paciente (só código mascarado).
-- =====================================================================

-- período em datas locais → intervalo timestamptz [ini, fim)
create or replace function public._periodo(p_ini date, p_fim date, out ini timestamptz, out fim timestamptz)
language plpgsql stable set search_path = public as $$
begin
  if p_ini is null or p_fim is null or p_fim < p_ini or p_fim - p_ini > 366 then
    raise exception 'Período inválido (máximo de 366 dias).';
  end if;
  ini := (p_ini::text || ' 00:00')::timestamp at time zone public._fuso();
  fim := ((p_fim + 1)::text || ' 00:00')::timestamp at time zone public._fuso();
end $$;

-- ---------------------------------------------------------------------
-- 1. RESUMO (cartões do topo)
-- ---------------------------------------------------------------------
create or replace function public.painel_resumo() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v jsonb;
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  select jsonb_build_object(
    'ativas',            count(*) filter (where current_status <> 'concluida'),
    'em_transito',       count(*) filter (where current_status = 'em_transito'),
    'extraviadas',       count(*) filter (where current_status = 'extraviada_suspeita'),
    'sla_estourado',     count(*) filter (where limite_horas is not null and horas_parada > limite_horas),
    'vencendo',          count(*) filter (where current_status <> 'concluida' and dias_para_vencer between 0 and coalesce(nullif(public._param('validade_aviso_dias', '7'), '')::int, 7)),
    'vencidas',          count(*) filter (where current_status <> 'concluida' and dias_para_vencer < 0),
    'saldo_zerado',      count(*) filter (where current_status <> 'concluida' and guide_type = 'treatment' and remaining_sessions = 0),
    'ciclo_quimio',      count(*) filter (where cycle_custody),
    'concluidas_30d',    count(*) filter (where current_status = 'concluida' and closed_at > now() - interval '30 days'),
    'por_setor', (select coalesce(jsonb_object_agg(sector_code, n), '{}'::jsonb) from (select sector_code, count(*) n from public.v_guias_custodia where current_status <> 'concluida' group by 1) q),
    'por_status', (select coalesce(jsonb_object_agg(current_status, n), '{}'::jsonb) from (select current_status, count(*) n from public.v_guias_custodia group by 1) q),
    'alertas', (select coalesce(jsonb_object_agg(severity, n), '{}'::jsonb) from (select severity, count(*) n from public.guide_alerts where resolved_at is null group by 1) q)
  ) into v from public.v_guias_custodia;
  return v;
end $$;

-- ---------------------------------------------------------------------
-- 2. PRODUTIVIDADE por setor e por usuário
-- ---------------------------------------------------------------------
create or replace function public.painel_produtividade(p_ini date, p_fim date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare p record;
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  select * into p from public._periodo(p_ini, p_fim);
  return jsonb_build_object(
    'por_usuario', coalesce((select jsonb_agg(to_jsonb(x) order by x.total desc, x.usuario) from (
        select m.actor_name as usuario, coalesce(s.code, '—') as setor, count(*)::int as total,
               count(*) filter (where m.action = 'create')::int as criadas,
               count(*) filter (where m.action = 'dispatch')::int as despachos,
               count(*) filter (where m.action in ('receive', 'return_confirm'))::int as recebimentos,
               count(*) filter (where m.action = 'session_consume')::int as sessoes,
               count(*) filter (where m.action = 'close')::int as fechamentos,
               count(*) filter (where m.action in ('mark_missing', 'mark_found'))::int as extravios
          from public.guide_movements m left join public.perfis pf on pf.user_id = m.actor_user_id left join public.sectors s on s.id = pf.sector_id
         where m.created_at >= p.ini and m.created_at < p.fim group by 1, 2) x), '[]'::jsonb),
    'por_setor', coalesce((select jsonb_agg(to_jsonb(x) order by x.total desc) from (
        select coalesce(s.code, '—') as setor, count(*)::int as total,
               count(*) filter (where m.action = 'dispatch')::int as despachos,
               count(*) filter (where m.action in ('receive', 'return_confirm'))::int as recebimentos,
               count(*) filter (where m.action = 'session_consume')::int as sessoes
          from public.guide_movements m left join public.perfis pf on pf.user_id = m.actor_user_id left join public.sectors s on s.id = pf.sector_id
         where m.created_at >= p.ini and m.created_at < p.fim group by 1) x), '[]'::jsonb),
    'por_dia', coalesce((select jsonb_agg(to_jsonb(x) order by x.dia) from (
        select (m.created_at at time zone public._fuso())::date as dia, count(*)::int as total,
               count(*) filter (where m.action in ('receive', 'return_confirm'))::int as recebimentos,
               count(*) filter (where m.action = 'session_consume')::int as sessoes
          from public.guide_movements m where m.created_at >= p.ini and m.created_at < p.fim group by 1) x), '[]'::jsonb));
end $$;

-- ---------------------------------------------------------------------
-- 3. TEMPO MÉDIO DE CUSTÓDIA (por setor) E TRÂNSITO (de → para)
--    Custódia = do recebimento/criação/localização até o próximo despacho, fechamento ou extravio.
-- ---------------------------------------------------------------------
create or replace function public.painel_tempo_custodia(p_ini date, p_fim date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare p record;
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  select * into p from public._periodo(p_ini, p_fim);
  return jsonb_build_object(
    'custodia', coalesce((select jsonb_agg(to_jsonb(x) order by x.media_horas desc) from (
        select s.code as setor, count(*)::int as segmentos, round(avg(h)::numeric, 1) as media_horas,
               round((percentile_cont(0.5) within group (order by h))::numeric, 1) as mediana_horas,
               round((percentile_cont(0.9) within group (order by h))::numeric, 1) as p90_horas, round(max(h)::numeric, 1) as max_horas
          from (select i.to_sector_id, extract(epoch from (f.created_at - i.created_at)) / 3600.0 as h
                  from public.guide_movements i
                  join lateral (select o.created_at from public.guide_movements o
                                 where o.guide_id = i.guide_id and o.id > i.id and o.action in ('dispatch', 'close', 'mark_missing')
                                 order by o.id limit 1) f on true
                 where i.action in ('create', 'receive', 'return_confirm', 'mark_found') and f.created_at >= p.ini and f.created_at < p.fim) seg
          join public.sectors s on s.id = seg.to_sector_id group by s.code) x), '[]'::jsonb),
    'transito', coalesce((select jsonb_agg(to_jsonb(x) order by x.media_horas desc) from (
        select sf.code as de, st.code as para, count(*)::int as n, round(avg(h)::numeric, 2) as media_horas, round(max(h)::numeric, 2) as max_horas
          from (select d.from_sector_id, d.to_sector_id, extract(epoch from (r.created_at - d.created_at)) / 3600.0 as h
                  from public.guide_movements d
                  join lateral (select o.created_at from public.guide_movements o
                                 where o.guide_id = d.guide_id and o.id > d.id and o.action in ('receive', 'return_confirm', 'dispatch_cancel', 'mark_missing')
                                   and o.action in ('receive', 'return_confirm')
                                 order by o.id limit 1) r on true
                 where d.action = 'dispatch' and r.created_at >= p.ini and r.created_at < p.fim) t
          join public.sectors sf on sf.id = t.from_sector_id join public.sectors st on st.id = t.to_sector_id group by 1, 2) x), '[]'::jsonb));
end $$;

-- ---------------------------------------------------------------------
-- 4. GARGALOS: "onde as guias travam" (situação atual + histórico de alertas)
-- ---------------------------------------------------------------------
create or replace function public.painel_gargalos(p_dias int default 30) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_ini timestamptz := now() - make_interval(days => greatest(1, least(coalesce(p_dias, 30), 366)));
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  return jsonb_build_object(
    'agora', coalesce((select jsonb_agg(to_jsonb(x) order by x.pontuacao desc) from (
        select s.code as setor, s.name as nome,
               count(*) filter (where g.current_status <> 'concluida')::int as guias_agora,
               count(*) filter (where g.limite_horas is not null and g.horas_parada > g.limite_horas)::int as sla_estourado,
               count(*) filter (where g.current_status = 'em_transito')::int as em_transito_saindo,
               round(coalesce(max(g.horas_parada) filter (where g.current_status not in ('concluida') and not g.cycle_custody), 0)::numeric, 1) as mais_antiga_horas,
               (count(*) filter (where g.limite_horas is not null and g.horas_parada > g.limite_horas) * 3
                + count(*) filter (where g.current_status = 'extraviada_suspeita') * 5)::int as pontuacao
          from public.sectors s left join public.v_guias_custodia g on g.current_sector_id = s.id where s.active group by s.code, s.name) x), '[]'::jsonb),
    'alertas_periodo', coalesce((select jsonb_agg(to_jsonb(x) order by x.n desc) from (
        select coalesce(s.code, '—') as setor, a.kind, count(*)::int as n
          from public.guide_alerts a left join public.sectors s on s.id = a.sector_id
         where a.created_at >= v_ini and a.kind <> 'pendencia_manual' group by 1, 2) x), '[]'::jsonb),
    'top_guias_paradas', coalesce((select jsonb_agg(to_jsonb(x)) from (
        select g.id, g.guide_number, g.patient_name, g.guide_type, g.sector_code, g.current_status, g.current_holder_name, g.horas_parada, g.limite_horas
          from public.v_guias_custodia g
         where g.current_status not in ('concluida') and not (g.cycle_custody and g.open_session_at is null) and g.sector_code <> 'CENTRAL'
         order by g.horas_parada desc limit 10) x), '[]'::jsonb));
end $$;

-- quem está com quantas guias (para cobrar a devolução/recebimento)
create or replace function public.painel_custodia_por_pessoa() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  return coalesce((select jsonb_agg(to_jsonb(x) order by x.guias desc) from (
    select g.current_holder_name as responsavel, g.sector_code as setor, count(*)::int as guias,
           count(*) filter (where g.guide_type = 'treatment')::int as tratamento,
           count(*) filter (where g.guide_type = 'consultation')::int as consulta,
           count(*) filter (where g.current_status = 'em_transito')::int as em_transito,
           round(max(g.horas_parada)::numeric, 1) as mais_antiga_horas
      from public.v_guias_custodia g where g.current_status not in ('concluida') group by 1, 2) x), '[]'::jsonb);
end $$;

-- ---------------------------------------------------------------------
-- 5. RELATÓRIOS E AUDITORIA
-- ---------------------------------------------------------------------
-- movimentações no período (sem dados do paciente), para exportar em CSV/XLSX
create or replace function public.relatorio_movimentacoes(p_ini date, p_fim date, p_setor text default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare p record; v_set text := nullif(upper(p_setor), '');
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  select * into p from public._periodo(p_ini, p_fim);
  return coalesce((select jsonb_agg(jsonb_build_object(
      'quando', m.created_at, 'guia', g.guide_number, 'paciente', g.patient_name, 'tipo', g.guide_type, 'acao', m.action,
      'de', sf.code, 'para', st.code, 'entregue_por', m.handed_over_by, 'recebido_por', m.received_by, 'executado_por', m.actor_name,
      'sessao', m.session_delta, 'metodo', m.confirm_method, 'assinatura', m.signature_ref, 'status_depois', m.status_after, 'notas', m.notes) order by m.id)
    from (select * from public.guide_movements where created_at >= p.ini and created_at < p.fim order by id limit 20000) m
    join public.guides g on g.id = m.guide_id left join public.sectors sf on sf.id = m.from_sector_id left join public.sectors st on st.id = m.to_sector_id
   where v_set is null or sf.code = v_set or st.code = v_set), '[]'::jsonb);
end $$;

create or replace function public.painel_auditoria(p_limite int default 200, p_guia bigint default null) returns jsonb
language plpgsql stable set search_path = public as $$
begin
  if public.meu_papel() not in ('gestor', 'admin') then raise exception 'Seu perfil não consulta a auditoria.' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(to_jsonb(x) order by x.id desc) from (
    select id, ocorrido_em, usuario_nome, acao, guide_id, detalhes from public.auditoria
     where p_guia is null or guide_id = p_guia order by id desc limit greatest(1, least(coalesce(p_limite, 200), 1000))) x), '[]'::jsonb);
end $$;

-- ---------------------------------------------------------------------
-- 6. ADMINISTRAÇÃO (gestor/admin): usuários, PIN, parâmetros, SLA dos setores
-- ---------------------------------------------------------------------
create or replace function public.painel_usuarios() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['gestor', 'admin']);
  return coalesce((select jsonb_agg(jsonb_build_object('user_id', p.user_id, 'nome', p.nome, 'email', p.email, 'papel', p.papel,
      'setor', s.code, 'ativo', p.ativo, 'pin_definido', p.pin_hash is not null, 'bloqueado', p.pin_bloqueado_ate is not null and p.pin_bloqueado_ate > now())
      order by p.ativo desc, p.nome) from public.perfis p left join public.sectors s on s.id = p.sector_id), '[]'::jsonb);
end $$;

create or replace function public.painel_definir_pin(p_user uuid, p_pin text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['gestor', 'admin']); v_nome text;
begin
  if p_pin is null or p_pin !~ '^\d{4,6}$' then raise exception 'O PIN deve ter de 4 a 6 dígitos numéricos.'; end if;
  update public.perfis set pin_hash = crypt(p_pin, gen_salt('bf', 10)), deve_trocar_pin = true, pin_falhas = 0, pin_bloqueado_ate = null
   where user_id = p_user returning nome into v_nome;
  if v_nome is null then raise exception 'Usuário não encontrado.'; end if;
  perform public._auditar(a.user_id, a.nome, 'PIN_REDEFINIDO', null, jsonb_build_object('usuario', v_nome));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.painel_ativar_usuario(p_user uuid, p_ativo boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['gestor', 'admin']); v_nome text;
begin
  if p_user = a.user_id then raise exception 'Você não pode desativar o próprio acesso.'; end if;
  update public.perfis set ativo = coalesce(p_ativo, true) where user_id = p_user returning nome into v_nome;
  if v_nome is null then raise exception 'Usuário não encontrado.'; end if;
  perform public._auditar(a.user_id, a.nome, case when p_ativo then 'PERFIL_ATIVADO' else 'PERFIL_DESATIVADO' end, null, jsonb_build_object('usuario', v_nome));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.painel_parametros() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['gestor', 'admin']);
  return jsonb_build_object(
    'parametros', coalesce((select jsonb_agg(jsonb_build_object('chave', chave, 'valor', valor, 'descricao', descricao) order by chave) from public.parametros), '[]'::jsonb),
    'setores', coalesce((select jsonb_agg(jsonb_build_object('code', code, 'name', name, 'sla_hours', sla_hours, 'active', active) order by id) from public.sectors), '[]'::jsonb));
end $$;

create or replace function public.painel_salvar_parametro(p_chave text, p_valor text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['admin']); v text := btrim(coalesce(p_valor, ''));
begin
  if not exists (select 1 from public.parametros where chave = p_chave) then raise exception 'Parâmetro desconhecido.'; end if;
  if p_chave in ('mfa_gestor_obrigatorio', 'pin_obrigatorio_transferencia', 'pin_obrigatorio_sessao', 'assinatura_obrigatoria') then
    if v not in ('true', 'false') then raise exception 'Use true ou false.'; end if;
  elsif p_chave = 'fim_turnos' then
    if v !~ '^([01]?\d|2[0-3]):[0-5]\d(,([01]?\d|2[0-3]):[0-5]\d){0,5}$' then raise exception 'Use horários HH:MM separados por vírgula (ex.: 13:00,19:00).'; end if;
  elsif p_chave in ('inatividade_min', 'transito_max_horas', 'validade_aviso_dias', 'saldo_baixo_sessoes', 'suspeita_horas', 'ciclo_parado_dias') then
    if v !~ '^\d{1,4}(\.\d)?$' or v::numeric < 1 then raise exception 'Informe um número positivo.'; end if;
    if p_chave = 'inatividade_min' and v::numeric not between 5 and 1440 then raise exception 'Inatividade: de 5 a 1440 minutos.'; end if;
  else raise exception 'Parâmetro não editável.'; end if;
  update public.parametros set valor = v, atualizado_em = now() where chave = p_chave;
  perform public._auditar(a.user_id, a.nome, 'PARAMETRO_ALTERADO', null, jsonb_build_object('chave', p_chave, 'valor', v));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.painel_salvar_sla(p_setor text, p_horas numeric) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['admin']);
begin
  if p_horas is null or p_horas <= 0 or p_horas > 720 then raise exception 'SLA entre 0,5 e 720 horas.'; end if;
  update public.sectors set sla_hours = p_horas where code = upper(p_setor);
  if not found then raise exception 'Setor não encontrado.'; end if;
  perform public._auditar(a.user_id, a.nome, 'SLA_ALTERADO', null, jsonb_build_object('setor', upper(p_setor), 'horas', p_horas));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 4 $$;
insert into public.schema_versao (versao, arquivo) values (4, '04_painel_gestor.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 05_lote_etiquetas.sql >>>>>>>>>>
-- =====================================================================
-- 05 · CADASTRO EM LOTE (CSV/XLSX) E DADOS DAS ETIQUETAS (QR da capa da pasta)
-- Rode DEPOIS de 04. Idempotente.
-- O QR leva só "CG:<código da pasta>" (8 caracteres aleatórios): sem nome, matrícula ou número da guia.
-- =====================================================================

create or replace function public._data_flex(p text) returns date
language plpgsql immutable as $$
declare v text := btrim(coalesce(p, ''));
begin
  if v = '' then return null; end if;
  if v ~ '^\d{4}-\d{2}-\d{2}$' then return v::date; end if;
  if v ~ '^\d{1,2}/\d{1,2}/\d{4}$' then return to_date(v, 'DD/MM/YYYY'); end if;
  raise exception 'Data "%" inválida (use AAAA-MM-DD ou DD/MM/AAAA).', v;
end $$;

-- linhas: [{"guide_number","patient_name","guide_type","payer_type","payer_name","valid_until","total_sessions"}]
-- p_simular = true: valida tudo e desfaz (sem PIN). Cada linha é independente: erro em uma não barra as outras.
create or replace function public.guia_importar(p_linhas jsonb, p_simular boolean default true, p_pin text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias']); c record; r jsonb; i int := 0; v_ok int := 0; v_err int := 0;
        v_saida jsonb := '[]'::jsonb; g public.guides%rowtype; v_tipo text; v_pag text; v_metodo text := 'sessao'; v_vistos text[] := '{}'; v_num text;
begin
  if public.meu_setor_codigo() <> 'CENTRAL' then raise exception 'Só a Central de Guias cadastra guias.'; end if;
  if p_linhas is null or jsonb_typeof(p_linhas) <> 'array' or jsonb_array_length(p_linhas) = 0 then raise exception 'Nenhuma linha para importar.'; end if;
  if jsonb_array_length(p_linhas) > 500 then raise exception 'Máximo de 500 guias por importação.'; end if;
  if not coalesce(p_simular, true) then
    select * into c from public._confirmar(a.user_id, p_pin, false);
    if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
    v_metodo := c.metodo;
  end if;
  for r in select * from jsonb_array_elements(p_linhas) loop
    i := i + 1;
    begin
      v_num := upper(btrim(coalesce(r ->> 'guide_number', '')));
      if v_num <> '' and v_num = any (v_vistos) then raise exception 'Número % repetido no arquivo.', v_num; end if;
      v_vistos := v_vistos || v_num;
      v_tipo := case lower(btrim(coalesce(r ->> 'guide_type', '')))
                  when 'consulta' then 'consultation' when 'consultation' then 'consultation'
                  when 'tratamento' then 'treatment' when 'quimioterapia' then 'treatment' when 'quimio' then 'treatment' when 'treatment' then 'treatment'
                  else null end;
      v_pag := case lower(btrim(coalesce(r ->> 'payer_type', '')))
                 when 'sus' then 'SUS' when 'convenio' then 'convenio' when 'convênio' then 'convenio' when 'particular' then 'particular' else null end;
      g := public._criar_guia(a, r ->> 'guide_number', r ->> 'patient_name', v_tipo, v_pag, null, public._data_flex(r ->> 'valid_until'),
                              nullif(btrim(r ->> 'total_sessions'), '')::int, v_metodo, 'Importação em lote');
      if coalesce(p_simular, true) then raise exception using errcode = 'P0777', message = 'SIMULACAO'; end if;
      v_ok := v_ok + 1;
      v_saida := v_saida || jsonb_build_array(jsonb_build_object('linha', i, 'guide_number', g.guide_number, 'paciente', g.patient_name, 'ok', true, 'id', g.id, 'folder_code', g.folder_code));
    exception
      when sqlstate 'P0777' then
        v_ok := v_ok + 1;
        v_saida := v_saida || jsonb_build_array(jsonb_build_object('linha', i, 'guide_number', v_num, 'paciente', left(r ->> 'patient_name', 60), 'ok', true));
      when others then
        v_err := v_err + 1;
        v_saida := v_saida || jsonb_build_array(jsonb_build_object('linha', i, 'guide_number', v_num, 'paciente', left(r ->> 'patient_name', 60), 'ok', false,
                     'erro', case when sqlerrm like '%invalid input syntax%' then 'Valor numérico inválido.' else sqlerrm end));
    end;
  end loop;
  if not coalesce(p_simular, true) then
    perform public._auditar(a.user_id, a.nome, 'GUIAS_IMPORTADAS', null, jsonb_build_object('criadas', v_ok, 'com_erro', v_err));
  end if;
  return jsonb_build_object('ok', true, 'simulacao', coalesce(p_simular, true), 'validas', v_ok, 'com_erro', v_err, 'linhas', v_saida);
end $$;

-- dados para imprimir as etiquetas (QR da pasta)
create or replace function public.guia_etiquetas(p_ids bigint[]) returns jsonb
language plpgsql stable set search_path = public as $$
begin
  if public.meu_papel() not in ('central_guias', 'gestor', 'admin') then raise exception 'Seu perfil não imprime etiquetas.' using errcode = '42501'; end if;
  if p_ids is null or cardinality(p_ids) = 0 or cardinality(p_ids) > 300 then raise exception 'Selecione de 1 a 300 guias.'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', g.id, 'guide_number', g.guide_number, 'folder_code', g.folder_code,
      'qr', 'CG:' || g.folder_code, 'patient_name', g.patient_name, 'guide_type', g.guide_type, 'payer_type', g.payer_type,
      'valid_until', g.valid_until, 'total_sessions', g.total_sessions) order by g.id)
    from public.guides g where g.id = any (p_ids)), '[]'::jsonb);
end $$;

-- guias criadas hoje/recentes (para reimprimir etiquetas)
create or replace function public.guias_recentes(p_horas int default 24) returns jsonb
language plpgsql stable set search_path = public as $$
begin
  if public.meu_papel() not in ('central_guias', 'gestor', 'admin') then raise exception 'Acesso negado.' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(to_jsonb(x) order by x.id desc) from (
    select id, guide_number, folder_code, patient_name, guide_type, payer_type, valid_until, total_sessions, created_at
      from public.v_guias_custodia where created_at > now() - make_interval(hours => greatest(1, least(coalesce(p_horas, 24), 720))) limit 300) x), '[]'::jsonb);
end $$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 5 $$;
insert into public.schema_versao (versao, arquivo) values (5, '05_lote_etiquetas.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 06_mfa.sql >>>>>>>>>>
-- =====================================================================
-- 06 · VERIFICAÇÃO EM DUAS ETAPAS (TOTP) — gestor/admin
-- Rode DEPOIS de 05. Idempotente. Com fator verificado e sessão aal1, public._uid() devolve NULL e nada funciona
-- até o código do aplicativo autenticador ser informado (aal2). Parâmetro mfa_gestor_obrigatorio exige o fator de gestor/admin.
-- =====================================================================
create or replace function public.mfa_estado() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_aal text; v_tem boolean; v_gestor boolean; v_exige boolean;
begin
  if v_uid is null then raise exception 'Sessão inválida.' using errcode = '28000'; end if;
  begin v_aal := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'aal', 'aal1');
  exception when others then v_aal := 'aal1'; end;
  v_tem := exists (select 1 from auth.mfa_factors where user_id = v_uid and status::text = 'verified');
  v_gestor := exists (select 1 from public.perfis where user_id = v_uid and ativo and papel in ('gestor', 'admin'));
  v_exige := v_gestor and coalesce((select valor = 'true' from public.parametros where chave = 'mfa_gestor_obrigatorio'), false);
  return jsonb_build_object('aal', v_aal, 'tem_fator', v_tem, 'exigido', v_exige, 'gestor', v_gestor);
end $$;

create or replace function public.mfa_registrar_evento(p_evento text) returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := public._uid(); v_nome text; v_tem boolean;
begin
  if v_uid is null then raise exception 'Sessão inválida.' using errcode = '28000'; end if;
  select nome into v_nome from public.perfis where user_id = v_uid and ativo;
  if v_nome is null then raise exception 'Usuário sem perfil ativo.'; end if;
  v_tem := exists (select 1 from auth.mfa_factors where user_id = v_uid and status::text = 'verified');
  if p_evento = 'MFA_ATIVADO' and v_tem then perform public._auditar(v_uid, v_nome, 'MFA_ATIVADO', null, '{}'::jsonb);
  elsif p_evento = 'MFA_DESATIVADO' and not v_tem then perform public._auditar(v_uid, v_nome, 'MFA_DESATIVADO', null, '{}'::jsonb);
  else raise exception 'Evento não confere com a situação atual da verificação em duas etapas.'; end if;
end $$;

create or replace function public.painel_mfa_usuarios() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['gestor', 'admin']);
  return coalesce((select jsonb_agg(jsonb_build_object('user_id', p.user_id, 'nome', p.nome, 'papel', p.papel,
      'tem_fator', exists (select 1 from auth.mfa_factors f where f.user_id = p.user_id and f.status::text = 'verified')) order by p.nome)
    from public.perfis p where p.ativo), '[]'::jsonb);
end $$;

-- quem perdeu o aparelho: remove o fator (a pessoa cadastra de novo). Exige motivo e fica na auditoria.
create or replace function public.painel_resetar_mfa(p_user uuid, p_motivo text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['gestor', 'admin']); v_nome text;
begin
  if length(btrim(coalesce(p_motivo, ''))) < 5 then raise exception 'Informe o motivo (mínimo 5 caracteres).'; end if;
  select nome into v_nome from public.perfis where user_id = p_user;
  if v_nome is null then raise exception 'Usuário não encontrado.'; end if;
  delete from auth.mfa_factors where user_id = p_user;
  perform public._auditar(a.user_id, a.nome, 'MFA_REDEFINIDO', null, jsonb_build_object('usuario', v_nome, 'motivo', btrim(p_motivo)));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_resetar_mfa(p_email text) returns text
language plpgsql security definer set search_path = public as $$
declare v_uid uuid;
begin
  select id into v_uid from auth.users where lower(email) = lower(btrim(p_email));
  if v_uid is null then raise exception 'Usuário não encontrado.'; end if;
  delete from auth.mfa_factors where user_id = v_uid;
  perform public._auditar(null, 'admin (SQL Editor)', 'MFA_REDEFINIDO', null, jsonb_build_object('email', lower(btrim(p_email))));
  return 'OK';
end $$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 6 $$;
insert into public.schema_versao (versao, arquivo) values (6, '06_mfa.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 07_push_integracao.sql >>>>>>>>>>
-- =====================================================================
-- 07 · AVISOS NO APARELHO (Web Push) E INTEGRAÇÃO POR E-MAIL
-- Rode DEPOIS de 06. Idempotente. Nenhum aviso leva dado do paciente.
--
-- PUSH: ative uma vez (SQL Editor):  select public.admin_preparar_push('https://<projeto>.supabase.co/functions/v1/enviar-push');
--       (publique antes a Edge Function: supabase functions deploy enviar-push --no-verify-jwt)
-- E-MAIL: select public.admin_definir_segredo_integracao('<segredo longo>'); e use o mesmo valor no secret
--       INTEGRACAO_SEGREDO do GitHub. A integração só consegue rodar a rotina de alertas e ler/marcar a fila.
-- =====================================================================
create table if not exists public.push_config (
  id            int primary key default 1 check (id = 1),
  url           text not null check (url ~ '^https://'),
  segredo       text not null check (length(segredo) >= 24),
  vapid_publica text check (vapid_publica is null or length(vapid_publica) between 80 and 100),
  vapid_privada text check (vapid_privada is null or length(vapid_privada) between 40 and 50),
  ativo         boolean not null default false,
  atualizado_em timestamptz not null default now()
);
create table if not exists public.push_inscricoes (
  id        bigint generated always as identity primary key,
  user_id   uuid not null references auth.users(id) on delete cascade,
  endpoint  text not null unique check (endpoint ~ '^https://' and length(endpoint) <= 700),
  p256dh    text not null check (length(p256dh) between 60 and 120),
  auth      text not null check (length(auth) between 16 and 40),
  agente    text check (length(agente) <= 160),
  criado_em timestamptz not null default now()
);
create table if not exists public.integracao_config (
  id           int primary key default 1 check (id = 1),
  segredo_hash text not null,
  atualizado_em timestamptz not null default now()
);
alter table public.push_config enable row level security;
alter table public.push_inscricoes enable row level security;
alter table public.integracao_config enable row level security;
revoke all on public.push_config, public.push_inscricoes, public.integracao_config from anon, authenticated;

-- ---- Web Push -------------------------------------------------------
create or replace function public.push_chave_publica() returns text
language sql stable security definer set search_path = public as $$
  select vapid_publica from public.push_config where ativo and public._uid() is not null $$;

create or replace function public.push_registrar(p_endpoint text, p_p256dh text, p_auth text, p_agente text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil();
begin
  if not exists (select 1 from public.push_config where ativo) then raise exception 'Os avisos no aparelho ainda não foram ativados pelo administrador.'; end if;
  if p_endpoint is null or p_endpoint !~ '^https://' or length(p_endpoint) > 700 then raise exception 'Aparelho inválido para receber avisos.'; end if;
  insert into public.push_inscricoes (user_id, endpoint, p256dh, auth, agente) values (a.user_id, p_endpoint, p_p256dh, p_auth, left(p_agente, 160))
  on conflict (endpoint) do update set user_id = excluded.user_id, p256dh = excluded.p256dh, auth = excluded.auth, agente = excluded.agente, criado_em = now();
  delete from public.push_inscricoes where user_id = a.user_id and id not in
    (select id from public.push_inscricoes where user_id = a.user_id order by criado_em desc, id desc limit 5);
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.push_remover(p_endpoint text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil();
begin
  delete from public.push_inscricoes where user_id = a.user_id and endpoint = p_endpoint;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public._enviar_push(p_emails text[], p_titulo text, p_corpo text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare c public.push_config%rowtype; v_subs jsonb;
begin
  select * into c from public.push_config where id = 1 and ativo;
  if not found or p_emails is null then return; end if;
  select jsonb_agg(jsonb_build_object('endpoint', i.endpoint, 'keys', jsonb_build_object('p256dh', i.p256dh, 'auth', i.auth))) into v_subs
    from public.push_inscricoes i join public.perfis p on p.user_id = i.user_id
   where p.ativo and lower(p.email) = any (select lower(e) from unnest(p_emails) e);
  if v_subs is null then return; end if;
  execute 'select net.http_post(url := $1, body := $2, headers := $3)' using c.url,
    jsonb_build_object('subs', v_subs, 'payload', jsonb_build_object('title', left(p_titulo, 120), 'body', left(p_corpo, 200), 'url', './')),
    jsonb_build_object('x-push-secret', c.segredo, 'content-type', 'application/json');
exception when others then null;   -- aviso é conveniência: nunca derruba a rotina
end $$;

create or replace function public.push_config_servico() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('segredo', c.segredo, 'vapid_publica', c.vapid_publica, 'vapid_privada', c.vapid_privada,
                            'assunto', 'mailto:' || coalesce((select p.email from public.perfis p where p.papel = 'admin' and p.ativo and p.email is not null limit 1), 'avisos@example.org'))
    from public.push_config c where c.id = 1 $$;

create or replace function public.push_salvar_chaves(p_publica text, p_privada text) returns text
language plpgsql security definer set search_path = public as $$
begin
  if coalesce(length(p_publica), 0) not between 80 and 100 or coalesce(length(p_privada), 0) not between 40 and 50 then raise exception 'Chaves VAPID inválidas.'; end if;
  update public.push_config set vapid_publica = p_publica, vapid_privada = p_privada, ativo = true, atualizado_em = now() where id = 1 and vapid_privada is null;
  if not found then return 'IGNORADO: as chaves já existem.'; end if;
  perform public._auditar(null, 'Sistema', 'PUSH_CHAVES_GERADAS', null, '{}'::jsonb);
  return 'OK';
end $$;

create or replace function public.admin_preparar_push(p_url text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare v_segredo text := encode(gen_random_bytes(24), 'hex'); v_insc int;
begin
  if p_url is null or p_url !~ '^https://[^ ]+/functions/v1/[a-z0-9_-]+$' then
    return 'ERRO: informe o endereço da função, ex.: https://xxxx.supabase.co/functions/v1/enviar-push';
  end if;
  if not exists (select 1 from pg_extension where extname = 'pg_net') then return 'ERRO: ative a extensão pg_net (Database > Extensions) e rode de novo.'; end if;
  insert into public.push_config (id, url, segredo, vapid_publica, vapid_privada, ativo, atualizado_em) values (1, p_url, v_segredo, null, null, false, now())
  on conflict (id) do update set url = excluded.url, segredo = excluded.segredo, vapid_publica = null, vapid_privada = null, ativo = false, atualizado_em = now();
  delete from public.push_inscricoes; get diagnostics v_insc = row_count;
  perform public._auditar(null, 'Sistema', 'PUSH_PREPARADO', null, jsonb_build_object('url', p_url, 'inscricoes_removidas', v_insc));
  execute 'select net.http_post(url := $1, body := $2, headers := $3)' using p_url, jsonb_build_object('acao', 'gerar_chaves'),
    jsonb_build_object('x-push-secret', v_segredo, 'content-type', 'application/json');
  return 'OK: pedido enviado. Confira em alguns segundos: select ativo, vapid_publica is not null from public.push_config;';
end $$;

-- ---- Integração por e-mail (GitHub Actions / SMTP) ------------------
create or replace function public.admin_definir_segredo_integracao(p_segredo text) returns text
language plpgsql security definer set search_path = public, extensions as $$
begin
  if p_segredo is null or length(p_segredo) < 24 then raise exception 'O segredo deve ter pelo menos 24 caracteres.'; end if;
  insert into public.integracao_config (id, segredo_hash) values (1, crypt(p_segredo, gen_salt('bf', 8)))
  on conflict (id) do update set segredo_hash = excluded.segredo_hash, atualizado_em = now();
  perform public._auditar(null, 'admin (SQL Editor)', 'INTEGRACAO_SEGREDO_DEFINIDO', null, '{}'::jsonb);
  return 'OK';
end $$;

create or replace function public._segredo_ok(p_segredo text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare v text;
begin
  select segredo_hash into v from public.integracao_config where id = 1;
  if v is null or p_segredo is null or v <> crypt(p_segredo, v) then
    perform pg_sleep(1);
    raise exception 'Segredo da integração inválido.' using errcode = '28000';
  end if;
end $$;

create or replace function public.integracao_verificar(p_segredo text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public._segredo_ok(p_segredo);
  return public._rotina_guias();
end $$;

-- fila de e-mails: alertas "atenção/crítico" abertos ainda não enviados (3 tentativas); destinatários = setor responsável + gestores
create or replace function public.integracao_fila(p_segredo text, p_limite int default 30) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public._segredo_ok(p_segredo);
  update public.guide_alerts set email_status = 'nao_aplica' where email_status = 'pendente' and (resolved_at is not null or severity = 'info');
  return coalesce((select jsonb_agg(x) from (
    select a.id, case a.severity when 'critico' then '[CRÍTICO] ' else '' end || 'Controle de Guias: ' ||
             case a.kind when 'transito_parado' then 'guia em trânsito sem recebimento' when 'sla_estourado' then 'guia parada acima do prazo'
               when 'sessao_sem_baixa' then 'sessão sem baixa' when 'saldo_zerado' then 'saldo de sessões zerado' when 'guia_vencida' then 'guia vencida'
               when 'validade_proxima' then 'guia perto de vencer' when 'parada_longa' then 'guia parada fora da Central'
               when 'extraviada_suspeita' then 'guia extraviada (suspeita)' when 'fim_turno_sem_retorno' then 'guia sem retorno no fim do turno'
               when 'ciclo_parado' then 'ciclo de quimioterapia sem sessão' when 'pendencia_manual' then 'pendência informada' else 'pendência' end as assunto,
           a.message || E'\n\nAbra o Controle de Guias para tratar. Este aviso não contém dados do paciente.' as corpo,
           (select coalesce(array_agg(distinct p.email), '{}') from public.perfis p
             where p.ativo and p.email is not null and (p.sector_id = a.sector_id or p.papel = 'gestor')) as destinatarios
      from public.guide_alerts a
     where a.email_status in ('pendente', 'erro') and a.email_tentativas < 3 and a.resolved_at is null and a.severity in ('atencao', 'critico')
     order by a.id limit greatest(1, least(coalesce(p_limite, 30), 100))) x
    where cardinality(x.destinatarios) > 0), '[]'::jsonb);
end $$;

create or replace function public.integracao_marcar(p_segredo text, p_id bigint, p_ok boolean, p_erro text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public._segredo_ok(p_segredo);
  update public.guide_alerts set email_status = case when p_ok then 'enviado' else 'erro' end, email_tentativas = email_tentativas + case when p_ok then 0 else 1 end,
         email_erro = case when p_ok then null else left(p_erro, 200) end where id = p_id;
end $$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 7 $$;
insert into public.schema_versao (versao, arquivo) values (7, '07_push_integracao.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 08_forms_lotes.sql >>>>>>>>>>
-- =====================================================================
-- 08 · LOTES RECEBIDOS DO GOOGLE FORMS (destinatária externa, sem acesso ao sistema)
-- Rode DEPOIS de 07. Idempotente.
--
-- Fluxo: Google Forms → Apps Script (HMAC-SHA256 + timestamp + nonce) → Edge Function `forms-lote` (valida a assinatura)
--        → public._forms_ingerir_lote(...) (só service_role). A destinatária (ex.: Thalita) NUNCA tem usuário, chave anon
--        com escrita ou tela neste sistema: ela só preenche o Forms.
--
-- Minimização (LGPD): o lote guarda apenas nome do paciente + posição + vínculo opcional com a guia existente.
-- Não guarda e-mail de quem preencheu, IP, texto livre nem metadados do Forms. A auditoria global NÃO leva nomes.
-- O lote NÃO altera a custódia (Central/Recepção/Quimio/Faturamento): é um registro de entrega a uma destinatária externa.
-- =====================================================================

insert into public.parametros (chave, valor, descricao) values
  ('forms_ativo',         'true',    'Liga/desliga a ingestão de lotes do Google Forms (alterar só pelo SQL Editor).'),
  ('forms_destinatarios', 'Thalita', 'Destinatárias aceitas no Forms, separadas por vírgula (alterar só pelo SQL Editor).')
on conflict (chave) do nothing;

create table if not exists public.forms_lotes (
  id               bigint generated always as identity primary key,
  chave            text not null unique check (chave ~ '^[A-Za-z0-9_.:-]{8,100}$'),   -- idempotência (nonce/id da resposta)
  destinatario     text not null check (length(btrim(destinatario)) between 2 and 60),
  tipo             text not null default 'envio' check (tipo in ('envio', 'recebimento')),
  origem           text not null default 'google_forms',
  total_nomes      int not null check (total_nomes between 1 and 50),
  criado_em        timestamptz not null default now()
);

create table if not exists public.forms_lote_itens (
  id             bigint generated always as identity primary key,
  lote_id        bigint not null references public.forms_lotes(id),
  posicao        int not null,
  patient_name   text not null check (length(patient_name) between 3 and 120),
  patient_search text generated always as (public._norm_nome(patient_name)) stored,
  guide_id       bigint references public.guides(id),
  unique (lote_id, patient_search)
);
create index if not exists ix_lote_itens_guia on public.forms_lote_itens(guide_id) where guide_id is not null;

do $$
declare t text;
begin
  foreach t in array array['forms_lotes', 'forms_lote_itens'] loop
    execute format('drop trigger if exists trg_%1$s_imutavel on public.%1$s', t);
    execute format('create trigger trg_%1$s_imutavel before update or delete on public.%1$s
                    for each row execute function public._bloquear_alteracao()', t);
    execute format('drop trigger if exists trg_%1$s_sem_truncate on public.%1$s', t);
    execute format('create trigger trg_%1$s_sem_truncate before truncate on public.%1$s
                    for each statement execute function public._bloquear_alteracao()', t);
  end loop;
end $$;

-- Sem política e sem GRANT: o cliente só enxerga lotes por lotes_listar() (perfil Central/gestor/admin).
alter table public.forms_lotes      enable row level security;
alter table public.forms_lote_itens enable row level security;
revoke all on public.forms_lotes, public.forms_lote_itens from anon, authenticated;

-- Resumo sem nomes (é o que volta para o Apps Script)
create or replace function public._forms_lote_resumo(p_id bigint, p_duplicado boolean) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('ok', true, 'duplicado', p_duplicado, 'lote_id', l.id, 'destinatario', l.destinatario, 'tipo', l.tipo,
           'total', l.total_nomes,
           'vinculadas', (select count(*) from public.forms_lote_itens i where i.lote_id = l.id and i.guide_id is not null),
           'sem_guia',   (select count(*) from public.forms_lote_itens i where i.lote_id = l.id and i.guide_id is null))
    from public.forms_lotes l where l.id = p_id $$;

-- Ingestão (SOMENTE service_role, via Edge Function). Idempotente pela chave. Nomes inválidos são recusados (posição, sem eco do texto).
create or replace function public._forms_ingerir_lote(p_chave text, p_destinatario text, p_tipo text, p_nomes text[]) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_id bigint; v_dest text; v_n text; v_nome text; v_busca text; i int := 0; v_ok int := 0; v_rej jsonb := '[]'::jsonb;
        v_guia bigint; v_qtd int; v_vistos text[] := '{}'; v_tipo text := coalesce(nullif(btrim(p_tipo), ''), 'envio');
begin
  if public._param('forms_ativo', 'true') <> 'true' then raise exception 'Integração com o Google Forms desativada.' using errcode = '42501'; end if;
  if p_chave is null or p_chave !~ '^[A-Za-z0-9_.:-]{8,100}$' then raise exception 'Chave de idempotência inválida.'; end if;
  if v_tipo not in ('envio', 'recebimento') then raise exception 'Tipo inválido (envio ou recebimento).'; end if;
  if p_nomes is null or cardinality(p_nomes) not between 1 and 50 then raise exception 'Informe de 1 a 50 nomes.'; end if;
  select btrim(x) into v_dest from unnest(string_to_array(public._param('forms_destinatarios', ''), ',')) x
   where public._norm_nome(x) = public._norm_nome(p_destinatario) and btrim(x) <> '' limit 1;
  if v_dest is null then raise exception 'Destinatária não autorizada.' using errcode = '42501'; end if;

  insert into public.forms_lotes (chave, destinatario, tipo, total_nomes) values (p_chave, v_dest, v_tipo, cardinality(p_nomes))
    on conflict (chave) do nothing returning id into v_id;
  if v_id is null then
    return public._forms_lote_resumo((select id from public.forms_lotes where chave = p_chave), true);
  end if;

  foreach v_n in array p_nomes loop
    i := i + 1;
    begin
      v_nome := public._validar_nome_paciente(v_n); v_busca := public._norm_nome(v_nome);
      if v_busca = any (v_vistos) then raise exception 'repetido'; end if;
      v_vistos := v_vistos || v_busca;
      select count(*), min(id) into v_qtd, v_guia from public.guides where patient_search = v_busca and current_status <> 'concluida';
      insert into public.forms_lote_itens (lote_id, posicao, patient_name, guide_id) values (v_id, i, v_nome, case when v_qtd = 1 then v_guia end);
      if v_qtd = 1 then
        perform public._auditar(null, 'Google Forms', 'GUIA_LOTE_FORMS', v_guia, jsonb_build_object('lote', v_id, 'destinatario', v_dest, 'tipo', v_tipo));
      end if;
      v_ok := v_ok + 1;
    exception when others then
      v_rej := v_rej || jsonb_build_array(jsonb_build_object('posicao', i, 'motivo', case when sqlerrm = 'repetido' then 'nome repetido no lote' else 'nome inválido' end));
    end;
  end loop;
  if v_ok = 0 then raise exception 'Nenhum nome válido no lote.'; end if;
  perform public._auditar(null, 'Google Forms', 'LOTE_FORMS', null,
            jsonb_build_object('lote', v_id, 'destinatario', v_dest, 'tipo', v_tipo, 'gravados', v_ok, 'rejeitados', jsonb_array_length(v_rej)));
  return public._forms_lote_resumo(v_id, false) || jsonb_build_object('rejeitados_posicoes', v_rej, 'gravados', v_ok);
end $$;

-- Tela "Lotes (Forms)": Central/gestor/admin
create or replace function public.lotes_listar(p_limite int default 30) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  return coalesce((select jsonb_agg(x order by x.id desc) from (
    select l.id, l.criado_em, l.destinatario, l.tipo, l.total_nomes as total, (l.total_nomes - (select count(*) from public.forms_lote_itens c where c.lote_id = l.id)) as rejeitados,
           (select coalesce(jsonb_agg(jsonb_build_object('posicao', i.posicao, 'paciente', i.patient_name,
                     'guia', case when g.id is null then null else jsonb_build_object('id', g.id, 'guide_number', g.guide_number,
                             'current_status', g.current_status, 'sector_name', s.name) end) order by i.posicao), '[]'::jsonb)
              from public.forms_lote_itens i left join public.guides g on g.id = i.guide_id left join public.sectors s on s.id = g.current_sector_id
             where i.lote_id = l.id) as itens
      from public.forms_lotes l order by l.id desc limit greatest(1, least(coalesce(p_limite, 30), 100))) x), '[]'::jsonb);
end $$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 8 $$;
insert into public.schema_versao (versao, arquivo) values (8, '08_forms_lotes.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 09_convenios_sync.sql >>>>>>>>>>
-- =====================================================================
-- 09 · CONVÊNIOS, CADASTRO ENXUTO, EXCLUSÃO LÓGICA, SINCRONIZAÇÃO (planilha Google + e-mail) E GESTÃO DE ACESSOS
-- Rode DEPOIS de 08. Idempotente. Custo zero: a fila é processada pela Edge Function `guia-sync`
-- (Apps Script para a planilha; Brevo, plano gratuito, para o e-mail). Nenhum nome de paciente é guardado na fila.
--
--  * convenios: CRUD por RPC (SUS e Particular já vêm cadastrados); alimenta o cadastro e os filtros.
--  * guia_registrar: só nome + convênio + localização (demais campos opcionais).
--  * guia_excluir: exclusão LÓGICA — a guia some das telas, o nome é apagado ("[excluído #n]") e a auditoria
--    segue sem dados pessoais. Não há como recuperar o nome.
--  * sync_fila: jobs planilha_criar / planilha_excluir / email_criar, com status, tentativas e "reprocessar".
--  * acessos_*: o DONO (parâmetro dono_email; padrão = perfil mais antigo) lista, cria e desativa acessos.
-- Parâmetros (SQL Editor): sync_ativo, email_com_nomes, dono_email, url_sistema.
-- =====================================================================

insert into public.parametros (chave, valor, descricao) values
  ('sync_ativo', 'true', 'Liga a sincronização com a planilha Google e o e-mail de nova guia'),
  ('email_com_nomes', 'true', 'O e-mail ao setor traz o nome dos pacientes (false = só número da guia)'),
  ('dono_email', '', 'E-mail do proprietário (vazio = perfil mais antigo). Só ele gerencia acessos'),
  ('url_sistema', '', 'Endereço do site (https://...), usado no botão do e-mail')
on conflict (chave) do nothing;

-- ---------------------------------------------------------------------
-- 1. CONVÊNIOS
-- ---------------------------------------------------------------------
create table if not exists public.convenios (
  id        bigint generated always as identity primary key,
  nome      text not null check (length(btrim(nome)) between 2 and 60),
  nome_norm text generated always as (public._norm_nome(nome)) stored,
  ativo     boolean not null default true,
  criado_em timestamptz not null default now(),
  criado_por uuid references auth.users(id),
  unique (nome_norm)
);
alter table public.convenios enable row level security;
revoke all on public.convenios from anon, authenticated;
grant select (id, nome, ativo) on public.convenios to authenticated;   -- a visão da custódia (security invoker) precisa ler o nome
drop policy if exists convenios_ler on public.convenios;
create policy convenios_ler on public.convenios for select to authenticated using (public.meu_papel() is not null);
insert into public.convenios (nome) values ('SUS'), ('Particular') on conflict (nome_norm) do nothing;

alter table public.guides add column if not exists convenio_id bigint references public.convenios(id);
alter table public.guides add column if not exists excluida_em timestamptz;
alter table public.guides add column if not exists excluida_por uuid references auth.users(id);
alter table public.guides add column if not exists sync_id uuid not null default gen_random_uuid();
create unique index if not exists ux_guides_sync on public.guides(sync_id);
create index if not exists ix_guides_convenio on public.guides(convenio_id);
-- guias antigas sem convênio: liga ao SUS/Particular pelo tipo de pagador
update public.guides set convenio_id = (select id from public.convenios where nome_norm = case payer_type when 'SUS' then 'sus' else 'particular' end)
 where convenio_id is null and payer_type in ('SUS', 'particular');

grant select (convenio_id, excluida_em, sync_id) on public.guides to authenticated;

drop view if exists public.v_guias_custodia;
create view public.v_guias_custodia with (security_invoker = true) as
select g.id, g.guide_number, g.folder_code, g.patient_name, g.patient_search, g.guide_type, g.payer_type, g.payer_name, g.convenio_id, cv.nome as convenio_nome, g.sync_id, g.valid_until,
       g.total_sessions, g.used_sessions, g.remaining_sessions, g.current_status,
       g.current_sector_id, s.code as sector_code, s.name as sector_name,
       g.current_holder_name, g.current_holder_user_id,
       g.dispatch_to_sector_id, ds.code as dispatch_to_code, ds.name as dispatch_to_name, g.dispatched_at, g.dispatched_by_name,
       g.dispatch_is_return, g.return_to_sector_id, rs.code as return_to_code,
       g.cycle_custody, g.open_session_at, g.last_session_at, g.missing_since, g.last_moved_at, g.created_at, g.closed_at,
       round((extract(epoch from (now() - g.last_moved_at)) / 3600.0)::numeric, 1) as horas_parada,
       (g.valid_until - public._hoje()) as dias_para_vencer,
       case when g.current_status = 'concluida' then null
            when g.current_status = 'em_transito' then public._param('transito_max_horas', '4')::numeric
            when g.cycle_custody and g.open_session_at is not null then s.sla_hours
            when g.cycle_custody then null
            when g.current_status = 'extraviada_suspeita' then null
            else s.sla_hours end as limite_horas,
       (select count(*) from public.guide_alerts a where a.guide_id = g.id and a.resolved_at is null)::int as alertas_abertos
  from public.guides g
  join public.sectors s on s.id = g.current_sector_id
  left join public.sectors ds on ds.id = g.dispatch_to_sector_id
  left join public.sectors rs on rs.id = g.return_to_sector_id
  left join public.convenios cv on cv.id = g.convenio_id
 where g.excluida_em is null;
grant select on public.v_guias_custodia to authenticated;

create or replace function public.convenios_listar(p_somente_ativos boolean default false) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil();
  return coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'nome', c.nome, 'ativo', c.ativo,
            'em_uso', (select count(*) from public.guides g where g.convenio_id = c.id and g.excluida_em is null)) order by c.nome_norm)
          from public.convenios c where (not p_somente_ativos or c.ativo)), '[]'::jsonb);
end $$;

create or replace function public.convenio_salvar(p_id bigint, p_nome text, p_ativo boolean default true) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'gestor', 'admin']); v_nome text := btrim(coalesce(p_nome, '')); c public.convenios%rowtype;
begin
  if length(v_nome) not between 2 and 60 then raise exception 'Informe o nome do convênio (2 a 60 caracteres).'; end if;
  if exists (select 1 from public.convenios where nome_norm = public._norm_nome(v_nome) and id is distinct from p_id) then
    raise exception 'Já existe um convênio chamado "%".', v_nome;
  end if;
  if p_id is null then
    insert into public.convenios (nome, ativo, criado_por) values (v_nome, coalesce(p_ativo, true), a.user_id) returning * into c;
  else
    update public.convenios set nome = v_nome, ativo = coalesce(p_ativo, ativo) where id = p_id returning * into c;
    if not found then raise exception 'Convênio não encontrado.'; end if;
  end if;
  perform public._auditar(a.user_id, a.nome, case when p_id is null then 'CONVENIO_CRIADO' else 'CONVENIO_EDITADO' end, null,
            jsonb_build_object('convenio_id', c.id, 'nome', c.nome, 'ativo', c.ativo));
  return jsonb_build_object('ok', true, 'convenio', jsonb_build_object('id', c.id, 'nome', c.nome, 'ativo', c.ativo));
end $$;

create or replace function public.convenio_excluir(p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'gestor', 'admin']); c public.convenios%rowtype; n int;
begin
  select * into c from public.convenios where id = p_id;
  if not found then raise exception 'Convênio não encontrado.'; end if;
  if c.nome_norm in ('sus', 'particular') then raise exception '"%" é um convênio padrão do sistema: desative-o em vez de excluir.', c.nome; end if;
  select count(*) into n from public.guides where convenio_id = p_id;
  if n > 0 then raise exception 'Há % guia(s) vinculada(s) a "%". Desative o convênio em vez de excluir.', n, c.nome; end if;
  delete from public.convenios where id = p_id;
  perform public._auditar(a.user_id, a.nome, 'CONVENIO_EXCLUIDO', null, jsonb_build_object('convenio_id', p_id, 'nome', c.nome));
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
-- 2. FILA DE SINCRONIZAÇÃO (sem nomes: o conteúdo é montado na hora do envio)
-- ---------------------------------------------------------------------
create table if not exists public.sync_fila (
  id            bigint generated always as identity primary key,
  guide_id      bigint not null references public.guides(id),
  sync_id       uuid not null,
  tipo          text not null check (tipo in ('planilha_criar', 'planilha_excluir', 'email_criar')),
  status        text not null default 'pendente' check (status in ('pendente', 'enviando', 'enviado', 'erro', 'cancelado')),
  tentativas    int not null default 0,
  erro          text check (erro is null or length(erro) <= 300),
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default now(),
  unique (guide_id, tipo)
);
create index if not exists ix_sync_status on public.sync_fila(status, id);
alter table public.sync_fila enable row level security;
revoke all on public.sync_fila from anon, authenticated;

create or replace function public._sync_enfileirar(p_guide_id bigint, p_tipos text[]) returns void
language plpgsql security definer set search_path = public as $$
declare g public.guides%rowtype; t text;
begin
  if public._param('sync_ativo', 'true') <> 'true' then return; end if;
  select * into g from public.guides where id = p_guide_id;
  foreach t in array p_tipos loop
    insert into public.sync_fila (guide_id, sync_id, tipo) values (g.id, g.sync_id, t)
    on conflict (guide_id, tipo) do update set status = 'pendente', tentativas = 0, erro = null, atualizado_em = now();
  end loop;
end $$;

create or replace function public.sync_autorizado() returns boolean
language plpgsql stable security definer set search_path = public as $$
begin perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']); return true; end $$;

create or replace function public.sync_status(p_limite int default 40) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  return jsonb_build_object(
    'pendentes', (select count(*) from public.sync_fila where status in ('pendente', 'enviando')),
    'com_erro',  (select count(*) from public.sync_fila where status = 'erro'),
    'itens', coalesce((select jsonb_agg(x order by x.id desc) from (
        select f.id, f.tipo, f.status, f.tentativas, f.erro, f.atualizado_em, g.id as guia_id,
               case when g.excluida_em is null then g.guide_number else null end as guide_number
          from public.sync_fila f join public.guides g on g.id = f.guide_id
         order by f.id desc limit greatest(1, least(coalesce(p_limite, 40), 200))) x), '[]'::jsonb));
end $$;

create or replace function public.sync_reprocessar(p_id bigint default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'gestor', 'admin']); n int;
begin
  update public.sync_fila set status = 'pendente', tentativas = 0, erro = null, atualizado_em = now()
   where status = 'erro' and (p_id is null or id = p_id);
  get diagnostics n = row_count;
  perform public._auditar(a.user_id, a.nome, 'SYNC_REPROCESSAR', null, jsonb_build_object('itens', n));
  return jsonb_build_object('ok', true, 'reenfileirados', n);
end $$;

-- Reserva jobs para a Edge Function (service_role). E-mails do mesmo setor viram uma única mensagem.
create or replace function public._sync_reservar(p_limite int default 20) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r record; v_out jsonb := '[]'::jsonb; v_ids bigint[]; v_com_nomes boolean := public._param('email_com_nomes', 'true') = 'true';
        s record; v_itens jsonb; v_dest jsonb; v_cancel bigint[];
begin
  -- jobs "enviando" há mais de 3 min voltam para a fila
  update public.sync_fila set status = 'pendente' where status = 'enviando' and atualizado_em < now() - interval '3 minutes';

  -- planilha
  for r in select f.id, f.tipo, f.sync_id, f.guide_id from public.sync_fila f
            where f.status = 'pendente' and f.tipo in ('planilha_criar', 'planilha_excluir')
            order by f.id limit greatest(1, least(coalesce(p_limite, 20), 50)) for update skip locked loop
    if r.tipo = 'planilha_criar' then
      if exists (select 1 from public.guides where id = r.guide_id and excluida_em is not null) then
        update public.sync_fila set status = 'cancelado', atualizado_em = now() where id = r.id; continue;
      end if;
      v_out := v_out || jsonb_build_object('ids', jsonb_build_array(r.id), 'tipo', 'planilha_criar', 'dados', (
        select jsonb_build_object('sync_id', g.sync_id, 'numero', g.guide_number, 'paciente', g.patient_name,
               'convenio', coalesce(cv.nome, g.payer_name, g.payer_type), 'local', s2.name, 'status', g.current_status,
               'tipo', case g.guide_type when 'treatment' then 'Tratamento' else 'Consulta' end,
               'criada_em', to_char(g.created_at at time zone public._fuso(), 'DD/MM/YYYY HH24:MI'))
          from public.guides g join public.sectors s2 on s2.id = g.current_sector_id left join public.convenios cv on cv.id = g.convenio_id
         where g.id = r.guide_id));
    else
      v_out := v_out || jsonb_build_object('ids', jsonb_build_array(r.id), 'tipo', 'planilha_excluir', 'dados', jsonb_build_object('sync_id', r.sync_id));
    end if;
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = r.id;
  end loop;

  -- e-mail: agrupa por setor da localização atual
  for s in select g.current_sector_id as setor_id, sc.name as setor, array_agg(f.id order by f.id) as ids
             from public.sync_fila f join public.guides g on g.id = f.guide_id join public.sectors sc on sc.id = g.current_sector_id
            where f.status = 'pendente' and f.tipo = 'email_criar' and g.excluida_em is null
            group by g.current_sector_id, sc.name loop
    select coalesce(jsonb_agg(jsonb_build_object('numero', g.guide_number,
             'paciente', case when v_com_nomes then g.patient_name else null end,
             'convenio', coalesce(cv.nome, g.payer_name, g.payer_type),
             'tipo', case g.guide_type when 'treatment' then 'Tratamento' else 'Consulta' end) order by f.id), '[]'::jsonb)
      into v_itens
      from public.sync_fila f join public.guides g on g.id = f.guide_id left join public.convenios cv on cv.id = g.convenio_id
     where f.id = any (s.ids);
    select coalesce(jsonb_agg(distinct p.email), '[]'::jsonb) into v_dest
      from public.perfis p where p.ativo and p.sector_id = s.setor_id and coalesce(p.email, '') <> '';
    v_out := v_out || jsonb_build_object('ids', to_jsonb(s.ids), 'tipo', 'email_criar', 'dados', jsonb_build_object(
        'setor', s.setor, 'destinatarios', v_dest, 'itens', v_itens, 'url', nullif(public._param('url_sistema', ''), ''),
        'gerado_em', to_char(now() at time zone public._fuso(), 'DD/MM/YYYY HH24:MI')));
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = any (s.ids);
  end loop;
  -- e-mails de guias já excluídas não são enviados
  update public.sync_fila f set status = 'cancelado', atualizado_em = now()
    from public.guides g where g.id = f.guide_id and g.excluida_em is not null and f.tipo = 'email_criar' and f.status = 'pendente';
  return v_out;
end $$;

create or replace function public._sync_marcar(p_ids bigint[], p_ok boolean, p_erro text default null) returns void
language sql security definer set search_path = public as $$
  update public.sync_fila set status = case when p_ok then 'enviado' else 'erro' end, erro = case when p_ok then null else left(coalesce(p_erro, 'Falha no envio.'), 300) end,
         atualizado_em = now() where id = any (p_ids) and status <> 'cancelado' $$;

-- ---------------------------------------------------------------------
-- 3. REGISTRAR GUIA (cadastro enxuto): nome + convênio + localização
-- ---------------------------------------------------------------------
create or replace function public.guia_registrar(
  p_patient_name text, p_convenio_id bigint, p_local text default 'CENTRAL', p_guide_type text default 'consultation',
  p_guide_number text default null, p_valid_until date default null, p_total_sessions int default null,
  p_pin text default null, p_notas text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias']); c record; g public.guides%rowtype; v public.convenios%rowtype;
        v_nome text; v_num text; v_pasta text; v_setor public.sectors%rowtype; v_status text; v_sess int; v_pag text; v_ciclo boolean;
begin
  if public.meu_setor_codigo() <> 'CENTRAL' then raise exception 'Só a Central de Guias abre guias.'; end if;
  select * into c from public._confirmar(a.user_id, p_pin, false);
  if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
  v_nome := public._validar_nome_paciente(p_patient_name);
  select * into v from public.convenios where id = p_convenio_id;
  if not found then raise exception 'Escolha o convênio.'; end if;
  if not v.ativo then raise exception 'O convênio "%" está desativado.', v.nome; end if;
  v_pag := case v.nome_norm when 'sus' then 'SUS' when 'particular' then 'particular' else 'convenio' end;
  select * into v_setor from public.sectors where code = upper(coalesce(nullif(btrim(p_local), ''), 'CENTRAL')) and active;
  if not found then raise exception 'Localização inválida (CENTRAL, RECEPCAO, QUIMIO ou FATURAMENTO).'; end if;
  if p_guide_type not in ('consultation', 'treatment') then raise exception 'Tipo da guia inválido (consulta ou tratamento).'; end if;
  if p_valid_until is not null and p_valid_until < public._hoje() then raise exception 'A validade (%) já passou.', public._fmt_data(p_valid_until); end if;
  v_sess := case when p_guide_type = 'treatment' then coalesce(p_total_sessions, 1) else 0 end;
  if p_guide_type = 'treatment' and v_sess not between 1 and 500 then raise exception 'Total de sessões inválido (1 a 500).'; end if;
  v_pasta := public._novo_codigo_pasta();
  v_num := upper(btrim(coalesce(p_guide_number, '')));
  if v_num = '' then v_num := 'S-' || v_pasta;
  elsif v_num !~ '^[A-Z0-9][A-Z0-9./-]{2,39}$' then raise exception 'Número da guia inválido (3 a 40 caracteres: letras, números, ponto, barra ou hífen).';
  end if;
  if exists (select 1 from public.guides where guide_number = v_num) then raise exception 'Já existe uma guia com o número %.', v_num; end if;
  v_status := public._status_por_setor(v_setor.code);
  v_ciclo := v_setor.code = 'QUIMIO' and p_guide_type = 'treatment';
  insert into public.guides (guide_number, folder_code, patient_name, guide_type, payer_type, payer_name, convenio_id, valid_until, total_sessions,
                             current_status, current_sector_id, current_holder_name, current_holder_user_id, cycle_custody, created_by)
  values (v_num, v_pasta, v_nome, p_guide_type, v_pag, v.nome, v.id, p_valid_until, v_sess, v_status, v_setor.id,
          case when v_setor.code = 'CENTRAL' then a.nome else v_setor.name || ' (registrada por ' || a.nome || ')' end,
          case when v_setor.code = 'CENTRAL' then a.user_id end, v_ciclo, a.user_id)
  returning * into g;
  perform public._registrar_mov(g, 'create', null, v_setor.id, null, null, a.nome, a.user_id, a, 0, c.metodo, null, p_notas, v_status, g.current_holder_name);
  perform public._pos_movimento(g.id);
  perform public._sync_enfileirar(g.id, array['planilha_criar', 'email_criar']);
  return jsonb_build_object('ok', true, 'guia', public._guia_json(g.id));
end $$;

-- ---------------------------------------------------------------------
-- 4. EXCLUSÃO LÓGICA (apaga o nome; mantém só a trilha de auditoria sem dados pessoais)
-- ---------------------------------------------------------------------
create or replace function public._guides_guarda() returns trigger language plpgsql as $$
begin
  if new.id is distinct from old.id or new.guide_number is distinct from old.guide_number
     or new.folder_code is distinct from old.folder_code or new.guide_type is distinct from old.guide_type
     or new.created_at is distinct from old.created_at or new.created_by is distinct from old.created_by then
    raise exception 'Campos originais da guia (número, código da pasta, tipo, criação) são imutáveis.' using errcode = '42501';
  end if;
  if old.excluida_em is not null then
    raise exception 'Guia excluída não pode mais ser alterada.' using errcode = '42501';
  end if;
  if old.current_status = 'concluida' and coalesce(current_setting('app.excluindo', true), '') <> 'on' then
    raise exception 'Guia concluída não pode mais ser alterada.' using errcode = '42501';
  end if;
  if new.used_sessions < old.used_sessions then
    raise exception 'O número de sessões utilizadas não pode diminuir.' using errcode = '42501';
  end if;
  return new;
end $$;

-- itens dos lotes do Forms: imutáveis, exceto a anonimização feita pela exclusão da guia
create or replace function public._forms_itens_guarda() returns trigger language plpgsql as $$
begin
  if coalesce(current_setting('app.excluindo', true), '') = 'on'
     and new.id = old.id and new.lote_id = old.lote_id and new.posicao = old.posicao and new.guide_id is not distinct from old.guide_id then
    return new;
  end if;
  raise exception 'Registro imutável: % em % não é permitido.', tg_op, tg_table_name using errcode = '42501';
end $$;
drop trigger if exists trg_forms_lote_itens_imutavel on public.forms_lote_itens;
create trigger trg_forms_lote_itens_imutavel before delete on public.forms_lote_itens for each row execute function public._bloquear_alteracao();
drop trigger if exists trg_forms_lote_itens_anonimiza on public.forms_lote_itens;
create trigger trg_forms_lote_itens_anonimiza before update on public.forms_lote_itens for each row execute function public._forms_itens_guarda();

create or replace function public.guia_excluir(p_guide_id bigint, p_pin text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'gestor', 'admin']); c record; g public.guides%rowtype; v_num text;
begin
  select * into c from public._confirmar(a.user_id, p_pin, true);
  if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
  g := public._travar_guia(p_guide_id);
  if g.excluida_em is not null then raise exception 'A guia já foi excluída.'; end if;
  v_num := g.guide_number;
  perform set_config('app.excluindo', 'on', true);
  -- 1) pede a remoção na planilha (só o vínculo; sem nome) e cancela envios pendentes
  update public.sync_fila set status = 'cancelado', atualizado_em = now() where guide_id = g.id and tipo in ('planilha_criar', 'email_criar') and status in ('pendente', 'enviando', 'erro');
  perform public._sync_enfileirar(g.id, array['planilha_excluir']);
  -- 2) apaga o nome onde ele foi copiado (itens de lotes do Forms)
  update public.forms_lote_itens set patient_name = '[excluído #' || id || ']' where guide_id = g.id;
  -- 3) fecha e anonimiza a guia
  update public.guides set patient_name = '[excluído #' || g.id || ']', excluida_em = clock_timestamp(), excluida_por = a.user_id,
         current_status = 'concluida', closed_at = clock_timestamp(), dispatch_to_sector_id = null, dispatched_at = null,
         dispatched_by_name = null, dispatched_by_user_id = null, dispatch_is_return = false, status_antes_transito = null,
         return_to_sector_id = null, missing_since = null, cycle_custody = false, open_session_at = null, last_moved_at = clock_timestamp()
   where id = g.id;
  g.current_status := 'concluida';
  perform public._registrar_mov(g, 'close', g.current_sector_id, g.current_sector_id, null, null, null, null, a, 0, c.metodo, null, 'Guia excluída', 'concluida', a.nome);
  perform public._pos_movimento(g.id);
  perform public._auditar(a.user_id, a.nome, 'GUIA_EXCLUIDA', g.id, jsonb_build_object('guia', v_num));
  return jsonb_build_object('ok', true, 'guia', v_num);
end $$;

-- ---------------------------------------------------------------------
-- 5. GESTÃO DE ACESSOS (só o dono)
-- ---------------------------------------------------------------------
create or replace function public._exigir_dono() returns public.perfis
language plpgsql stable security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(); v_dono text := lower(btrim(public._param('dono_email', '')));
begin
  if v_dono = '' then select lower(email) into v_dono from public.perfis order by created_at, user_id limit 1; end if;
  if lower(coalesce(a.email, '')) <> v_dono then raise exception 'Somente o proprietário do sistema gerencia acessos.' using errcode = '42501'; end if;
  return a;
end $$;

create or replace function public.acessos_autorizado() returns boolean
language plpgsql stable security definer set search_path = public as $$
begin perform public._exigir_dono(); return true; exception when others then return false; end $$;

create or replace function public.acessos_listar() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_dono();
  return coalesce((select jsonb_agg(jsonb_build_object('nome', p.nome, 'email', p.email, 'papel', p.papel, 'setor', s.code,
            'ativo', p.ativo, 'criado_em', p.created_at) order by p.created_at) from public.perfis p left join public.sectors s on s.id = p.sector_id), '[]'::jsonb);
end $$;

create or replace function public.acesso_salvar(p_email text, p_nome text, p_papel text, p_setor text, p_pin text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_dono(); r text;
begin
  if p_papel not in ('central_guias', 'recepcao', 'quimio', 'gestor', 'admin') then raise exception 'Papel inválido.'; end if;
  r := public.admin_cadastrar_perfil(p_email, p_nome, p_papel, p_setor, p_pin);
  return jsonb_build_object('ok', true, 'resultado', r);
end $$;

create or replace function public.acesso_ativar(p_email text, p_ativo boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_dono();
begin
  if lower(btrim(p_email)) = lower(a.email) and not p_ativo then raise exception 'Você não pode desativar o próprio acesso.'; end if;
  return jsonb_build_object('ok', true, 'resultado', public.admin_desativar_perfil(p_email, p_ativo));
end $$;

-- Cadastradas recentemente (aba Cadastro): com convênio e localização
create or replace function public.guias_recentes(p_horas int default 24) returns jsonb
language plpgsql stable set search_path = public as $$
begin
  if public.meu_papel() not in ('central_guias', 'gestor', 'admin') then raise exception 'Acesso negado.' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(to_jsonb(x) order by x.id desc) from (
    select id, guide_number, folder_code, patient_name, guide_type, payer_type, convenio_nome, sector_name, sector_code, current_status, valid_until, total_sessions, created_at
      from public.v_guias_custodia where created_at > now() - make_interval(hours => greatest(1, least(coalesce(p_horas, 24), 720))) limit 300) x), '[]'::jsonb);
end $$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 9 $$;
insert into public.schema_versao (versao, arquivo) values (9, '09_convenios_sync.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 10_remessas.sql >>>>>>>>>>
-- =====================================================================
-- 10 · REMESSAS (fluxo simples): montar a lista de pacientes → escolher o destinatário → Enviar
-- Rode DEPOIS de 09. Idempotente. Custo zero (mesma fila/Edge Function do 09: Apps Script + Brevo gratuito).
--
--  * destinatarios: pessoas que recebem guias (nome + e-mail). Não são usuários do sistema (não têm login).
--  * remessa_enviar: cria UMA guia por paciente (nome + convênio), todas ligadas a uma remessa, e enfileira
--      - 1 e-mail ao destinatário com os nomes e convênios (job email_remessa; sem nomes na fila);
--      - 1 linha por guia na planilha Google (job planilha_criar, agora com Destinatário e Enviado por).
--  * remessas_recentes: histórico para reimprimir as etiquetas (a impressão é feita no navegador).
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. DESTINATÁRIOS
-- ---------------------------------------------------------------------
create table if not exists public.destinatarios (
  id         bigint generated always as identity primary key,
  nome       text not null check (length(btrim(nome)) between 2 and 80),
  nome_norm  text generated always as (public._norm_nome(nome)) stored,
  email      text not null check (length(email) <= 120 and email ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$'),
  ativo      boolean not null default true,
  criado_em  timestamptz not null default now(),
  criado_por uuid references auth.users(id),
  unique (nome_norm)
);
alter table public.destinatarios enable row level security;
revoke all on public.destinatarios from anon, authenticated;

create table if not exists public.remessas (
  id                 bigint generated always as identity primary key,
  destinatario_id    bigint references public.destinatarios(id),
  destinatario_nome  text not null,
  destinatario_email text,
  enviado_por        uuid references auth.users(id),
  enviado_por_nome   text not null,
  enviado_em         timestamptz not null default now(),
  total              int not null check (total > 0)
);
alter table public.remessas enable row level security;
revoke all on public.remessas from anon, authenticated;
create index if not exists ix_remessas_data on public.remessas(enviado_em desc);

alter table public.guides add column if not exists remessa_id bigint references public.remessas(id);
create index if not exists ix_guides_remessa on public.guides(remessa_id);
grant select (remessa_id) on public.guides to authenticated;

-- fila: agora aceita job por remessa (sem guia)
alter table public.sync_fila alter column guide_id drop not null;
alter table public.sync_fila add column if not exists remessa_id bigint references public.remessas(id);
alter table public.sync_fila drop constraint if exists sync_fila_tipo_check;
alter table public.sync_fila add constraint sync_fila_tipo_check check (tipo in ('planilha_criar', 'planilha_excluir', 'email_criar', 'email_remessa'));
create unique index if not exists ux_sync_remessa on public.sync_fila(remessa_id, tipo) where remessa_id is not null;

create or replace function public.destinatarios_listar(p_somente_ativos boolean default false) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  return coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'nome', d.nome, 'email', d.email, 'ativo', d.ativo,
            'remessas', (select count(*) from public.remessas r where r.destinatario_id = d.id)) order by d.nome_norm)
          from public.destinatarios d where (not p_somente_ativos or d.ativo)), '[]'::jsonb);
end $$;

create or replace function public.destinatario_salvar(p_id bigint, p_nome text, p_email text, p_ativo boolean default true) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
        v_nome text := btrim(coalesce(p_nome, '')); v_mail text := lower(btrim(coalesce(p_email, ''))); d public.destinatarios%rowtype;
begin
  if length(v_nome) not between 2 and 80 then raise exception 'Informe o nome do destinatário (2 a 80 caracteres).'; end if;
  if v_mail !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' or length(v_mail) > 120 then raise exception 'Informe um e-mail válido para o destinatário.'; end if;
  if exists (select 1 from public.destinatarios where nome_norm = public._norm_nome(v_nome) and id is distinct from p_id) then
    raise exception 'Já existe um destinatário chamado "%".', v_nome;
  end if;
  if p_id is null then
    insert into public.destinatarios (nome, email, ativo, criado_por) values (v_nome, v_mail, coalesce(p_ativo, true), a.user_id) returning * into d;
  else
    update public.destinatarios set nome = v_nome, email = v_mail, ativo = coalesce(p_ativo, ativo) where id = p_id returning * into d;
    if not found then raise exception 'Destinatário não encontrado.'; end if;
  end if;
  perform public._auditar(a.user_id, a.nome, case when p_id is null then 'DESTINATARIO_CRIADO' else 'DESTINATARIO_EDITADO' end, null,
            jsonb_build_object('destinatario_id', d.id, 'ativo', d.ativo));
  return jsonb_build_object('ok', true, 'destinatario', jsonb_build_object('id', d.id, 'nome', d.nome, 'email', d.email, 'ativo', d.ativo));
end $$;

create or replace function public.destinatario_excluir(p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'gestor', 'admin']); d public.destinatarios%rowtype; n int;
begin
  select * into d from public.destinatarios where id = p_id;
  if not found then raise exception 'Destinatário não encontrado.'; end if;
  select count(*) into n from public.remessas where destinatario_id = p_id;
  if n > 0 then raise exception 'Há % remessa(s) enviada(s) a "%". Desative o destinatário em vez de excluir.', n, d.nome; end if;
  delete from public.destinatarios where id = p_id;
  perform public._auditar(a.user_id, a.nome, 'DESTINATARIO_EXCLUIDO', null, jsonb_build_object('destinatario_id', p_id));
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
-- 2. ENVIAR REMESSA
-- p_itens = [{"nome": "Maria Souza", "convenio_id": 1}, ...]   (de 1 a 60 pacientes, cada um com o seu convênio)
-- ---------------------------------------------------------------------
create or replace function public.remessa_enviar(p_destinatario_id bigint, p_itens jsonb, p_pin text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias']); c record; d public.destinatarios%rowtype; rem public.remessas%rowtype;
        g public.guides%rowtype; it jsonb; v public.convenios%rowtype; v_nome text; v_pasta text; v_num text; v_pag text; v_status text;
        v_setor public.sectors%rowtype; v_saida jsonb := '[]'::jsonb; v_n int; v_validos jsonb := '[]'::jsonb; v_ids bigint[] := '{}';
begin
  if public.meu_setor_codigo() <> 'CENTRAL' then raise exception 'Só a Central de Guias envia guias.'; end if;
  select * into c from public._confirmar(a.user_id, p_pin, false);
  if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
  select * into d from public.destinatarios where id = p_destinatario_id;
  if not found then raise exception 'Escolha o destinatário.'; end if;
  if not d.ativo then raise exception 'O destinatário "%" está desativado.', d.nome; end if;
  if p_itens is null or jsonb_typeof(p_itens) <> 'array' then raise exception 'Informe os pacientes da remessa.'; end if;
  v_n := jsonb_array_length(p_itens);
  if v_n < 1 then raise exception 'Adicione pelo menos um paciente.'; end if;
  if v_n > 60 then raise exception 'Máximo de 60 pacientes por remessa (enviou %).', v_n; end if;

  -- valida tudo ANTES de gravar qualquer coisa
  for it in select * from jsonb_array_elements(p_itens) loop
    v_nome := public._validar_nome_paciente(it ->> 'nome');
    select * into v from public.convenios where id = nullif(it ->> 'convenio_id', '')::bigint;
    if not found then raise exception 'Escolha o convênio de "%".', v_nome; end if;
    if not v.ativo then raise exception 'O convênio "%" (de %) está desativado.', v.nome, v_nome; end if;
    v_validos := v_validos || jsonb_build_object('nome', v_nome, 'convenio_id', v.id);
  end loop;

  select * into v_setor from public.sectors where code = 'CENTRAL' and active;
  v_status := public._status_por_setor('CENTRAL');
  insert into public.remessas (destinatario_id, destinatario_nome, destinatario_email, enviado_por, enviado_por_nome, total)
  values (d.id, d.nome, d.email, a.user_id, a.nome, v_n) returning * into rem;

  for it in select * from jsonb_array_elements(v_validos) loop
    select * into v from public.convenios where id = (it ->> 'convenio_id')::bigint;
    v_pag := case v.nome_norm when 'sus' then 'SUS' when 'particular' then 'particular' else 'convenio' end;
    v_pasta := public._novo_codigo_pasta();
    v_num := 'S-' || v_pasta;
    insert into public.guides (guide_number, folder_code, patient_name, guide_type, payer_type, payer_name, convenio_id, remessa_id, total_sessions,
                               current_status, current_sector_id, current_holder_name, current_holder_user_id, cycle_custody, created_by)
    values (v_num, v_pasta, it ->> 'nome', 'consultation', v_pag, v.nome, v.id, rem.id, 0, v_status, v_setor.id, a.nome, a.user_id, false, a.user_id)
    returning * into g;
    perform public._registrar_mov(g, 'create', null, v_setor.id, null, null, a.nome, a.user_id, a, 0, c.metodo, null, 'Enviada a ' || d.nome, v_status, g.current_holder_name);
    perform public._pos_movimento(g.id);
    v_ids := v_ids || g.id;
    v_saida := v_saida || jsonb_build_object('guide_id', g.id, 'numero', g.guide_number, 'paciente', g.patient_name, 'convenio', v.nome);
  end loop;

  if public._param('sync_ativo', 'true') = 'true' then
    insert into public.sync_fila (guide_id, sync_id, tipo) select x.id, x.sync_id, 'planilha_criar' from public.guides x where x.id = any (v_ids)
      on conflict (guide_id, tipo) do nothing;
    insert into public.sync_fila (remessa_id, sync_id, tipo) values (rem.id, gen_random_uuid(), 'email_remessa');
  end if;
  perform public._auditar(a.user_id, a.nome, 'REMESSA_ENVIADA', null, jsonb_build_object('remessa_id', rem.id, 'destinatario_id', d.id, 'total', v_n));
  return jsonb_build_object('ok', true, 'remessa', jsonb_build_object('id', rem.id, 'destinatario', rem.destinatario_nome, 'enviado_por', rem.enviado_por_nome,
            'enviado_em', rem.enviado_em, 'total', rem.total), 'itens', v_saida);
end $$;

-- Histórico (para reimprimir as etiquetas). Guias excluídas somem da lista (o nome foi apagado).
create or replace function public.remessas_recentes(p_limite int default 15) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  return coalesce((select jsonb_agg(x order by x.id desc) from (
    select r.id, r.destinatario_nome as destinatario, r.enviado_por_nome as enviado_por, r.enviado_em, r.total,
           coalesce((select jsonb_agg(jsonb_build_object('guide_id', g.id, 'numero', g.guide_number, 'paciente', g.patient_name,
                       'convenio', coalesce(cv.nome, g.payer_name, g.payer_type)) order by g.id)
                       from public.guides g left join public.convenios cv on cv.id = g.convenio_id
                      where g.remessa_id = r.id and g.excluida_em is null), '[]'::jsonb) as itens
      from public.remessas r order by r.id desc limit greatest(1, least(coalesce(p_limite, 15), 50))) x), '[]'::jsonb);
end $$;

-- ---------------------------------------------------------------------
-- 3. FILA: status (agora com jobs por remessa) e reserva de envios
-- ---------------------------------------------------------------------
create or replace function public.sync_status(p_limite int default 40) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  return jsonb_build_object(
    'pendentes', (select count(*) from public.sync_fila where status in ('pendente', 'enviando')),
    'com_erro',  (select count(*) from public.sync_fila where status = 'erro'),
    'itens', coalesce((select jsonb_agg(x order by x.id desc) from (
        select f.id, f.tipo, f.status, f.tentativas, f.erro, f.atualizado_em, g.id as guia_id, f.remessa_id, r.destinatario_nome as destinatario,
               case when g.excluida_em is null then g.guide_number else null end as guide_number
          from public.sync_fila f left join public.guides g on g.id = f.guide_id left join public.remessas r on r.id = f.remessa_id
         order by f.id desc limit greatest(1, least(coalesce(p_limite, 40), 200))) x), '[]'::jsonb));
end $$;

-- Reserva jobs para a Edge Function (service_role). E-mails primeiro (são os mais urgentes); a planilha vai em lote.
create or replace function public._sync_reservar(p_limite int default 20) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r record; v_out jsonb := '[]'::jsonb; v_com_nomes boolean := public._param('email_com_nomes', 'true') = 'true';
        s record; v_itens jsonb; v_dest jsonb; rem public.remessas%rowtype; v_mail text; v_ids bigint[]; v_linhas jsonb;
begin
  update public.sync_fila set status = 'pendente' where status = 'enviando' and atualizado_em < now() - interval '3 minutes';

  -- e-mail da remessa: 1 por remessa, ao destinatário
  for r in select f.id, f.remessa_id from public.sync_fila f where f.status = 'pendente' and f.tipo = 'email_remessa'
            order by f.id limit 10 for update skip locked loop
    select * into rem from public.remessas where id = r.remessa_id;
    select coalesce(jsonb_agg(jsonb_build_object('paciente', case when v_com_nomes then g.patient_name else null end,
             'convenio', coalesce(cv.nome, g.payer_name, g.payer_type)) order by g.id), '[]'::jsonb)
      into v_itens from public.guides g left join public.convenios cv on cv.id = g.convenio_id
     where g.remessa_id = r.remessa_id and g.excluida_em is null;
    if jsonb_array_length(v_itens) = 0 then
      update public.sync_fila set status = 'cancelado', atualizado_em = now() where id = r.id; continue;
    end if;
    select coalesce(d.email, rem.destinatario_email) into v_mail from (select 1) z left join public.destinatarios d on d.id = rem.destinatario_id;
    v_out := v_out || jsonb_build_object('ids', jsonb_build_array(r.id), 'tipo', 'email_remessa', 'dados', jsonb_build_object(
        'destinatario', rem.destinatario_nome, 'destinatarios', case when coalesce(v_mail, '') = '' then '[]'::jsonb else jsonb_build_array(v_mail) end,
        'enviado_por', rem.enviado_por_nome, 'itens', v_itens, 'url', nullif(public._param('url_sistema', ''), ''),
        'gerado_em', to_char(now() at time zone public._fuso(), 'DD/MM/YYYY HH24:MI')));
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = r.id;
  end loop;

  -- planilha: inclusões em UMA chamada (lote); exclusões uma a uma
  v_ids := '{}'; v_linhas := '[]'::jsonb;
  for r in select f.id, f.guide_id from public.sync_fila f where f.status = 'pendente' and f.tipo = 'planilha_criar'
            order by f.id limit greatest(1, least(coalesce(p_limite, 20), 50)) for update skip locked loop
    if exists (select 1 from public.guides where id = r.guide_id and excluida_em is not null) then
      update public.sync_fila set status = 'cancelado', atualizado_em = now() where id = r.id; continue;
    end if;
    v_ids := v_ids || r.id;
    v_linhas := v_linhas || (select jsonb_build_object('sync_id', g.sync_id, 'numero', g.guide_number, 'paciente', g.patient_name,
               'convenio', coalesce(cv.nome, g.payer_name, g.payer_type), 'destinatario', coalesce(rm.destinatario_nome, ''),
               'enviado_por', coalesce(rm.enviado_por_nome, g.current_holder_name, ''), 'remessa', coalesce(rm.id::text, ''),
               'criada_em', to_char(g.created_at at time zone public._fuso(), 'DD/MM/YYYY HH24:MI'))
          from public.guides g left join public.convenios cv on cv.id = g.convenio_id left join public.remessas rm on rm.id = g.remessa_id
         where g.id = r.guide_id);
  end loop;
  if array_length(v_ids, 1) > 0 then
    v_out := v_out || jsonb_build_object('ids', to_jsonb(v_ids), 'tipo', 'planilha_lote', 'dados', jsonb_build_object('linhas', v_linhas));
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = any (v_ids);
  end if;
  for r in select f.id, f.sync_id from public.sync_fila f where f.status = 'pendente' and f.tipo = 'planilha_excluir'
            order by f.id limit 20 for update skip locked loop
    v_out := v_out || jsonb_build_object('ids', jsonb_build_array(r.id), 'tipo', 'planilha_excluir', 'dados', jsonb_build_object('sync_id', r.sync_id));
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = r.id;
  end loop;

  -- e-mail antigo (cadastro direto por setor): agrupa por setor da localização atual
  for s in select g.current_sector_id as setor_id, sc.name as setor, array_agg(f.id order by f.id) as ids
             from public.sync_fila f join public.guides g on g.id = f.guide_id join public.sectors sc on sc.id = g.current_sector_id
            where f.status = 'pendente' and f.tipo = 'email_criar' and g.excluida_em is null
            group by g.current_sector_id, sc.name loop
    select coalesce(jsonb_agg(jsonb_build_object('numero', g.guide_number,
             'paciente', case when v_com_nomes then g.patient_name else null end,
             'convenio', coalesce(cv.nome, g.payer_name, g.payer_type),
             'tipo', case g.guide_type when 'treatment' then 'Tratamento' else 'Consulta' end) order by f.id), '[]'::jsonb)
      into v_itens
      from public.sync_fila f join public.guides g on g.id = f.guide_id left join public.convenios cv on cv.id = g.convenio_id
     where f.id = any (s.ids);
    select coalesce(jsonb_agg(distinct p.email), '[]'::jsonb) into v_dest
      from public.perfis p where p.ativo and p.sector_id = s.setor_id and coalesce(p.email, '') <> '';
    v_out := v_out || jsonb_build_object('ids', to_jsonb(s.ids), 'tipo', 'email_criar', 'dados', jsonb_build_object(
        'setor', s.setor, 'destinatarios', v_dest, 'itens', v_itens, 'url', nullif(public._param('url_sistema', ''), ''),
        'gerado_em', to_char(now() at time zone public._fuso(), 'DD/MM/YYYY HH24:MI')));
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = any (s.ids);
  end loop;
  update public.sync_fila f set status = 'cancelado', atualizado_em = now()
    from public.guides g where g.id = f.guide_id and g.excluida_em is not null and f.tipo = 'email_criar' and f.status = 'pendente';
  return v_out;
end $$;

-- a exclusão da guia também cancela o e-mail da remessa quando todas as guias dela foram excluídas (feito na reserva)

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 10 $$;
insert into public.schema_versao (versao, arquivo) values (10, '10_remessas.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 11_enxugar.sql >>>>>>>>>>
-- =====================================================================
-- 11 — ENXUGAR: o sistema passa a ter um único fluxo (remessa de guias).
-- Remove custódia entre setores, alertas, conciliação, painéis, push, Google Forms, importação CSV
-- e o cadastro antigo por setor. Mantém: remessas, destinatários, convênios, exclusão lógica,
-- sincronização (planilha + e-mail), acessos, MFA, auditoria e a cadeia de hash das guias.
-- Idempotente. Os dados de guias, movimentações e auditoria NÃO são tocados.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Rotina agendada (se o pg_cron existir) e visão antiga
-- ---------------------------------------------------------------------
do $$
begin
  if to_regclass('cron.job') is not null then
    perform cron.unschedule(jobid) from cron.job where jobname = 'controle-guias-alertas';
  end if;
exception when others then
  raise notice 'pg_cron: não foi possível remover o agendamento antigo (%)', sqlerrm;
end $$;

drop view if exists public.v_guias_custodia;

-- ---------------------------------------------------------------------
-- 2. Funções legadas (por nome, qualquer assinatura)
-- ---------------------------------------------------------------------
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as assinatura from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.prokind = 'f'
              and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e')
              and p.proname in (
        -- custódia entre setores
        'guia_criar', '_criar_guia', 'guia_despachar', '_despachar', 'guia_receber', 'guia_cancelar_despacho', 'guia_solicitar_retorno',
        '_solicitar_retorno', 'guia_devolver', 'guia_registrar_sessao', 'guia_reportar', '_marcar_extravio', 'guia_localizar', 'guia_fechar',
        'guia_ajustar', 'guia_buscar', 'guias_custodia', 'guia_detalhe', 'guia_assinatura', '_guia_json', '_exigir_detentor', '_destino_permitido',
        '_validar_assinatura',
        -- alertas, conciliação, turnos
        '_alert_guarda', '_alertas_calculados', '_sync_alertas', 'alertas_listar', 'alerta_resolver', '_fila_conciliacao', 'conciliacao_fila',
        'turno_fechar', 'turno_detalhe', 'turnos_listar', '_ultimo_fim_turno', '_notificar_alertas', '_rotina_guias',
        -- painéis
        'painel_resumo', 'painel_gargalos', 'painel_produtividade', 'painel_tempo_custodia', 'painel_custodia_por_pessoa', 'painel_auditoria',
        'painel_usuarios', 'painel_ativar_usuario', 'painel_definir_pin', 'painel_parametros', 'painel_salvar_parametro', 'painel_salvar_sla',
        'painel_mfa_usuarios', 'painel_resetar_mfa', 'relatorio_movimentacoes', '_periodo',
        -- importação, etiquetas antigas, cadastro antigo
        'guia_importar', 'guia_etiquetas', 'guias_recentes', '_data_flex', 'guia_registrar',
        -- push e integração por Forms
        'push_chave_publica', 'push_config_servico', 'push_registrar', 'push_remover', 'push_salvar_chaves', '_enviar_push', 'admin_preparar_push',
        'admin_definir_segredo_integracao', 'integracao_fila', 'integracao_marcar', 'integracao_verificar', '_segredo_ok',
        '_forms_ingerir_lote', '_forms_itens_guarda', '_forms_lote_resumo', 'lotes_listar') loop
    execute format('drop function if exists %s cascade', f.assinatura);
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 3. Tabelas legadas
-- ---------------------------------------------------------------------
drop table if exists public.forms_lote_itens cascade;
drop table if exists public.forms_lotes cascade;
drop table if exists public.guide_alerts cascade;
drop table if exists public.turno_fechamentos cascade;
drop table if exists public.push_inscricoes cascade;
drop table if exists public.push_config cascade;
drop table if exists public.integracao_config cascade;
drop table if exists public.guide_signatures cascade;

-- Movimentações: não há mais assinatura desenhada; mantém a mesma assinatura da função.
create or replace function public._registrar_mov(
  p_g public.guides, p_action text, p_from bigint, p_to bigint,
  p_entregue text, p_entregue_uid uuid, p_recebido text, p_recebido_uid uuid,
  p_ator public.perfis, p_delta int, p_metodo text, p_png text, p_notas text, p_status_depois text, p_holder_depois text,
  p_modo_assin text default 'desenhada')
returns bigint language plpgsql security definer set search_path = public, extensions as $$
declare v_id bigint; v_selo text; v_ref text;
begin
  v_selo := encode(digest(concat_ws('|', p_g.id, p_action, p_ator.user_id, clock_timestamp()::text), 'sha256'), 'hex');
  v_ref := p_metodo || ':' || substr(v_selo, 1, 32);
  insert into public.guide_movements (guide_id, action, from_sector_id, to_sector_id, handed_over_by, handed_over_by_user_id,
         received_by, received_by_user_id, actor_user_id, actor_name, session_delta, confirm_method, signature_ref, notes,
         status_after, holder_after)
  values (p_g.id, p_action, p_from, p_to, p_entregue, p_entregue_uid, p_recebido, p_recebido_uid, p_ator.user_id, p_ator.nome,
          p_delta, p_metodo, v_ref, nullif(btrim(p_notas), ''), p_status_depois, p_holder_depois)
  returning id into v_id;
  perform public._auditar(p_ator.user_id, p_ator.nome, 'GUIA_' || upper(p_action), p_g.id,
            jsonb_build_object('guia', p_g.guide_number, 'de', p_from, 'para', p_to, 'status', p_status_depois, 'mov', v_id));
  return v_id;
end $$;

-- ---------------------------------------------------------------------
-- 4. Fila de sincronização: só planilha + e-mail de remessa
-- ---------------------------------------------------------------------
delete from public.sync_fila where tipo = 'email_criar';
alter table public.sync_fila drop constraint if exists sync_fila_tipo_check;
alter table public.sync_fila add constraint sync_fila_tipo_check check (tipo in ('planilha_criar', 'planilha_excluir', 'email_remessa'));

create or replace function public._sync_reservar(p_limite int default 20) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r record; v_out jsonb := '[]'::jsonb; v_com_nomes boolean := public._param('email_com_nomes', 'true') = 'true';
        v_itens jsonb; rem public.remessas%rowtype; v_mail text; v_ids bigint[]; v_linhas jsonb;
begin
  update public.sync_fila set status = 'pendente' where status = 'enviando' and atualizado_em < now() - interval '3 minutes';

  -- e-mail da remessa: 1 por remessa, ao destinatário
  for r in select f.id, f.remessa_id from public.sync_fila f where f.status = 'pendente' and f.tipo = 'email_remessa'
            order by f.id limit 10 for update skip locked loop
    select * into rem from public.remessas where id = r.remessa_id;
    select coalesce(jsonb_agg(jsonb_build_object('paciente', case when v_com_nomes then g.patient_name else null end,
             'convenio', coalesce(cv.nome, g.payer_name, g.payer_type)) order by g.id), '[]'::jsonb)
      into v_itens from public.guides g left join public.convenios cv on cv.id = g.convenio_id
     where g.remessa_id = r.remessa_id and g.excluida_em is null;
    if jsonb_array_length(v_itens) = 0 then
      update public.sync_fila set status = 'cancelado', atualizado_em = now() where id = r.id; continue;
    end if;
    select coalesce(d.email, rem.destinatario_email) into v_mail from (select 1) z left join public.destinatarios d on d.id = rem.destinatario_id;
    v_out := v_out || jsonb_build_object('ids', jsonb_build_array(r.id), 'tipo', 'email_remessa', 'dados', jsonb_build_object(
        'destinatario', rem.destinatario_nome, 'destinatarios', case when coalesce(v_mail, '') = '' then '[]'::jsonb else jsonb_build_array(v_mail) end,
        'enviado_por', rem.enviado_por_nome, 'itens', v_itens, 'url', nullif(public._param('url_sistema', ''), ''),
        'gerado_em', to_char(now() at time zone public._fuso(), 'DD/MM/YYYY HH24:MI')));
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = r.id;
  end loop;

  -- planilha: inclusões em UMA chamada (lote); exclusões uma a uma
  v_ids := '{}'; v_linhas := '[]'::jsonb;
  for r in select f.id, f.guide_id from public.sync_fila f where f.status = 'pendente' and f.tipo = 'planilha_criar'
            order by f.id limit greatest(1, least(coalesce(p_limite, 20), 50)) for update skip locked loop
    if exists (select 1 from public.guides where id = r.guide_id and excluida_em is not null) then
      update public.sync_fila set status = 'cancelado', atualizado_em = now() where id = r.id; continue;
    end if;
    v_ids := v_ids || r.id;
    v_linhas := v_linhas || (select jsonb_build_object('sync_id', g.sync_id, 'numero', g.guide_number, 'paciente', g.patient_name,
               'convenio', coalesce(cv.nome, g.payer_name, g.payer_type), 'destinatario', coalesce(rm.destinatario_nome, ''),
               'enviado_por', coalesce(rm.enviado_por_nome, g.current_holder_name, ''), 'remessa', coalesce(rm.id::text, ''),
               'criada_em', to_char(g.created_at at time zone public._fuso(), 'DD/MM/YYYY HH24:MI'))
          from public.guides g left join public.convenios cv on cv.id = g.convenio_id left join public.remessas rm on rm.id = g.remessa_id
         where g.id = r.guide_id);
  end loop;
  if array_length(v_ids, 1) > 0 then
    v_out := v_out || jsonb_build_object('ids', to_jsonb(v_ids), 'tipo', 'planilha_lote', 'dados', jsonb_build_object('linhas', v_linhas));
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = any (v_ids);
  end if;
  for r in select f.id, f.sync_id from public.sync_fila f where f.status = 'pendente' and f.tipo = 'planilha_excluir'
            order by f.id limit 20 for update skip locked loop
    v_out := v_out || jsonb_build_object('ids', jsonb_build_array(r.id), 'tipo', 'planilha_excluir', 'dados', jsonb_build_object('sync_id', r.sync_id));
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = r.id;
  end loop;

  return v_out;
end $$;

-- ---------------------------------------------------------------------
-- 5. Exclusão lógica (sem a parte dos lotes do Forms)
-- ---------------------------------------------------------------------
create or replace function public.guia_excluir(p_guide_id bigint, p_pin text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'gestor', 'admin']); c record; g public.guides%rowtype; v_num text;
begin
  select * into c from public._confirmar(a.user_id, p_pin, true);
  if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
  g := public._travar_guia(p_guide_id);
  if g.excluida_em is not null then raise exception 'A guia já foi excluída.'; end if;
  v_num := g.guide_number;
  perform set_config('app.excluindo', 'on', true);
  -- cancela envios pendentes e pede a remoção na planilha (só o vínculo; sem nome)
  update public.sync_fila set status = 'cancelado', atualizado_em = now() where guide_id = g.id and tipo = 'planilha_criar' and status in ('pendente', 'enviando', 'erro');
  perform public._sync_enfileirar(g.id, array['planilha_excluir']);
  update public.guides set patient_name = '[excluído #' || g.id || ']', excluida_em = clock_timestamp(), excluida_por = a.user_id,
         current_status = 'concluida', closed_at = clock_timestamp(), dispatch_to_sector_id = null, dispatched_at = null,
         dispatched_by_name = null, dispatched_by_user_id = null, dispatch_is_return = false, status_antes_transito = null,
         return_to_sector_id = null, missing_since = null, cycle_custody = false, open_session_at = null, last_moved_at = clock_timestamp()
   where id = g.id;
  g.current_status := 'concluida';
  perform public._registrar_mov(g, 'close', g.current_sector_id, g.current_sector_id, null, null, null, null, a, 0, c.metodo, null, 'Guia excluída', 'concluida', a.nome);
  perform public._pos_movimento(g.id);
  perform public._auditar(a.user_id, a.nome, 'GUIA_EXCLUIDA', g.id, jsonb_build_object('guia', v_num));
  return jsonb_build_object('ok', true, 'guia', v_num);
end $$;

-- ---------------------------------------------------------------------
-- 6. Guias enviadas: busca por nome, convênio e destinatário
-- ---------------------------------------------------------------------
create or replace function public.guias_enviadas(p_filtros jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_q text := public._norm_nome(coalesce(p_filtros ->> 'q', '')); v_conv bigint := nullif(p_filtros ->> 'convenio_id', '')::bigint;
        v_dest bigint := nullif(p_filtros ->> 'destinatario_id', '')::bigint; v_total int; v_itens jsonb;
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  select count(*) into v_total from public.guides g left join public.remessas r on r.id = g.remessa_id
   where g.excluida_em is null and (v_q = '' or g.patient_search like '%' || v_q || '%')
     and (v_conv is null or g.convenio_id = v_conv) and (v_dest is null or r.destinatario_id = v_dest);
  select coalesce(jsonb_agg(x order by x.id desc), '[]'::jsonb) into v_itens from (
    select g.id, g.guide_number as numero, g.patient_name as paciente, coalesce(cv.nome, g.payer_name, g.payer_type) as convenio,
           r.destinatario_nome as destinatario, r.enviado_por_nome as enviado_por, coalesce(r.enviado_em, g.created_at) as enviado_em, g.remessa_id
      from public.guides g left join public.remessas r on r.id = g.remessa_id left join public.convenios cv on cv.id = g.convenio_id
     where g.excluida_em is null and (v_q = '' or g.patient_search like '%' || v_q || '%')
       and (v_conv is null or g.convenio_id = v_conv) and (v_dest is null or r.destinatario_id = v_dest)
     order by g.id desc limit 200) x;
  return jsonb_build_object('total', v_total, 'itens', v_itens);
end $$;

-- ---------------------------------------------------------------------
-- 7. Parâmetros, URL do sistema, versão
-- ---------------------------------------------------------------------
delete from public.parametros where chave in ('ciclo_parado_dias', 'saldo_baixo_sessoes', 'suspeita_horas', 'transito_max_horas', 'validade_aviso_dias', 'forms_ativo', 'forms_destinatarios');
update public.parametros set valor = 'https://centraldemarcacao.github.io/controleguias/' where chave = 'url_sistema' and btrim(valor) = '';

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 11 $$;
insert into public.schema_versao (versao, arquivo) values (11, '11_enxugar.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 12_link_planilha.sql >>>>>>>>>>
-- =====================================================================
-- CONTROLE DE GUIAS — migração 12: link da planilha
-- O e-mail da remessa traz o botão "Abrir planilha" e o site mostra o mesmo link em "Guias enviadas".
-- Parâmetro: url_planilha (endereço da planilha Google; altere no SQL Editor se trocar de planilha).
-- Idempotente.
-- =====================================================================

insert into public.parametros (chave, valor, descricao)
values ('url_planilha', 'https://docs.google.com/spreadsheets/d/1hNLm-qJ9GTw7uxKqc3LKznBM2vqHgdxLqDtrpzwgrB0/edit',
        'Endereço da planilha Google (botão no e-mail e link em Guias enviadas)')
on conflict (chave) do nothing;

-- Link para o site (central_guias, gestor, admin). Só aceita endereço https.
create or replace function public.planilha_link() returns text
language plpgsql stable security definer set search_path = public as $$
declare v text;
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  v := btrim(public._param('url_planilha', ''));
  return case when v ~ '^https://[^\s]+$' then v else null end;
end $$;

-- Reserva de jobs (igual à v11) + 'url_planilha' no e-mail da remessa.
create or replace function public._sync_reservar(p_limite int default 20) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r record; v_out jsonb := '[]'::jsonb; v_com_nomes boolean := public._param('email_com_nomes', 'true') = 'true';
        v_itens jsonb; rem public.remessas%rowtype; v_mail text; v_ids bigint[]; v_linhas jsonb;
begin
  update public.sync_fila set status = 'pendente' where status = 'enviando' and atualizado_em < now() - interval '3 minutes';

  -- e-mail da remessa: 1 por remessa, ao destinatário
  for r in select f.id, f.remessa_id from public.sync_fila f where f.status = 'pendente' and f.tipo = 'email_remessa'
            order by f.id limit 10 for update skip locked loop
    select * into rem from public.remessas where id = r.remessa_id;
    select coalesce(jsonb_agg(jsonb_build_object('paciente', case when v_com_nomes then g.patient_name else null end,
             'convenio', coalesce(cv.nome, g.payer_name, g.payer_type)) order by g.id), '[]'::jsonb)
      into v_itens from public.guides g left join public.convenios cv on cv.id = g.convenio_id
     where g.remessa_id = r.remessa_id and g.excluida_em is null;
    if jsonb_array_length(v_itens) = 0 then
      update public.sync_fila set status = 'cancelado', atualizado_em = now() where id = r.id; continue;
    end if;
    select coalesce(d.email, rem.destinatario_email) into v_mail from (select 1) z left join public.destinatarios d on d.id = rem.destinatario_id;
    v_out := v_out || jsonb_build_object('ids', jsonb_build_array(r.id), 'tipo', 'email_remessa', 'dados', jsonb_build_object(
        'destinatario', rem.destinatario_nome, 'destinatarios', case when coalesce(v_mail, '') = '' then '[]'::jsonb else jsonb_build_array(v_mail) end,
        'enviado_por', rem.enviado_por_nome, 'itens', v_itens, 'url', nullif(public._param('url_sistema', ''), ''), 'url_planilha', case when public._param('url_planilha', '') ~ '^https://[^\s]+$' then public._param('url_planilha', '') else null end,
        'gerado_em', to_char(now() at time zone public._fuso(), 'DD/MM/YYYY HH24:MI')));
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = r.id;
  end loop;

  -- planilha: inclusões em UMA chamada (lote); exclusões uma a uma
  v_ids := '{}'; v_linhas := '[]'::jsonb;
  for r in select f.id, f.guide_id from public.sync_fila f where f.status = 'pendente' and f.tipo = 'planilha_criar'
            order by f.id limit greatest(1, least(coalesce(p_limite, 20), 50)) for update skip locked loop
    if exists (select 1 from public.guides where id = r.guide_id and excluida_em is not null) then
      update public.sync_fila set status = 'cancelado', atualizado_em = now() where id = r.id; continue;
    end if;
    v_ids := v_ids || r.id;
    v_linhas := v_linhas || (select jsonb_build_object('sync_id', g.sync_id, 'numero', g.guide_number, 'paciente', g.patient_name,
               'convenio', coalesce(cv.nome, g.payer_name, g.payer_type), 'destinatario', coalesce(rm.destinatario_nome, ''),
               'enviado_por', coalesce(rm.enviado_por_nome, g.current_holder_name, ''), 'remessa', coalesce(rm.id::text, ''),
               'criada_em', to_char(g.created_at at time zone public._fuso(), 'DD/MM/YYYY HH24:MI'))
          from public.guides g left join public.convenios cv on cv.id = g.convenio_id left join public.remessas rm on rm.id = g.remessa_id
         where g.id = r.guide_id);
  end loop;
  if array_length(v_ids, 1) > 0 then
    v_out := v_out || jsonb_build_object('ids', to_jsonb(v_ids), 'tipo', 'planilha_lote', 'dados', jsonb_build_object('linhas', v_linhas));
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = any (v_ids);
  end if;
  for r in select f.id, f.sync_id from public.sync_fila f where f.status = 'pendente' and f.tipo = 'planilha_excluir'
            order by f.id limit 20 for update skip locked loop
    v_out := v_out || jsonb_build_object('ids', jsonb_build_array(r.id), 'tipo', 'planilha_excluir', 'dados', jsonb_build_object('sync_id', r.sync_id));
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = r.id;
  end loop;

  return v_out;
end $$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 12 $$;
insert into public.schema_versao (versao, arquivo) values (12, '12_link_planilha.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 13_pin_convite.sql >>>>>>>>>>
-- =====================================================================
-- CONTROLE DE GUIAS — migração 13: PIN de 4 dígitos e dados do convite
--  • PIN novo = exatamente 4 números; sequências (1234) são aceitas. PINs antigos de 4 a 6 dígitos continuam valendo.
--  • Acesso liberado pelo proprietário obriga a pessoa a trocar o PIN inicial no primeiro acesso.
--  • acesso_convite_info(): dados que a função de e-mail usa no convite (só o proprietário).
-- Idempotente.
-- =====================================================================

create or replace function public.trocar_pin(p_atual text, p_novo text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare v public.perfis%rowtype := public._exigir_perfil(); v_msg text;
begin
  if p_novo is null or p_novo !~ '^\d{4}$' then raise exception 'O novo PIN deve ter exatamente 4 números.'; end if;
  if v.pin_hash is not null then
    v_msg := public._checar_pin(v.user_id, p_atual);
    if v_msg is not null then return jsonb_build_object('ok', false, 'erro', v_msg); end if;
  end if;
  update public.perfis set pin_hash = crypt(p_novo, gen_salt('bf', 10)), deve_trocar_pin = false, pin_falhas = 0, pin_bloqueado_ate = null
   where user_id = v.user_id;
  perform public._auditar(v.user_id, v.nome, 'PIN_ALTERADO', null, '{}'::jsonb);
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_cadastrar_perfil(p_email text, p_nome text, p_papel text, p_setor text, p_pin text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare v_uid uuid; v_setor bigint;
begin
  select id into v_uid from auth.users where lower(email) = lower(btrim(p_email));
  if v_uid is null then raise exception 'Usuário % não existe em Authentication → Users.', p_email; end if;
  if p_pin is null or p_pin !~ '^\d{4}$' then raise exception 'O PIN deve ter exatamente 4 números.'; end if;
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

create or replace function public.acesso_salvar(p_email text, p_nome text, p_papel text, p_setor text, p_pin text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_dono(); r text;
begin
  if p_papel not in ('central_guias', 'recepcao', 'quimio', 'gestor', 'admin') then raise exception 'Papel inválido.'; end if;
  r := public.admin_cadastrar_perfil(p_email, p_nome, p_papel, p_setor, p_pin);
  update public.perfis set deve_trocar_pin = true where lower(email) = lower(btrim(p_email));
  return jsonb_build_object('ok', true, 'resultado', r);
end $$;

-- Dados para o e-mail de convite (usado pela função guia-sync, com o login do proprietário).
create or replace function public.acesso_convite_info() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_dono();
begin
  return jsonb_build_object('convidado_por', a.nome,
    'url_sistema', case when public._param('url_sistema', '') ~ '^https://[^\s]+$' then public._param('url_sistema', '') else null end);
end $$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 13 $$;
insert into public.schema_versao (versao, arquivo) values (13, '13_pin_convite.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 14_perfis_tipo.sql >>>>>>>>>>
-- =====================================================================
-- 14 — Perfis de acesso simplificados, nome "Controle de Guias" e tipo da guia (Consulta ou Quimioterapia)
-- Idempotente. Perfis: central_guias ("Controle de Guias": envia e gerencia), gestor (consulta), admin (consulta + cadastros).
-- =====================================================================

-- 1. Nome do setor
update public.sectors set name = 'Controle de Guias' where code = 'CENTRAL' and name <> 'Controle de Guias';

-- 2. Tipo da guia: o campo guide_type já existe ('consultation' | 'treatment'); aqui só o tradutor e a escolha por item.
create or replace function public._tipo_guia(p text) returns text
language plpgsql immutable set search_path = public as $$
declare t text := lower(btrim(coalesce(p, '')));
begin
  if t in ('', 'consulta', 'consultation') then return 'consultation'; end if;
  if t in ('quimioterapia', 'quimio', 'treatment') then return 'treatment'; end if;
  raise exception 'Tipo de guia inválido (use Consulta ou Quimioterapia).';
end $$;

-- Guia de quimioterapia não precisa mais de nº de sessões (controle de sessões foi removido na v11).
alter table public.guides drop constraint if exists guides_check2;

-- 3. Ajusta as funções existentes trocando só os trechos necessários (falha em voz alta se o trecho não for encontrado).
do $mig$
declare x jsonb; def text; r record;
  v_tipo_txt text := $t$case g.guide_type when 'treatment' then 'Quimioterapia' else 'Consulta' end$t$;
begin
  for x in select * from jsonb_array_elements(jsonb_build_array(
    -- remessa: cada paciente leva seu tipo
    jsonb_build_object('f', 'public.remessa_enviar(bigint,jsonb,text)',
      'a', $a$v_validos := v_validos || jsonb_build_object('nome', v_nome, 'convenio_id', v.id);$a$,
      'n', $a$v_validos := v_validos || jsonb_build_object('nome', v_nome, 'convenio_id', v.id, 'tipo', public._tipo_guia(it ->> 'tipo'));$a$),
    jsonb_build_object('f', 'public.remessa_enviar(bigint,jsonb,text)',
      'a', $a$values (v_num, v_pasta, it ->> 'nome', 'consultation',$a$,
      'n', $a$values (v_num, v_pasta, it ->> 'nome', it ->> 'tipo',$a$),
    jsonb_build_object('f', 'public.remessa_enviar(bigint,jsonb,text)',
      'a', $a$'paciente', g.patient_name, 'convenio', v.nome);$a$,
      'n', $a$'paciente', g.patient_name, 'convenio', v.nome, 'tipo', case g.guide_type when 'treatment' then 'Quimioterapia' else 'Consulta' end);$a$),
    -- leituras que passam a trazer o tipo
    jsonb_build_object('f', 'public.remessas_recentes(integer)',
      'a', $a$'convenio', coalesce(cv.nome, g.payer_name, g.payer_type)) order by g.id)$a$,
      'n', $a$'convenio', coalesce(cv.nome, g.payer_name, g.payer_type), 'tipo', case g.guide_type when 'treatment' then 'Quimioterapia' else 'Consulta' end) order by g.id)$a$),
    jsonb_build_object('f', 'public.guias_enviadas(jsonb)',
      'a', $a$g.patient_name as paciente,$a$,
      'n', $a$g.patient_name as paciente, case g.guide_type when 'treatment' then 'Quimioterapia' else 'Consulta' end as tipo,$a$),
    -- fila: e-mail e planilha levam o tipo
    jsonb_build_object('f', 'public._sync_reservar(integer)',
      'a', $a$'paciente', case when v_com_nomes then g.patient_name else null end,$a$,
      'n', $a$'paciente', case when v_com_nomes then g.patient_name else null end, 'tipo', case g.guide_type when 'treatment' then 'Quimioterapia' else 'Consulta' end,$a$),
    jsonb_build_object('f', 'public._sync_reservar(integer)',
      'a', $a$'criada_em', to_char($a$,
      'n', $a$'tipo', case g.guide_type when 'treatment' then 'Quimioterapia' else 'Consulta' end, 'criada_em', to_char($a$),
    -- permissões: só quem envia (Controle de Guias) ou o administrador mexe em cadastros e na sincronização; gestor só consulta
    jsonb_build_object('f', 'public.convenio_salvar(bigint,text,boolean)', 'a', $a$array['central_guias', 'gestor', 'admin']$a$, 'n', $a$array['central_guias', 'admin']$a$),
    jsonb_build_object('f', 'public.convenio_excluir(bigint)',            'a', $a$array['central_guias', 'gestor', 'admin']$a$, 'n', $a$array['central_guias', 'admin']$a$),
    jsonb_build_object('f', 'public.sync_autorizado()',                   'a', $a$array['central_guias', 'gestor', 'admin']$a$, 'n', $a$array['central_guias', 'admin']$a$),
    jsonb_build_object('f', 'public.sync_status(integer)',                'a', $a$array['central_guias', 'gestor', 'admin']$a$, 'n', $a$array['central_guias', 'admin']$a$),
    jsonb_build_object('f', 'public.sync_reprocessar(bigint)',            'a', $a$array['central_guias', 'gestor', 'admin']$a$, 'n', $a$array['central_guias', 'admin']$a$),
    jsonb_build_object('f', 'public.destinatario_salvar(bigint,text,text,boolean)', 'a', $a$array['central_guias', 'gestor', 'admin']$a$, 'n', $a$array['central_guias', 'admin']$a$),
    jsonb_build_object('f', 'public.destinatario_excluir(bigint)',        'a', $a$array['central_guias', 'gestor', 'admin']$a$, 'n', $a$array['central_guias', 'admin']$a$),
    jsonb_build_object('f', 'public.guia_excluir(bigint,text)',           'a', $a$array['central_guias', 'gestor', 'admin']$a$, 'n', $a$array['central_guias']$a$)
  )) loop
    def := pg_get_functiondef((x ->> 'f')::regprocedure);
    if position((x ->> 'n') in def) > 0 then continue; end if;              -- já aplicado
    if position((x ->> 'a') in def) = 0 then raise exception 'Trecho não encontrado em %: %', x ->> 'f', x ->> 'a'; end if;
    execute replace(def, x ->> 'a', x ->> 'n');
  end loop;
end $mig$;

-- 4. Acessos: só 3 perfis; o setor é automático (Controle de Guias → CENTRAL; gestor/administrador → nenhum).
create or replace function public.acesso_salvar(p_email text, p_nome text, p_papel text, p_setor text, p_pin text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_dono(); r text;
begin
  if p_papel not in ('central_guias', 'gestor', 'admin') then raise exception 'Perfil inválido. Escolha Controle de Guias, Gestor ou Administrador.'; end if;
  r := public.admin_cadastrar_perfil(p_email, p_nome, p_papel, case when p_papel = 'central_guias' then 'CENTRAL' else null end, p_pin);
  update public.perfis set deve_trocar_pin = true where lower(email) = lower(btrim(p_email));
  return jsonb_build_object('ok', true, 'resultado', r);
end $$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 14 $$;
insert into public.schema_versao (versao, arquivo) values (14, '14_perfis_tipo.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 15_nomes_titulo.sql >>>>>>>>>>
-- =====================================================================
-- 15 — Nomes de pessoas em Title Case pt-BR (paciente, destinatário e nome do acesso), também no banco.
-- "rauan  COSTA" -> "Rauan Costa"; da/de/do/das/dos/e ficam em minúsculas (menos na 1ª palavra).
-- Não toca em e-mails, senhas, PIN, convênios (SUS, Unimed...) nem textos livres.
-- =====================================================================
create or replace function public._titulo_ptbr(p text) returns text
language plpgsql immutable set search_path = public as $$
declare v text := lower(btrim(regexp_replace(coalesce(p, ''), '\s+', ' ', 'g'))); w text; r text := ''; i int := 0; part text; c text;
begin
  if v = '' then return ''; end if;
  foreach w in array string_to_array(v, ' ') loop
    i := i + 1;
    if i > 1 and w in ('da', 'de', 'do', 'das', 'dos', 'e') then
      c := w;
    else
      c := '';                                          -- maiúscula no início da palavra e depois de hífen (Ana-Maria)
      foreach part in array string_to_array(w, '-') loop
        c := c || case when c = '' then '' else '-' end || upper(left(part, 1)) || substr(part, 2);
      end loop;
    end if;
    r := r || case when r = '' then '' else ' ' end || c;
  end loop;
  return r;
end $$;

do $mig$
declare x jsonb; def text;
begin
  for x in select * from jsonb_array_elements(jsonb_build_array(
    jsonb_build_object('f', 'public._validar_nome_paciente(text)', 'a', $a$  return v;$a$, 'n', $a$  return public._titulo_ptbr(v);$a$),
    jsonb_build_object('f', 'public.destinatario_salvar(bigint,text,text,boolean)', 'a', $a$v_nome text := btrim(coalesce(p_nome, ''))$a$, 'n', $a$v_nome text := public._titulo_ptbr(p_nome)$a$),
    jsonb_build_object('f', 'public.admin_cadastrar_perfil(text,text,text,text,text)', 'a', $a$btrim(p_nome)$a$, 'n', $a$public._titulo_ptbr(p_nome)$a$)
  )) loop
    def := pg_get_functiondef((x ->> 'f')::regprocedure);
    if position((x ->> 'n') in def) > 0 then continue; end if;
    if position((x ->> 'a') in def) = 0 then raise exception 'Trecho não encontrado em %: %', x ->> 'f', x ->> 'a'; end if;
    execute replace(def, x ->> 'a', x ->> 'n');
  end loop;
end $mig$;

-- Cadastros já existentes (destinatários e acessos; as guias ficam como foram gravadas, por causa da cadeia de hash).
update public.destinatarios set nome = public._titulo_ptbr(nome) where nome <> public._titulo_ptbr(nome);
update public.perfis set nome = public._titulo_ptbr(nome) where nome <> public._titulo_ptbr(nome);

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 15 $$;
insert into public.schema_versao (versao, arquivo) values (15, '15_nomes_titulo.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 16_email_opcional.sql >>>>>>>>>>
-- =====================================================================
-- 16 — E-mail do destinatário passa a ser OPCIONAL.
-- Sem e-mail: a remessa é registrada normalmente e a planilha é atualizada; só o e-mail ao destinatário deixa de ser enviado
-- (o job de e-mail é cancelado, sem acusar erro na Sincronização).
-- =====================================================================
alter table public.destinatarios alter column email drop not null;
do $mig$
declare c record;
begin
  for c in select conname from pg_constraint where conrelid = 'public.destinatarios'::regclass and contype = 'c' and pg_get_constraintdef(oid) ilike '%email%' loop
    execute format('alter table public.destinatarios drop constraint %I', c.conname);
  end loop;
  alter table public.destinatarios add constraint destinatarios_email_check
    check (email is null or (length(email) <= 120 and email ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$'));
end $mig$;

do $mig$
declare x jsonb; def text;
begin
  for x in select * from jsonb_array_elements(jsonb_build_array(
    jsonb_build_object('f', 'public.destinatario_salvar(bigint,text,text,boolean)',
      'a', $a$if v_mail !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' or length(v_mail) > 120 then raise exception 'Informe um e-mail válido para o destinatário.'; end if;$a$,
      'n', $a$if v_mail <> '' and (v_mail !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' or length(v_mail) > 120) then raise exception 'Informe um e-mail válido ou deixe o campo em branco.'; end if;$a$),
    jsonb_build_object('f', 'public.destinatario_salvar(bigint,text,text,boolean)', 'a', $a$values (v_nome, v_mail,$a$, 'n', $a$values (v_nome, nullif(v_mail, ''),$a$),
    jsonb_build_object('f', 'public.destinatario_salvar(bigint,text,text,boolean)', 'a', $a$email = v_mail,$a$, 'n', $a$email = nullif(v_mail, ''),$a$),
    jsonb_build_object('f', 'public._sync_reservar(integer)',
      'a', $a$select coalesce(d.email, rem.destinatario_email) into v_mail from (select 1) z left join public.destinatarios d on d.id = rem.destinatario_id;$a$,
      'n', $a$select coalesce(d.email, rem.destinatario_email) into v_mail from (select 1) z left join public.destinatarios d on d.id = rem.destinatario_id;
    if coalesce(v_mail, '') = '' then   -- destinatário sem e-mail: nada a enviar (não é erro)
      update public.sync_fila set status = 'cancelado', atualizado_em = now() where id = r.id; continue;
    end if;$a$)
  )) loop
    def := pg_get_functiondef((x ->> 'f')::regprocedure);
    if position((x ->> 'n') in def) > 0 then continue; end if;
    if position((x ->> 'a') in def) = 0 then raise exception 'Trecho não encontrado em %: %', x ->> 'f', x ->> 'a'; end if;
    execute replace(def, x ->> 'a', x ->> 'n');
  end loop;
end $mig$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 16 $$;
insert into public.schema_versao (versao, arquivo) values (16, '16_email_opcional.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 17_etiqueta_medico.sql >>>>>>>>>>
-- =====================================================================
-- 17 — Guia com médico(a) e data do atendimento (ambos opcionais), usados na etiqueta.
-- =====================================================================
alter table public.guides add column if not exists medico text;
alter table public.guides add column if not exists data_atendimento date;
do $mig$ begin
  if not exists (select 1 from pg_constraint where conname = 'guides_medico_tam') then
    alter table public.guides add constraint guides_medico_tam check (medico is null or length(medico) between 2 and 80);
  end if;
end $mig$;

do $mig$
declare x jsonb; def text;
begin
  for x in select * from jsonb_array_elements(jsonb_build_array(
    jsonb_build_object('f', 'public.remessa_enviar(bigint,jsonb,text)',
      'a', $a$'tipo', public._tipo_guia(it ->> 'tipo'));$a$,
      'n', $a$'tipo', public._tipo_guia(it ->> 'tipo'),
        'medico', nullif(public._titulo_ptbr(left(btrim(coalesce(it ->> 'medico', '')), 80)), ''),
        'data_atendimento', case when coalesce(it ->> 'data_atendimento', '') ~ '^\d{4}-\d{2}-\d{2}$' then it ->> 'data_atendimento' else null end);$a$),
    jsonb_build_object('f', 'public.remessa_enviar(bigint,jsonb,text)',
      'a', $a$remessa_id, total_sessions,$a$, 'n', $a$remessa_id, medico, data_atendimento, total_sessions,$a$),
    jsonb_build_object('f', 'public.remessa_enviar(bigint,jsonb,text)',
      'a', $a$v.id, rem.id, 0,$a$, 'n', $a$v.id, rem.id, nullif(it ->> 'medico', ''), nullif(it ->> 'data_atendimento', '')::date, 0,$a$),
    jsonb_build_object('f', 'public.remessa_enviar(bigint,jsonb,text)',
      'a', $a$'convenio', v.nome, 'tipo', case g.guide_type when 'treatment' then 'Quimioterapia' else 'Consulta' end);$a$,
      'n', $a$'convenio', v.nome, 'tipo', case g.guide_type when 'treatment' then 'Quimioterapia' else 'Consulta' end, 'medico', g.medico, 'data_atendimento', g.data_atendimento);$a$),
    jsonb_build_object('f', 'public.remessas_recentes(integer)',
      'a', $a$'tipo', case g.guide_type when 'treatment' then 'Quimioterapia' else 'Consulta' end) order by g.id)$a$,
      'n', $a$'tipo', case g.guide_type when 'treatment' then 'Quimioterapia' else 'Consulta' end, 'medico', g.medico, 'data_atendimento', g.data_atendimento) order by g.id)$a$)
  )) loop
    def := pg_get_functiondef((x ->> 'f')::regprocedure);
    if position((x ->> 'n') in def) > 0 then continue; end if;
    if position((x ->> 'a') in def) = 0 then raise exception 'Trecho não encontrado em %: %', x ->> 'f', x ->> 'a'; end if;
    execute replace(def, x ->> 'a', x ->> 'n');
  end loop;
end $mig$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 17 $$;
insert into public.schema_versao (versao, arquivo) values (17, '17_etiqueta_medico.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 18_situacao_medicos.sql >>>>>>>>>>
-- =====================================================================
-- 18 — Situação da guia (enviada → entregue → recebida), cadastro de médicos e filtros novos em "Guias enviadas".
-- =====================================================================
alter table public.guides add column if not exists situacao text not null default 'enviada';
alter table public.guides add column if not exists situacao_em timestamptz;
alter table public.guides add column if not exists situacao_por text;
do $mig$ begin
  if not exists (select 1 from pg_constraint where conname = 'guides_situacao_check') then
    alter table public.guides add constraint guides_situacao_check check (situacao in ('enviada', 'entregue', 'recebida'));
  end if;
end $mig$;

create table if not exists public.medicos (
  id        bigint generated always as identity primary key,
  nome      text not null check (length(btrim(nome)) between 2 and 80),
  nome_norm text generated always as (public._norm_nome(nome)) stored,
  ativo     boolean not null default true,
  criado_em timestamptz not null default now(),
  unique (nome_norm)
);
alter table public.medicos enable row level security;
revoke all on public.medicos from anon, authenticated;

-- médicos já usados em guias entram no cadastro
insert into public.medicos (nome)
select distinct on (public._norm_nome(medico)) medico from public.guides where medico is not null and btrim(medico) <> ''
order by public._norm_nome(medico), id on conflict do nothing;

create or replace function public._medico_registrar(p_nome text) returns void language plpgsql security definer set search_path = public as $$
begin
  if p_nome is null or length(btrim(p_nome)) < 2 then return; end if;
  insert into public.medicos (nome) values (btrim(p_nome)) on conflict (nome_norm) do nothing;
end $$;

create or replace function public.medicos_listar(p_somente_ativos boolean default false) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  return coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'nome', m.nome, 'ativo', m.ativo,
            'guias', (select count(*) from public.guides g where g.excluida_em is null and public._norm_nome(g.medico) = m.nome_norm)) order by m.nome_norm)
          from public.medicos m where (not p_somente_ativos or m.ativo)), '[]'::jsonb);
end $$;

create or replace function public.medico_salvar(p_id bigint, p_nome text, p_ativo boolean default true) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'admin']);
        v_nome text := public._titulo_ptbr(btrim(coalesce(p_nome, ''))); m public.medicos%rowtype;
begin
  if length(v_nome) not between 2 and 80 then raise exception 'Informe o nome do médico (2 a 80 caracteres).'; end if;
  if exists (select 1 from public.medicos where nome_norm = public._norm_nome(v_nome) and id is distinct from p_id) then
    raise exception 'Já existe um médico chamado "%".', v_nome;
  end if;
  if p_id is null then
    insert into public.medicos (nome, ativo) values (v_nome, coalesce(p_ativo, true)) returning * into m;
  else
    update public.medicos set nome = v_nome, ativo = coalesce(p_ativo, ativo) where id = p_id returning * into m;
    if not found then raise exception 'Médico não encontrado.'; end if;
  end if;
  perform public._auditar(a.user_id, a.nome, case when p_id is null then 'MEDICO_CRIADO' else 'MEDICO_EDITADO' end, null, jsonb_build_object('medico_id', m.id, 'ativo', m.ativo));
  return jsonb_build_object('ok', true, 'medico', jsonb_build_object('id', m.id, 'nome', m.nome, 'ativo', m.ativo));
end $$;

create or replace function public.medico_excluir(p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'admin']);
begin
  delete from public.medicos where id = p_id;
  if not found then raise exception 'Médico não encontrado.'; end if;
  perform public._auditar(a.user_id, a.nome, 'MEDICO_EXCLUIDO', null, jsonb_build_object('medico_id', p_id));
  return jsonb_build_object('ok', true);
end $$;

-- marca guias como entregues/recebidas (ou volta para "enviada"); só o Controle de Guias
create or replace function public.guia_situacao(p_guide_ids bigint[], p_situacao text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias']); n int;
begin
  if p_situacao is null or p_situacao not in ('enviada', 'entregue', 'recebida') then raise exception 'Situação inválida.'; end if;
  if p_guide_ids is null or coalesce(array_length(p_guide_ids, 1), 0) = 0 then raise exception 'Escolha pelo menos uma guia.'; end if;
  if array_length(p_guide_ids, 1) > 200 then raise exception 'Máximo de 200 guias por vez.'; end if;
  update public.guides set situacao = p_situacao, situacao_em = case when p_situacao = 'enviada' then null else now() end,
         situacao_por = case when p_situacao = 'enviada' then null else a.nome end
   where id = any (p_guide_ids) and excluida_em is null and situacao is distinct from p_situacao;
  get diagnostics n = row_count;
  perform public._auditar(a.user_id, a.nome, 'GUIA_SITUACAO', null, jsonb_build_object('situacao', p_situacao, 'guias', n));
  return jsonb_build_object('ok', true, 'atualizadas', n);
end $$;

-- Guias enviadas: filtros por médico, situação e data do atendimento; devolve também os dados para repetir a guia
create or replace function public.guias_enviadas(p_filtros jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_q text := public._norm_nome(coalesce(p_filtros ->> 'q', '')); v_conv bigint := nullif(p_filtros ->> 'convenio_id', '')::bigint;
        v_dest bigint := nullif(p_filtros ->> 'destinatario_id', '')::bigint; v_med text := public._norm_nome(coalesce(p_filtros ->> 'medico', ''));
        v_sit text := nullif(p_filtros ->> 'situacao', '');
        v_de date := case when coalesce(p_filtros ->> 'atend_de', '') ~ '^\d{4}-\d{2}-\d{2}$' then (p_filtros ->> 'atend_de')::date end;
        v_ate date := case when coalesce(p_filtros ->> 'atend_ate', '') ~ '^\d{4}-\d{2}-\d{2}$' then (p_filtros ->> 'atend_ate')::date end;
        v_total int; v_itens jsonb; v_resumo jsonb;
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  with base as (
    select g.id, g.guide_number, g.patient_name, g.convenio_id, coalesce(cv.nome, g.payer_name, g.payer_type) as convenio, g.guide_type, g.medico,
           g.data_atendimento, g.situacao, g.situacao_em, g.situacao_por, r.destinatario_nome, r.enviado_por_nome, coalesce(r.enviado_em, g.created_at) as enviado_em, g.remessa_id
      from public.guides g left join public.remessas r on r.id = g.remessa_id left join public.convenios cv on cv.id = g.convenio_id
     where g.excluida_em is null and (v_q = '' or g.patient_search like '%' || v_q || '%')
       and (v_conv is null or g.convenio_id = v_conv) and (v_dest is null or r.destinatario_id = v_dest)
       and (v_med = '' or public._norm_nome(g.medico) like '%' || v_med || '%')
       and (v_de is null or g.data_atendimento >= v_de) and (v_ate is null or g.data_atendimento <= v_ate)),
  sel as (select * from base where v_sit is null or situacao = v_sit),
  lim as (select * from sel order by id desc limit 200)
  select (select count(*) from sel),
         (select coalesce(jsonb_agg(jsonb_build_object('id', l.id, 'numero', l.guide_number, 'paciente', l.patient_name, 'convenio_id', l.convenio_id, 'convenio', l.convenio,
            'tipo', case l.guide_type when 'treatment' then 'Quimioterapia' else 'Consulta' end, 'medico', l.medico, 'data_atendimento', l.data_atendimento,
            'situacao', l.situacao, 'situacao_em', l.situacao_em, 'situacao_por', l.situacao_por,
            'destinatario', l.destinatario_nome, 'enviado_por', l.enviado_por_nome, 'enviado_em', l.enviado_em, 'remessa_id', l.remessa_id) order by l.id desc), '[]'::jsonb) from lim l),
         jsonb_build_object('enviada', (select count(*) from base where situacao = 'enviada'), 'entregue', (select count(*) from base where situacao = 'entregue'),
                            'recebida', (select count(*) from base where situacao = 'recebida'))
    into v_total, v_itens, v_resumo;
  return jsonb_build_object('total', v_total, 'itens', v_itens, 'resumo', v_resumo);
end $$;

-- remessa: médicos digitados entram no cadastro; remessas_recentes devolve a situação de cada guia
do $mig$
declare x jsonb; def text;
begin
  for x in select * from jsonb_array_elements(jsonb_build_array(
    jsonb_build_object('f', 'public.remessa_enviar(bigint,jsonb,text)',
      'a', $a$perform public._pos_movimento(g.id);$a$,
      'n', $a$perform public._pos_movimento(g.id);
    perform public._medico_registrar(g.medico);$a$),
    jsonb_build_object('f', 'public.remessas_recentes(integer)',
      'a', $a$'medico', g.medico, 'data_atendimento', g.data_atendimento)$a$,
      'n', $a$'medico', g.medico, 'data_atendimento', g.data_atendimento, 'situacao', g.situacao)$a$)
  )) loop
    def := pg_get_functiondef((x ->> 'f')::regprocedure);
    if position((x ->> 'n') in def) > 0 then continue; end if;
    if position((x ->> 'a') in def) = 0 then raise exception 'Trecho não encontrado em %: %', x ->> 'f', x ->> 'a'; end if;
    execute replace(def, x ->> 'a', x ->> 'n');
  end loop;
end $mig$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 18 $$;
insert into public.schema_versao (versao, arquivo) values (18, '18_situacao_medicos.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 19_proprietario.sql >>>>>>>>>>
-- =====================================================================
-- 19 — Proprietário adicional: outra pessoa com o mesmo acesso do dono (inclui gerenciar acessos).
-- Só o proprietário ORIGINAL concede ou retira; o original não pode ser desativado nem alterado por outro.
-- =====================================================================
alter table public.perfis add column if not exists proprietario boolean not null default false;

create or replace function public._dono_email() returns text
language plpgsql stable security definer set search_path = public as $$
declare v text := lower(btrim(public._param('dono_email', '')));
begin
  if v = '' then select lower(email) into v from public.perfis order by created_at, user_id limit 1; end if;
  return coalesce(v, '');
end $$;

create or replace function public._exigir_dono() returns public.perfis
language plpgsql stable security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil();
begin
  if lower(coalesce(a.email, '')) <> public._dono_email() and not (a.proprietario and a.papel = 'central_guias') then
    raise exception 'Somente o proprietário do sistema gerencia acessos.' using errcode = '42501';
  end if;
  return a;
end $$;

create or replace function public._exigir_dono_original() returns public.perfis
language plpgsql stable security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil();
begin
  if lower(coalesce(a.email, '')) <> public._dono_email() then
    raise exception 'Somente o proprietário original do sistema pode conceder ou retirar o acesso de proprietário.' using errcode = '42501';
  end if;
  return a;
end $$;

create or replace function public.acessos_listar() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_dono();
  return coalesce((select jsonb_agg(jsonb_build_object('nome', p.nome, 'email', p.email, 'papel', p.papel, 'setor', s.code,
            'ativo', p.ativo, 'criado_em', p.created_at, 'proprietario', (p.proprietario and p.papel = 'central_guias'),
            'dono_original', lower(coalesce(p.email, '')) = public._dono_email()) order by p.created_at)
          from public.perfis p left join public.sectors s on s.id = p.sector_id), '[]'::jsonb);
end $$;

create or replace function public.acesso_ativar(p_email text, p_ativo boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_dono();
begin
  if lower(btrim(p_email)) = lower(a.email) and not p_ativo then raise exception 'Você não pode desativar o próprio acesso.'; end if;
  if lower(btrim(p_email)) = public._dono_email() and not p_ativo then raise exception 'O proprietário original não pode ser desativado.'; end if;
  return jsonb_build_object('ok', true, 'resultado', public.admin_desativar_perfil(p_email, p_ativo));
end $$;

-- concede/retira o acesso de proprietário (a pessoa precisa já ter perfil ativo "Controle de Guias")
create or replace function public.acesso_proprietario(p_email text, p_sim boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_dono_original(); v_mail text := lower(btrim(coalesce(p_email, ''))); p public.perfis%rowtype;
begin
  if v_mail = public._dono_email() then raise exception 'O proprietário original já tem acesso total.'; end if;
  select * into p from public.perfis where lower(email) = v_mail;
  if not found then raise exception 'Essa pessoa ainda não tem perfil. Libere o acesso primeiro.'; end if;
  if coalesce(p_sim, false) and (p.papel <> 'central_guias' or not p.ativo) then raise exception 'Só um acesso ativo com perfil Controle de Guias pode ser proprietário.'; end if;
  update public.perfis set proprietario = coalesce(p_sim, false) where user_id = p.user_id;
  perform public._auditar(a.user_id, a.nome, case when coalesce(p_sim, false) then 'PROPRIETARIO_CONCEDIDO' else 'PROPRIETARIO_RETIRADO' end, null, jsonb_build_object('email', v_mail));
  return jsonb_build_object('ok', true);
end $$;

do $mig$
declare x jsonb; def text;
begin
  for x in select * from jsonb_array_elements(jsonb_build_array(
    jsonb_build_object('f', 'public.acesso_salvar(text,text,text,text,text)',
      'a', $a$r := public.admin_cadastrar_perfil($a$,
      'n', $a$if lower(btrim(p_email)) = public._dono_email() and lower(coalesce(a.email, '')) <> public._dono_email() then raise exception 'O proprietário original não pode ser alterado.'; end if;
  r := public.admin_cadastrar_perfil($a$),
    jsonb_build_object('f', 'public.acesso_salvar(text,text,text,text,text)',
      'a', $a$update public.perfis set deve_trocar_pin = true where lower(email) = lower(btrim(p_email));$a$,
      'n', $a$update public.perfis set deve_trocar_pin = true where lower(email) = lower(btrim(p_email));
  if p_papel <> 'central_guias' then update public.perfis set proprietario = false where lower(email) = lower(btrim(p_email)); end if;$a$)
  )) loop
    def := pg_get_functiondef((x ->> 'f')::regprocedure);
    if position((x ->> 'n') in def) > 0 then continue; end if;
    if position((x ->> 'a') in def) = 0 then raise exception 'Trecho não encontrado em %: %', x ->> 'f', x ->> 'a'; end if;
    execute replace(def, x ->> 'a', x ->> 'n');
  end loop;
end $mig$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 19 $$;
insert into public.schema_versao (versao, arquivo) values (19, '19_proprietario.sql') on conflict (versao) do nothing;
select public._travar_permissoes();

-- >>>>>>>>>> 20_protecao_dados.sql >>>>>>>>>>
-- =====================================================================
-- 20 — Proteção dos dados: registro de backups/restaurações, conferência de integridade e alertas de saúde.
-- =====================================================================
create table if not exists public.backup_log (
  id      bigint generated always as identity primary key,
  em      timestamptz not null default now(),
  origem  text not null check (origem in ('backup', 'restauracao')),
  ok      boolean not null,
  bytes   bigint,
  detalhe text
);
alter table public.backup_log enable row level security;
revoke all on public.backup_log from anon, authenticated;

-- chamada pelos workflows do GitHub (conexão direta ao banco); nunca pelo site
create or replace function public._backup_registrar(p_origem text, p_ok boolean, p_bytes bigint default null, p_detalhe text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  insert into public.backup_log (origem, ok, bytes, detalhe) values (p_origem, p_ok, p_bytes, left(p_detalhe, 500));
  delete from public.backup_log where em < now() - interval '400 days';
end $$;

-- confere as cadeias de hash (movimentações de cada guia e trilha de auditoria)
create or replace function public._integridade() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_guias int; v_movs int; v_quebradas int; v_aud jsonb;
begin
  select count(*) into v_guias from public.guides;
  select count(*) into v_movs from public.guide_movements;
  select count(*) into v_quebradas from public.guides g where not public._verificar_cadeia_guia(g.id);
  v_aud := public._auditoria_conferir();
  return jsonb_build_object('ok', v_quebradas = 0 and coalesce((v_aud ->> 'ok')::boolean, false), 'guias', v_guias, 'movimentacoes', v_movs,
    'cadeias_quebradas', v_quebradas, 'auditoria', v_aud, 'verificado_em', now());
end $$;

create or replace function public.verificar_integridade() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  return public._integridade();
end $$;

-- alertas de saúde para a faixa no topo do sistema (só quem gerencia)
create or replace function public.saude_sistema() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_bk timestamptz; v_rs timestamptz; v_erros int; v_atraso int; v_al jsonb := '[]'::jsonb; v_h numeric;
begin
  perform public._exigir_perfil(array['central_guias', 'admin']);
  select max(em) into v_bk from public.backup_log where origem = 'backup' and ok;
  select max(em) into v_rs from public.backup_log where origem = 'restauracao' and ok;
  select count(*) into v_erros from public.sync_fila where status = 'erro';
  select count(*) into v_atraso from public.sync_fila where status in ('pendente', 'enviando') and criado_em < now() - interval '2 hours';
  v_h := case when v_bk is null then null else round(extract(epoch from now() - v_bk) / 3600, 1) end;
  if v_bk is null then v_al := v_al || jsonb_build_object('nivel', 'erro', 'codigo', 'backup', 'texto', 'Nenhum backup do banco foi registrado. Configure os segredos do backup no GitHub.');
  elsif v_h > 48 then v_al := v_al || jsonb_build_object('nivel', 'erro', 'codigo', 'backup', 'texto', format('O último backup do banco tem mais de %s horas. Verifique a rotina de backup no GitHub.', floor(v_h)));
  end if;
  if v_bk is not null and (v_rs is null or v_rs < now() - interval '40 days') then
    v_al := v_al || jsonb_build_object('nivel', 'aviso', 'codigo', 'restauracao', 'texto', 'O teste de restauração do backup não rodou nos últimos 40 dias.');
  end if;
  if v_erros > 0 then v_al := v_al || jsonb_build_object('nivel', 'erro', 'codigo', 'fila', 'texto', format('%s item(ns) da sincronização com erro (planilha ou e-mail). Veja a aba Sincronização.', v_erros)); end if;
  if v_atraso > 0 then v_al := v_al || jsonb_build_object('nivel', 'aviso', 'codigo', 'fila_atraso', 'texto', format('%s item(ns) da sincronização parado(s) há mais de 2 horas.', v_atraso)); end if;
  return jsonb_build_object('ultimo_backup', v_bk, 'horas_desde_backup', v_h, 'ultima_restauracao', v_rs, 'alertas', v_al);
end $$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 20 $$;
insert into public.schema_versao (versao, arquivo) values (20, '20_protecao_dados.sql') on conflict (versao) do nothing;
select public._travar_permissoes();
