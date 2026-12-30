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
