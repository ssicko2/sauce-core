-- Optional follow-up to the supplied Build 8 schema. Run as the table owner.
-- The old subquery's unqualified id can resolve to the member row. Simply
-- qualifying it would also give pending invitees the bearer ticket and key.
begin;

drop policy if exists "Invited or accepted members can view their collab drops"
    on public.collab_drops;

-- A membership must refer to a drop actually owned by the writing account.
-- Otherwise an arbitrary owner_id could be used to manufacture a membership.
drop policy if exists "Owners can manage drop memberships" on public.collab_drop_members;
create policy "Owners can manage drop memberships"
    on public.collab_drop_members for all to authenticated
    using (owner_id = auth.uid() and exists (
        select 1 from public.collab_drops d
        where d.id = collab_drop_members.drop_id and d.owner_id = auth.uid()
    ))
    with check (owner_id = auth.uid() and exists (
        select 1 from public.collab_drops d
        where d.id = collab_drop_members.drop_id and d.owner_id = auth.uid()
    ));

-- Deliberately use the table owner's view privileges. The explicit membership
-- predicate is the recipient boundary. No ticket, key or personal device data.
create or replace view public.collab_drop_previews with (security_barrier = true) as
select d.id, d.owner_id, d.title, d.track_manifest, d.version, d.is_active, d.expires_at
from public.collab_drops d
join public.collab_drop_members m on m.drop_id = d.id and m.owner_id = d.owner_id
where m.recipient_id = auth.uid() and m.status in ('pending', 'accepted')
  and d.is_active and (d.expires_at is null or d.expires_at > now());

revoke all on public.collab_drop_previews from public, anon, authenticated;
grant select on public.collab_drop_previews to authenticated;
commit;
