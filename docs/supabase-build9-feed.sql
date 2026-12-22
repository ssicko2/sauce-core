create table if not exists public.feed_posts (
  id uuid primary key default gen_random_uuid(),
  author_id uuid not null references public.profiles(id) on delete cascade,
  title text not null,
  artist_credit text not null,
  caption text not null default '',
  bpm int,
  musical_key text,
  audio_url text,
  cover_url text,
  duration_secs double precision not null default 0,
  collab_drop_id uuid references public.collab_drops(id) on delete set null,
  collab_extra_key text,
  likes_count int not null default 0,
  created_at timestamptz not null default now()
);

create table if not exists public.feed_likes (
  post_id uuid not null references public.feed_posts(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (post_id, user_id)
);

alter table public.feed_posts enable row level security;
alter table public.feed_likes enable row level security;

create policy "Feed posts are publicly readable"
  on public.feed_posts for select to anon, authenticated using (true);

create policy "Authors can create their own feed posts"
  on public.feed_posts for insert to authenticated
  with check (auth.uid() = author_id);

create policy "Authors can delete their own feed posts"
  on public.feed_posts for delete to authenticated
  using (auth.uid() = author_id);

create policy "Profiles public handle readable for feed"
  on public.profiles for select to anon using (true);

create policy "Users can view feed likes"
  on public.feed_likes for select to authenticated using (true);

create or replace function public.toggle_feed_like(p_post_id uuid)
returns jsonb
language plpgsql
security definer set search_path = public
as $$ declare v_liked boolean; v_count int; begin if auth.uid() is null then raise exception 'Authentication required'; end if;    if exists (select 1 from public.feed_likes where post_id = p_post_id and user_id = auth.uid()) then delete from public.feed_likes where post_id = p_post_id and user_id = auth.uid(); v_liked := false; else insert into public.feed_likes (post_id, user_id) values (p_post_id, auth.uid()); v_liked := true; end if;    select count(*)::int into v_count from public.feed_likes where post_id = p_post_id; update public.feed_posts set likes_count = v_count where id = p_post_id;    return jsonb_build_object('liked', v_liked, 'likes_count', v_count); end; $$;

insert into storage.buckets (id, name, public, file_size_limit)
values ('feed-media', 'feed-media', true, 26214400)
on conflict (id) do update set public = true, file_size_limit = 26214400;

drop policy if exists "Feed media is publicly readable" on storage.objects;
create policy "Feed media is publicly readable"
  on storage.objects for select to anon, authenticated
  using (bucket_id = 'feed-media');

drop policy if exists "Authenticated users upload own feed media" on storage.objects;
create policy "Authenticated users upload own feed media"
  on storage.objects for insert to authenticated
  with check (
    bucket_id = 'feed-media'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

drop policy if exists "Users delete own feed media" on storage.objects;
create policy "Users delete own feed media"
  on storage.objects for delete to authenticated
  using (
    bucket_id = 'feed-media'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

grant usage on schema public to anon, authenticated;
grant select on public.profiles to anon, authenticated;
grant select on public.feed_posts to anon, authenticated;
grant insert, delete on public.feed_posts to authenticated;
grant select, insert, delete on public.feed_likes to authenticated;
grant execute on function public.toggle_feed_like(uuid) to authenticated;
