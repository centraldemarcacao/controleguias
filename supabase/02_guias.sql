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
