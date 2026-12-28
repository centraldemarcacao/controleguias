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
