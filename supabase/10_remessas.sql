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
