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
