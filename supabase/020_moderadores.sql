-- =====================================================================
-- Empire of Rebirth & Ruins · v1.18: cargo de moderador + termos novos
-- Rodar UMA vez no SQL Editor, DEPOIS de publicar o site (a última parte
-- pede a todos o aceite da nova versão dos termos).
--
--   MODERADOR pode (sempre com a verificação em duas etapas):
--     · ver e resolver denúncias de posts e comentários;
--     · apagar post ou comentário de jogadores;
--     · mandar aviso, limpar bio ou emblema;
--     · suspender por 1, 3 ou 7 dias.
--
--   SÓ O ADMINISTRADOR pode:
--     · suspender por 30 dias, banir de vez, apagar tudo de uma conta;
--     · tirar punição, trocar apelido, fixar post;
--     · ler mensagens privadas denunciadas;
--     · ver denúncias contra alguém da equipe;
--     · escolher e remover moderadores.
--
--   PROTEÇÕES:
--     · a conta do dono (admin) e as dos moderadores não podem ser avisadas,
--       suspensas nem banidas. Há duas travas: a função recusa, e a própria
--       tabela de punições também recusa;
--     · moderador não apaga conteúdo do dono nem de outro moderador, não mexe
--       numa punição que já existe e não vê quem fez a denúncia;
--     · no máximo 30 suspensões e 200 ações por dia por moderador;
--     · tudo fica no histórico, inclusive denúncia descartada;
--     · moderador precisa ter 18 anos e o 2FA ligado para receber o cargo;
--     · o site só consegue dar o cargo 'moderator'. O de 'admin' continua
--       saindo só daqui, do SQL Editor.
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1. Cargos
-- ---------------------------------------------------------------------
alter table public.user_roles drop constraint user_roles_role_check;
alter table public.user_roles add constraint user_roles_role_check check (role in ('admin', 'moderator'));

create or replace function public.is_moderator()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
           select 1 from public.user_roles
           where user_id = (select auth.uid()) and role = 'moderator'
         )
     and coalesce((select auth.jwt()) ->> 'aal', 'aal1') = 'aal2';
$$;

create or replace function public.is_staff()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$ select public.is_admin() or public.is_moderator(); $$;

-- Para o site saber o que mostrar: 'admin', 'moderator' ou 'none'
create or replace function public.my_staff_role()
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select case when public.is_admin() then 'admin'
              when public.is_moderator() then 'moderator'
              else 'none' end;
$$;

