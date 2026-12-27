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