-- A conta é da equipe (dono ou moderador)?
create or replace function public.is_staff_account(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$ select exists (select 1 from public.user_roles ur where ur.user_id = p_user); $$;

-- Trava extra: nenhuma conta da equipe entra na tabela de punições, venha de onde vier.
create or replace function public.bans_protect_staff()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if public.is_staff_account(new.user_id) then raise exception 'EOR_PROTECTED'; end if;
  return new;
end;
$$;
create trigger bans_protect_staff
  before insert or update of user_id, banned_until on public.bans
  for each row execute function public.bans_protect_staff();

-- ---------------------------------------------------------------------
-- 2. Histórico: ações novas e limite diário do moderador
-- ---------------------------------------------------------------------
alter table public.mod_actions drop constraint mod_actions_action_check;
alter table public.mod_actions add constraint mod_actions_action_check check (action in
  ('suspend', 'ban', 'unban', 'warn', 'clear_bio', 'clear_avatar', 'rename',
   'remove_post', 'remove_comment', 'purge', 'dismiss_report', 'mod_grant', 'mod_revoke'));
create index mod_actions_admin on public.mod_actions (admin_id, created_at desc);

alter table public.mod_notices drop constraint mod_notices_kind_check;
alter table public.mod_notices add constraint mod_notices_kind_check check (kind in
  ('warning', 'suspend', 'ban', 'unban', 'clear_bio', 'clear_avatar', 'rename', 'mod_grant', 'mod_revoke'));

create or replace function public.mod_log(p_target uuid, p_action text, p_reason text, p_detail text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_me uuid := (select auth.uid());
begin
  if public.is_moderator() then
    perform pg_advisory_xact_lock(hashtext('eor_mod_' || v_me::text));
    if (select count(*) from public.mod_actions a
        where a.admin_id = v_me and a.created_at > now() - interval '1 day') >= 200
       or (p_action = 'suspend' and (select count(*) from public.mod_actions a
        where a.admin_id = v_me and a.action = 'suspend' and a.created_at > now() - interval '1 day') >= 30) then
      raise exception 'EOR_TOO_MANY';
    end if;
  end if;
  insert into public.mod_actions (admin_id, admin_nick, target_id, target_nick, action, reason, detail)
  values (v_me,
          (select pr.nickname from public.profiles pr where pr.id = v_me),
          p_target,
          (select pr.nickname from public.profiles pr where pr.id = p_target),
          p_action, left(coalesce(p_reason, ''), 300), left(coalesce(p_detail, ''), 300));
end;
$$;

-- Alvo das ações que o moderador também pode fazer. A mod_target() continua só do
-- admin: trocar apelido e tirar punição passam por ela e seguem fechadas.
create or replace function public.mod_target_staff(p_nick text)
returns uuid
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_id uuid;
begin
  if not public.is_staff() then raise exception 'EOR_FORBIDDEN'; end if;
  select pr.id into v_id from public.profiles pr where lower(pr.nickname) = lower(btrim(p_nick));
  if v_id is null then raise exception 'EOR_NOT_FOUND'; end if;
  if public.is_staff_account(v_id) then raise exception 'EOR_PROTECTED'; end if;
  return v_id;
end;
$$;

-- Remoção feita por admin OU moderador → histórico
create or replace function public.mod_log_removal()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if coalesce(current_setting('eor.skip_mod_log', true), '') = 'on' then return null; end if;
  if pg_trigger_depth() > 1 then return null; end if;
  if tg_op = 'DELETE' and old.removed_at is not null then return null; end if;      -- faxina de "removido"
  if tg_op = 'UPDATE' and not (old.removed_at is null and new.removed_at is not null) then return null; end if;
  if (select auth.uid()) is null or old.author is null or old.author = (select auth.uid()) or not public.is_staff() then
    return null;
  end if;
  perform public.mod_log(old.author,
                         case when tg_table_name = 'posts' then 'remove_post' else 'remove_comment' end,
                         '', left(old.body, 160));
  return null;
end;
$$;

-- ---------------------------------------------------------------------
-- 3. Apagar conteúdo
-- ---------------------------------------------------------------------
-- Quem está logado pode remover conteúdo DESTE autor por moderação?
create or replace function public.can_moderate_author(p_author uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.is_admin() or (public.is_moderator() and not public.is_staff_account(p_author));
$$;

create or replace function public.delete_post(p_id bigint)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_me     uuid := (select auth.uid());
  v_post   public.posts;
  v_image  text;
begin
  if v_me is null then raise exception 'EOR_AUTH'; end if;
  if not public.mfa_satisfied() then raise exception 'EOR_MFA'; end if;
  select * into v_post from public.posts p where p.id = p_id;
  if v_post.id is null or v_post.removed_at is not null then raise exception 'EOR_NOT_FOUND'; end if;
  if v_post.author is distinct from v_me and not public.can_moderate_author(v_post.author) then
    if public.is_staff() then raise exception 'EOR_PROTECTED'; end if;
    raise exception 'EOR_FORBIDDEN';
  end if;
  v_image := public.remove_post_internal(p_id);
  if v_post.author is distinct from v_me then
    update public.content_reports r set status = 'removed', resolved_by = v_me, resolved_at = now()
    where r.post_id = p_id and r.status = 'open';
  end if;
  return v_image;
end;
$$;

create or replace function public.delete_comment(p_id bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_me       uuid := (select auth.uid());
  v_comment  public.post_comments;
  v_owner    uuid;
begin
  if v_me is null then raise exception 'EOR_AUTH'; end if;
  if not public.mfa_satisfied() then raise exception 'EOR_MFA'; end if;
  select * into v_comment from public.post_comments c where c.id = p_id;
  if v_comment.id is null or v_comment.removed_at is not null then raise exception 'EOR_NOT_FOUND'; end if;
  select p.author into v_owner from public.posts p where p.id = v_comment.post_id;
  if v_comment.author is distinct from v_me and v_owner is distinct from v_me
     and not public.can_moderate_author(v_comment.author) then
    if public.is_staff() then raise exception 'EOR_PROTECTED'; end if;
    raise exception 'EOR_FORBIDDEN';
  end if;
  perform public.remove_comment_internal(p_id);
  if v_comment.author is distinct from v_me and public.can_moderate_author(v_comment.author) then
    update public.content_reports r set status = 'removed', resolved_by = v_me, resolved_at = now()
    where r.comment_id = p_id and r.status = 'open';
  end if;
end;
$$;

-- Lista de comentários: o botão "apagar" segue a mesma regra
create or replace function public.post_comments_list(p_post bigint, p_before bigint default null, p_limit int default 20)
returns table (id bigint, parent_id bigint, nickname text, avatar text, body text, created_at timestamptz, edited_at timestamptz,
               mine boolean, can_delete boolean, is_best boolean, can_mark_best boolean, removed boolean)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_me       uuid := (select auth.uid());
  v_author   uuid;
  v_removed  boolean;
  v_admin    boolean := public.is_admin();
  v_mod      boolean := public.is_moderator();
  v_best     bigint;
  v_tag      text;
begin
  select p.author, p.removed_at is not null, p.best_comment, p.tag
    into v_author, v_removed, v_best, v_tag
  from public.posts p where p.id = p_post;
  if v_removed is null then raise exception 'EOR_NOT_FOUND'; end if;
  if not v_removed then perform public.post_author_visible(p_post); end if;   -- bloqueio entre os dois

  return query
    with top as (
      select c.id as tid
      from public.post_comments c
      where c.post_id = p_post and c.parent_id is null
        and (p_before is null or c.id < p_before)
        and (v_me is null or c.author is null or c.author = v_me or not public.blocked_between(v_me, c.author))
      order by c.id desc
      limit least(greatest(coalesce(p_limit, 20), 1), 50)
    )
    select c.id, c.parent_id, pr.nickname, pr.avatar, c.body, c.created_at, c.edited_at,
           coalesce(v_me is not null and c.author = v_me, false),
           coalesce(c.removed_at is null and v_me is not null
                    and (c.author = v_me or v_author = v_me or v_admin
                         or (v_mod and not public.is_staff_account(c.author))), false),
           coalesce(v_tag = 'pergunta' and c.id = v_best, false),
           coalesce(v_me is not null and not v_removed and v_tag = 'pergunta' and v_author = v_me, false),
           c.removed_at is not null
    from public.post_comments c
    left join public.profiles pr on pr.id = c.author
    where c.post_id = p_post
      and (c.id in (select tid from top) or c.parent_id in (select tid from top))
      and (v_me is null or c.author is null or c.author = v_me or not public.blocked_between(v_me, c.author))
    order by coalesce(c.parent_id, c.id) desc, c.parent_id nulls first, c.id
    limit 500;
end;
$$;

-- Arquivo da imagem: o moderador só apaga imagem que não está em nenhum post
-- (ou seja, a do post que ele acabou de remover).
create or replace function public.mod_can_clean_image(p_name text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.is_moderator() and not exists (select 1 from public.posts p where p.image_path = p_name);
$$;
create policy "moderador ve imagens sem post (para apagar)"
  on storage.objects for select
  to authenticated
  using (bucket_id = 'post-images' and public.mod_can_clean_image(name));
create policy "moderador apaga imagens sem post"
  on storage.objects for delete
  to authenticated
  using (bucket_id = 'post-images' and public.mod_can_clean_image(name));

-- ---------------------------------------------------------------------
-- 4. Denúncias
--    Moderador: só posts e comentários de jogadores, sem ver quem denunciou.
--    Admin: tudo, inclusive mensagens e denúncias contra a equipe.
-- ---------------------------------------------------------------------
create or replace function public.admin_open_reports()
returns table (source text, id bigint, reporter text, reported text, body text, image_path text,
               reason text, created_at timestamptz, post_id bigint, still_exists boolean,
               category text, urgent boolean)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_admin boolean := public.is_admin();
begin
  if not public.is_staff() then raise exception 'EOR_FORBIDDEN'; end if;
  return query
    select 'message'::text, r.id, rp.nickname, rd.nickname, r.body_copy, null::text, r.reason, r.created_at,
           null::bigint, exists (select 1 from public.messages m where m.id = r.message_id),
           r.category, r.urgent
    from public.message_reports r
    left join public.profiles rp on rp.id = r.reporter
    left join public.profiles rd on rd.id = r.reported
    where r.status = 'open' and v_admin
    union all
    select case when r.comment_id is null then 'post' else 'comment' end, r.id,
           case when v_admin then rp.nickname end, rd.nickname,
           r.body_copy, r.image_copy, r.reason, r.created_at, r.post_id,
           case when r.comment_id is null
                then exists (select 1 from public.posts p where p.id = r.post_id and p.removed_at is null)
                else exists (select 1 from public.post_comments c where c.id = r.comment_id and c.removed_at is null) end,
           r.category, r.urgent
    from public.content_reports r
    left join public.profiles rp on rp.id = r.reporter
    left join public.profiles rd on rd.id = r.reported
    where r.status = 'open' and (v_admin or not public.is_staff_account(r.reported))
    order by 12 desc, 8
    limit 200;
end;
$$;

create or replace function public.admin_open_report_count()
returns int
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if public.is_admin() then
    return (select count(*) from public.message_reports r where r.status = 'open')
         + (select count(*) from public.content_reports r where r.status = 'open');
  elsif public.is_moderator() then
    return (select count(*) from public.content_reports r
            where r.status = 'open' and not public.is_staff_account(r.reported));
  end if;
  return 0;
end;
$$;

create or replace function public.admin_resolve_report(p_source text, p_id bigint, p_action text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_me       uuid := (select auth.uid());
  v_status   text;
  v_report   public.content_reports;
  v_message  public.message_reports;
  v_image    text;
begin
  if not public.is_staff() then raise exception 'EOR_FORBIDDEN'; end if;
  if p_action not in ('dismiss', 'remove') then raise exception 'EOR_INVALID'; end if;
  v_status := case when p_action = 'remove' then 'removed' else 'dismissed' end;

  if p_source = 'message' then
    if not public.is_admin() then raise exception 'EOR_FORBIDDEN'; end if;
    update public.message_reports r set status = v_status, resolved_by = v_me, resolved_at = now()
    where r.id = p_id and r.status = 'open'
    returning * into v_message;
    if v_message.id is not null and p_action = 'dismiss' then
      perform public.mod_log(v_message.reported, 'dismiss_report', '', 'message · ' || v_message.category);
    end if;
    return null;
  end if;

  select * into v_report from public.content_reports r where r.id = p_id;
  if v_report.id is null then raise exception 'EOR_NOT_FOUND'; end if;
  if not public.can_moderate_author(v_report.reported) then raise exception 'EOR_PROTECTED'; end if;
  if v_report.status <> 'open' then return null; end if;        -- outra pessoa da equipe já resolveu

  if p_action = 'remove' then
    if v_report.comment_id is not null then
      perform public.remove_comment_internal(v_report.comment_id);
      update public.content_reports r set status = 'removed', resolved_by = v_me, resolved_at = now()
      where r.comment_id = v_report.comment_id and r.status = 'open';
    else
      v_image := public.remove_post_internal(v_report.post_id);
      update public.content_reports r set status = 'removed', resolved_by = v_me, resolved_at = now()
      where r.post_id = v_report.post_id and r.comment_id is null and r.status = 'open';
    end if;
  else
    perform public.mod_log(v_report.reported, 'dismiss_report', '',
                           case when v_report.comment_id is null then 'post' else 'comment' end || ' · ' || v_report.category);
  end if;
  update public.content_reports r set status = v_status, resolved_by = v_me, resolved_at = now()
  where r.id = p_id and r.status = 'open';
  return v_image;
end;
$$;

-- ---------------------------------------------------------------------
-- 5. Fichas e listas
-- ---------------------------------------------------------------------
create or replace function public.admin_player(p_nick text)
returns json
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_pr    public.profiles;
  v_role  text;
begin
  if not public.is_staff() then raise exception 'EOR_FORBIDDEN'; end if;
  select * into v_pr from public.profiles pr where lower(pr.nickname) = lower(btrim(p_nick));
  if v_pr.id is null then raise exception 'EOR_NOT_FOUND'; end if;
  select ur.role into v_role from public.user_roles ur where ur.user_id = v_pr.id;
  -- a ficha de alguém da equipe só abre para o admin
  if v_role is not null and not public.is_admin() then raise exception 'EOR_PROTECTED'; end if;
  return json_build_object(
    'nickname',   v_pr.nickname,
    'avatar',     v_pr.avatar,
    'bio',        v_pr.bio,
    'created_at', v_pr.created_at,
    'last_seen',  (select pz.seen_at from public.presence pz where pz.user_id = v_pr.id),
    'is_admin',   v_role is not null,
    'role',       v_role,
    'ban', (select json_build_object('reason', b.reason, 'until', b.banned_until, 'since', b.created_at)
            from public.bans b where b.user_id = v_pr.id and (b.banned_until is null or b.banned_until > now())),
    'posts',      (select count(*) from public.posts p where p.author = v_pr.id),
    'comments',   (select count(*) from public.post_comments c where c.author = v_pr.id),
    'reports_against', (select count(*) from public.content_reports r where r.reported = v_pr.id)
                     + (select count(*) from public.message_reports r where r.reported = v_pr.id),
    'reports_removed', (select count(*) from public.content_reports r where r.reported = v_pr.id and r.status = 'removed'),
    'reports_made', (select count(*) from public.content_reports r where r.reporter = v_pr.id)
                  + (select count(*) from public.message_reports r where r.reporter = v_pr.id),
    'history', coalesce((select json_agg(h order by h.id desc) from (
                  select a.id, a.action, a.reason, a.detail, a.admin_nick, a.created_at
                  from public.mod_actions a
                  where a.target_id = v_pr.id and a.action <> 'dismiss_report'
                  order by a.id desc limit 20) h), '[]'::json),
    'recent', coalesce((select json_agg(x order by x.created_at desc) from (
                  (select 'post'::text as kind, p.id as post_id, p.tag, left(p.body, 140) as body, p.image_path is not null as has_image, p.created_at
                   from public.posts p where p.author = v_pr.id order by p.id desc limit 5)
                  union all
                  (select 'comment', c.post_id, (select p2.tag from public.posts p2 where p2.id = c.post_id),
                          left(c.body, 140), false, c.created_at
                   from public.post_comments c where c.author = v_pr.id order by c.id desc limit 5)) x), '[]'::json)
  );
end;
$$;

create or replace function public.admin_find_players(p_query text)
returns json
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_q text := lower(btrim(coalesce(p_query, '')));
begin
  if not public.is_staff() then raise exception 'EOR_FORBIDDEN'; end if;
  if char_length(v_q) < 2 then return '[]'::json; end if;
  return coalesce((select json_agg(x) from (
    select pr.nickname, pr.avatar,
           exists (select 1 from public.bans b where b.user_id = pr.id and (b.banned_until is null or b.banned_until > now())) as banned
    from public.profiles pr
    where lower(pr.nickname) like '%' || replace(replace(replace(v_q, '\', '\\'), '%', '\%'), '_', '\_') || '%'
    order by (lower(pr.nickname) = v_q) desc, (lower(pr.nickname) like v_q || '%') desc, pr.nickname
    limit 10) x), '[]'::json);
end;
$$;

create or replace function public.admin_bans_list()
returns json
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_staff() then raise exception 'EOR_FORBIDDEN'; end if;
  return coalesce((select json_agg(x order by x.since desc) from (
    select pr.nickname, pr.avatar, b.reason, b.banned_until as until, b.created_at as since,
           (select a.nickname from public.profiles a where a.id = b.banned_by) as by_nick
    from public.bans b join public.profiles pr on pr.id = b.user_id
    where b.banned_until is null or b.banned_until > now()) x), '[]'::json);
end;
$$;

-- Moderador vê o histórico dos jogadores; o que envolve a equipe só o admin vê.
create or replace function public.admin_mod_log(p_before bigint default null, p_limit int default 50)
returns json
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_admin boolean := public.is_admin();
begin
  if not public.is_staff() then raise exception 'EOR_FORBIDDEN'; end if;
  return coalesce((select json_agg(x order by x.id desc) from (
    select a.id, a.action, a.reason, a.detail, a.admin_nick, a.target_nick,
           (select pr.nickname from public.profiles pr where pr.id = a.target_id) as target_now,
           a.created_at
    from public.mod_actions a
    where (p_before is null or a.id < p_before)
      and (v_admin or (a.action not in ('mod_grant', 'mod_revoke')
                       and not (a.action = 'dismiss_report' and a.detail like 'message%')
                       and (a.target_id is null or not public.is_staff_account(a.target_id))))
    order by a.id desc
    limit least(greatest(coalesce(p_limit, 50), 1), 100)) x), '[]'::json);
end;
$$;

-- ---------------------------------------------------------------------
-- 6. Punições
-- ---------------------------------------------------------------------
create or replace function public.admin_ban(p_nick text, p_days int, p_reason text, p_purge boolean default false)
returns text[]
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id      uuid := public.mod_target_staff(p_nick);
  v_reason  text := public.mod_reason(p_reason);
  v_until   timestamptz;
  v_images  text[] := '{}';
  v_image   text;
  v_posts   int := 0;
  v_comms   int := 0;
  v_row         record;
begin
  if p_days is not null and p_days not in (1, 3, 7, 30) then raise exception 'EOR_INVALID'; end if;
  if not public.is_admin() then
    -- moderador: só 1, 3 ou 7 dias, sem apagar tudo, e não mexe em punição que já existe
    if p_days is null or p_days > 7 or coalesce(p_purge, false) then raise exception 'EOR_ADMIN_ONLY'; end if;
    perform pg_advisory_xact_lock(hashtext('eor_ban_' || v_id::text));
    if exists (select 1 from public.bans b where b.user_id = v_id and (b.banned_until is null or b.banned_until > now())) then
      raise exception 'EOR_HAS_PENALTY';
    end if;
  end if;
  v_until := case when p_days is null then null else now() + make_interval(days => p_days) end;

  insert into public.bans (user_id, reason, banned_until, created_at, banned_by)
  values (v_id, v_reason, v_until, now(), (select auth.uid()))
  on conflict (user_id) do update
    set reason = excluded.reason, banned_until = excluded.banned_until,
        created_at = excluded.created_at, banned_by = excluded.banned_by;

  insert into public.banned_emails (email_hash, user_id, until_at)
  select public.email_fingerprint(u.email), v_id, v_until from auth.users u
  where u.id = v_id and public.email_fingerprint(u.email) is not null
  on conflict (email_hash) do update set user_id = excluded.user_id, until_at = excluded.until_at;

  perform public.mod_log(v_id, case when p_days is null then 'ban' else 'suspend' end, v_reason,
                         case when p_days is null then '' else p_days || ' dia(s)' end);
  insert into public.mod_notices (user_id, kind, body, until_at)
  values (v_id, case when p_days is null then 'ban' else 'suspend' end, v_reason, v_until);

  if coalesce(p_purge, false) then
    perform set_config('eor.skip_mod_log', 'on', true);
    for v_row in select c.id from public.post_comments c where c.author = v_id and c.removed_at is null order by c.id desc loop
      perform public.remove_comment_internal(v_row.id);
      v_comms := v_comms + 1;
    end loop;
    for v_row in select p.id from public.posts p where p.author = v_id order by p.id loop
      v_image := public.remove_post_internal(v_row.id);
      v_posts := v_posts + 1;
      if v_image is not null then v_images := v_images || v_image; end if;
    end loop;
    perform set_config('eor.skip_mod_log', 'off', true);
    update public.content_reports r2 set status = 'removed', resolved_by = (select auth.uid()), resolved_at = now()
    where r2.reported = v_id and r2.status = 'open';
    perform public.mod_log(v_id, 'purge', v_reason, v_posts || ' post(s), ' || v_comms || ' comentário(s)');
  end if;
  return v_images;
end;
$$;

create or replace function public.admin_warn(p_nick text, p_text text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id   uuid := public.mod_target_staff(p_nick);
  v_text text := btrim(coalesce(p_text, ''));
begin
  if char_length(v_text) < 3 or char_length(v_text) > 500 then raise exception 'EOR_REASON'; end if;
  perform public.mod_log(v_id, 'warn', v_text, '');
  insert into public.mod_notices (user_id, kind, body) values (v_id, 'warning', v_text);
end;
$$;

create or replace function public.admin_clear_profile(p_nick text, p_what text, p_reason text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id     uuid := public.mod_target_staff(p_nick);
  v_reason text := public.mod_reason(p_reason);
  v_old    text;
begin
  if p_what = 'bio' then
    select pr.bio into v_old from public.profiles pr where pr.id = v_id;
    update public.profiles pr set bio = '' where pr.id = v_id;
  elsif p_what = 'avatar' then
    select pr.avatar into v_old from public.profiles pr where pr.id = v_id;
    update public.profiles pr set avatar = null where pr.id = v_id;
  else
    raise exception 'EOR_INVALID';
  end if;
  perform public.mod_log(v_id, 'clear_' || p_what, v_reason, left(coalesce(v_old, ''), 160));
  insert into public.mod_notices (user_id, kind, body) values (v_id, ('clear_' || p_what), v_reason);
end;
$$;

-- ---------------------------------------------------------------------
-- 7. Equipe (só o admin)
-- ---------------------------------------------------------------------
create or replace function public.admin_set_moderator(p_nick text, p_on boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id    uuid;
  v_role  text;
begin
  if not public.is_admin() then raise exception 'EOR_FORBIDDEN'; end if;
  if p_on is null then raise exception 'EOR_INVALID'; end if;
  select pr.id into v_id from public.profiles pr where lower(pr.nickname) = lower(btrim(p_nick));
  if v_id is null then raise exception 'EOR_NOT_FOUND'; end if;
  select ur.role into v_role from public.user_roles ur where ur.user_id = v_id;
  if v_role = 'admin' then raise exception 'EOR_PROTECTED'; end if;

  if not p_on then
    delete from public.user_roles ur where ur.user_id = v_id and ur.role = 'moderator';
    if not found then raise exception 'EOR_NOT_MOD'; end if;
    perform public.mod_log(v_id, 'mod_revoke', '', '');
    insert into public.mod_notices (user_id, kind) values (v_id, 'mod_revoke');
    return;
  end if;

  if v_role = 'moderator' then raise exception 'EOR_ALREADY_MOD'; end if;
  if not exists (select 1 from public.profiles_private pp
                 where pp.id = v_id and pp.birth_date <= (current_date - interval '18 years')::date) then
    raise exception 'EOR_MOD_AGE';
  end if;
  if exists (select 1 from public.bans b where b.user_id = v_id and (b.banned_until is null or b.banned_until > now())) then
    raise exception 'EOR_HAS_PENALTY';
  end if;
  if not exists (select 1 from auth.mfa_factors f where f.user_id = v_id and f.status = 'verified') then
    raise exception 'EOR_MOD_TFA';
  end if;
  insert into public.user_roles (user_id, role) values (v_id, 'moderator');
  perform public.mod_log(v_id, 'mod_grant', '', '');
  insert into public.mod_notices (user_id, kind) values (v_id, 'mod_grant');
end;
$$;

create or replace function public.admin_team()
returns json
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then raise exception 'EOR_FORBIDDEN'; end if;
  return coalesce((select json_agg(x order by x.role, x.since) from (
    select pr.nickname, pr.avatar, ur.role, ur.granted_at as since,
           exists (select 1 from auth.mfa_factors f where f.user_id = ur.user_id and f.status = 'verified') as has_2fa,
           (select count(*) from public.mod_actions a
            where a.admin_id = ur.user_id and a.created_at > now() - interval '30 days') as actions_30d
    from public.user_roles ur join public.profiles pr on pr.id = ur.user_id) x), '[]'::json);
end;
$$;

-- Moderador pode excluir a própria conta como qualquer jogador (o cargo sai junto).
-- Só a conta do dono continua sem poder ser excluída pelo site.
create or replace function public.delete_my_account(p_confirm text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_me     uuid := (select auth.uid());
  v_nick   text;
begin
  if v_me is null then raise exception 'EOR_AUTH'; end if;
  if not public.mfa_satisfied() then raise exception 'EOR_MFA'; end if;
  if exists (select 1 from public.user_roles ur where ur.user_id = v_me and ur.role = 'admin') then raise exception 'EOR_PROTECTED'; end if;
  if exists (select 1 from public.bans b where b.user_id = v_me and (b.banned_until is null or b.banned_until > now())) then
    raise exception 'EOR_BANNED';
  end if;

  select pr.nickname into v_nick from public.profiles pr where pr.id = v_me;
  if v_nick is null or lower(btrim(coalesce(p_confirm, ''))) <> lower(v_nick) then raise exception 'EOR_CONFIRM'; end if;
  if not public.recent_login() then raise exception 'EOR_REAUTH'; end if;

  if exists (select 1 from storage.objects o
             where o.bucket_id = 'post-images'
               and (o.name like v_me::text || '/%' or o.owner_id = v_me::text)) then
    raise exception 'EOR_IMAGES_LEFT';
  end if;

  delete from auth.users u where u.id = v_me;
end;
$$;

create or replace function public.account_deletion_check()
returns json
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_me uuid := (select auth.uid());
begin
  if v_me is null then raise exception 'EOR_AUTH'; end if;
  return json_build_object(
    'recent_login', public.recent_login(),
    'is_admin', exists (select 1 from public.user_roles ur where ur.user_id = v_me and ur.role = 'admin'),
    'banned', exists (select 1 from public.bans b where b.user_id = v_me and (b.banned_until is null or b.banned_until > now())),
    'images', (select count(*) from storage.objects o
               where o.bucket_id = 'post-images' and o.name like v_me::text || '/%'));
end;
$$;

-- ---------------------------------------------------------------------
-- 8. Nova versão dos termos: todos aceitam de novo, uma vez só
--    (mesma data de TERMS_VERSION em js/auth.js)
-- ---------------------------------------------------------------------
create or replace function public.current_terms_version()
returns text
language sql
immutable
set search_path = ''
as $$ select '2026-12-14'::text $$;

-- ---------------------------------------------------------------------
-- 9. Permissões (as funções trocadas acima mantêm as que já tinham)
-- ---------------------------------------------------------------------
revoke execute on function
  public.is_moderator(), public.is_staff(), public.my_staff_role(), public.is_staff_account(uuid),
  public.bans_protect_staff(), public.mod_target_staff(text), public.can_moderate_author(uuid),
  public.mod_can_clean_image(text), public.admin_set_moderator(text, boolean), public.admin_team()
from public, anon, authenticated;

grant execute on function
  public.my_staff_role(), public.mod_can_clean_image(text),
  public.admin_set_moderator(text, boolean), public.admin_team()
to authenticated;

commit;
