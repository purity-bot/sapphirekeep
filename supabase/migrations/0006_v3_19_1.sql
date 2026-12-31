-- ============================================================================
-- migration 0006 · 3.19.1 · price lock, milestone codes, the mark secret, seller terms, release countdowns
-- Safe to run again. Recorded in public.sk_migrations, so Dev tools can tell which updates this database still needs.
-- ============================================================================
create table if not exists public.sk_migrations (version text primary key, name text not null, applied_at timestamptz not null default now());
alter table public.sk_migrations enable row level security;

-- 3.19.1: Sapphire's price lock, milestone codes, the mark secret, seller terms
alter table public.stem_offers add column if not exists lock_id bigint, add column if not exists want_cur text, add column if not exists want_amt int,
  add column if not exists terms_version text, add column if not exists terms_accepted_at timestamptz;
alter table public.stem_requests add column if not exists lock_id bigint, add column if not exists expires_at timestamptz;
alter table public.stem_requests drop constraint if exists stem_requests_status_check;
alter table public.stem_requests add constraint stem_requests_status_check check (status in ('started', 'paid', 'held'));
alter table public.stem_licenses add column if not exists lock_id bigint, add column if not exists lock_fp text, add column if not exists sale_no int,
  add column if not exists milestone boolean not null default false, add column if not exists license_version text;
-- every price that takes effect is locked: a version, the amount on the Payment Link, a fingerprint. Never edited or deleted
create table if not exists public.stem_price_locks (
  id bigserial primary key, track_key text not null, version int not null, price_cents int not null check (price_cents between 0 and 150000),
  currency text not null default 'usd' check (currency ~ '^[a-z]{3}$'), link_amount int not null check (link_amount >= 0), pay_link text,
  locked_at timestamptz not null default now(), fp text not null, unique (track_key, version)
);
-- a payment whose amount didn't match its lock: no license, and the artist is asked to refund
create table if not exists public.stem_payment_holds (id bigserial primary key, request_id uuid, stripe_session text unique, track_key text, buyer uuid, lock_id bigint, paid_amount int, paid_currency text, want_amount int, want_currency text, created_at timestamptz not null default now(), resolved_at timestamptz);
-- the song's mark secret: made on the server, read only by the artist; buyers get a key derived from it for their own license
create table if not exists public.stem_marks (track_key text primary key check (char_length(track_key) between 1 and 200), secret text not null, created_at timestamptz not null default now());
alter table public.stem_price_locks enable row level security; alter table public.stem_payment_holds enable row level security; alter table public.stem_marks enable row level security;
create or replace function public.stem_price_locks_lock() returns trigger language plpgsql as $$ begin raise exception 'price_locked' using hint = 'A locked price can’t be changed: a new price gets a new lock after the 24-hour wait.'; end $$;
drop trigger if exists stem_price_locks_lock on public.stem_price_locks;
create trigger stem_price_locks_lock before update or delete on public.stem_price_locks for each row execute function public.stem_price_locks_lock();
create or replace function public.stem_marks_lock() returns trigger language plpgsql as $$ begin raise exception 'mark_locked' using hint = 'A song’s mark secret never changes.'; end $$;
drop trigger if exists stem_marks_lock on public.stem_marks;
create trigger stem_marks_lock before update or delete on public.stem_marks for each row execute function public.stem_marks_lock();
alter table public.stem_offers enable row level security; alter table public.stem_keys enable row level security; alter table public.stem_requests enable row level security;
alter table public.stem_licenses enable row level security; alter table public.stem_codes enable row level security; alter table public.stem_flags enable row level security;
alter table public.stem_prints enable row level security; alter table public.mail_out enable row level security;
drop policy if exists "own licenses" on public.stem_licenses; create policy "own licenses" on public.stem_licenses for select using (buyer = auth.uid() or seller = auth.uid());
drop policy if exists "own stem requests" on public.stem_requests; create policy "own stem requests" on public.stem_requests for select using (buyer = auth.uid());
drop policy if exists "owner sees flags" on public.stem_flags; create policy "owner sees flags" on public.stem_flags for select using (public.is_owner());
-- a license can't be edited or deleted, by anyone (the copyright on stems can't be removed)
create or replace function public.stem_licenses_lock() returns trigger language plpgsql as $$ begin raise exception 'license_locked' using hint = 'A stems license can’t be changed or removed.'; end $$;
drop trigger if exists stem_licenses_lock on public.stem_licenses;
create trigger stem_licenses_lock before update or delete on public.stem_licenses for each row execute function public.stem_licenses_lock();
-- and neither can an offer that has been sold: its copyright stays as sold
create or replace function public.stem_offers_guard() returns trigger language plpgsql as $$
begin
  if tg_op = 'DELETE' and exists (select 1 from public.stem_licenses where track_key = old.track_key) then raise exception 'stems_sold' using hint = 'Stems that have been sold can be switched off, but their copyright and record stay.'; end if;
  if tg_op = 'UPDATE' and exists (select 1 from public.stem_licenses where track_key = old.track_key) and (new.holder <> old.holder or new.pro <> old.pro or new.year is distinct from old.year or new.terms <> old.terms) then
    raise exception 'stems_sold' using hint = 'The copyright on sold stems can’t be changed.'; end if;
  return case when tg_op = 'DELETE' then old else new end;
end $$;
drop trigger if exists stem_offers_guard on public.stem_offers;
create trigger stem_offers_guard before update or delete on public.stem_offers for each row execute function public.stem_offers_guard();

-- 8 numbers: month, day, year (2 digits each) and an origin number, unique for each seller. Every 100th sale (100, 200, 300…)
-- ends in its own milestone number, which no other code ever uses; past 99 sales in a day, other codes get 3 digits and skip
-- the hundreds
drop function if exists public.stem_code(uuid);
create or replace function public.stem_code(seller uuid, sale_no int default null) returns text language plpgsql security definer set search_path = public as $$
declare d text := to_char(now() at time zone 'utc', 'MMDDYY'); n int := 0; c text;
begin
  perform pg_advisory_xact_lock(hashtext('stemcode:' || seller::text));
  if sale_no is not null and sale_no >= 100 and sale_no % 100 = 0 then
    c := d || sale_no::text;
    if not exists (select 1 from public.stem_codes where stem_codes.seller = stem_code.seller and code = c) then insert into public.stem_codes (seller, code) values (stem_code.seller, c); return c; end if;
  end if;
  loop
    if n >= 100 and n % 100 = 0 then n := n + 1; continue; end if;
    c := d || case when n < 100 then lpad(n::text, 2, '0') else n::text end;
    exit when not exists (select 1 from public.stem_codes where stem_codes.seller = stem_code.seller and code = c); n := n + 1;
  end loop;
  insert into public.stem_codes (seller, code) values (stem_code.seller, c); return c;
end $$;
-- the fingerprint of a price lock (the app shows its first characters; anyone can recompute it from the lock)
create or replace function public.stem_lock_fp(tk text, v int, price int, cur text, amt int, link text, at timestamptz) returns text language sql immutable set search_path = public as $$
  select encode(sha256(convert_to(concat_ws('|', tk, v, price, cur, amt, coalesce(link, ''), to_char(at at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')), 'UTF8')), 'hex')
$$;
-- a pending switch takes effect once it is confirmed from email, 24 hours have passed and Stripe hasn't said no
create or replace function public.stems_settle(tk text) returns void language plpgsql security definer set search_path = public as $$
declare o record; v int; lid bigint;
begin
  select * into o from public.stem_offers where track_key = tk for update; if not found or o.want is null then return; end if;
  if o.want_at + interval '24 hours' > now() or not o.confirmed or o.stripe_ok is false then return; end if;
  if o.want then
    select coalesce(max(version), 0) + 1 into v from public.stem_price_locks where track_key = tk;
    insert into public.stem_price_locks (track_key, version, price_cents, currency, link_amount, pay_link, locked_at, fp)
      values (tk, v, coalesce(o.want_price, o.price_cents), coalesce(o.want_cur, 'usd'), coalesce(o.want_amt, o.want_price, o.price_cents), o.want_link, now(),
              public.stem_lock_fp(tk, v, coalesce(o.want_price, o.price_cents), coalesce(o.want_cur, 'usd'), coalesce(o.want_amt, o.want_price, o.price_cents), o.want_link, now())) returning id into lid;
  end if;
  update public.stem_offers set enabled = o.want, price_cents = coalesce(o.want_price, price_cents), pay_link = case when o.want then o.want_link else pay_link end,
    seller_code = case when o.want and seller_code is null then public.stem_code(o.owner) else seller_code end, lock_id = case when o.want then lid else lock_id end,
    changed_at = now(), want = null, want_price = null, want_link = null, want_cur = null, want_amt = null, want_at = null, confirm_hash = null, confirmed = false, stripe_ok = null where track_key = tk;
  insert into public.user_notifications (user_id, kind, title, body, link) values (o.owner, 'system', case when o.want then 'Stems are on' else 'Stems are off' end, coalesce(nullif(o.title, ''), 'Your song') || ': the change you confirmed has taken effect.', null);
end $$;
create or replace function public.stems_save(tk text, ttl text, hold text, yr int, pr text, trm text, fl jsonb, sc jsonb) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  if jsonb_typeof(coalesce(fl, '[]'::jsonb)) <> 'array' or jsonb_array_length(coalesce(fl, '[]'::jsonb)) > 12 then raise exception 'bad_files'; end if;
  insert into public.stem_offers (track_key, owner, title, holder, year, pro, terms, files, scan) values (tk, auth.uid(), left(coalesce(ttl, ''), 160), left(coalesce(hold, ''), 200), yr, left(coalesce(pr, ''), 200), left(coalesce(trm, ''), 4000), coalesce(fl, '[]'::jsonb), coalesce(sc, '{}'::jsonb))
  on conflict (track_key) do update set title = excluded.title, holder = excluded.holder, year = excluded.year, pro = excluded.pro, terms = excluded.terms, files = excluded.files, scan = excluded.scan;
end $$;
create or replace function public.stems_key_save(tk text, fid text, key text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  insert into public.stem_keys (file_id, track_key, k) values (fid, tk, key) on conflict (file_id) do update set k = excluded.k, track_key = excluded.track_key;
end $$;
-- ask to switch stems on or off (or change the price): a code goes to the artist's email; it takes effect 24 hours later.
-- Switching on needs the seller terms accepted; lcur/lamt are the Payment Link's own currency and amount (USD: the price)
drop function if exists public.stems_request(text, boolean, int, text);
create or replace function public.stems_request(tk text, on_ boolean, price int, link text, lcur text default 'usd', lamt int default null, accepted boolean default false) returns timestamptz language plpgsql security definer set search_path = public as $$
declare o record; code text := lpad((floor(random() * 1000000))::int::text, 6, '0'); mail text;
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  perform public.stems_settle(tk);
  select * into o from public.stem_offers where track_key = tk; if not found then raise exception 'no_stems'; end if;
  if o.changed_at is not null and o.changed_at + interval '24 hours' > now() then raise exception 'stems_cooldown' using hint = to_char((o.changed_at + interval '24 hours') at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'); end if;
  if o.want is not null and o.want_at + interval '24 hours' > now() then raise exception 'stems_pending' using hint = to_char((o.want_at + interval '24 hours') at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'); end if;
  if on_ and jsonb_array_length(o.files) = 0 then raise exception 'no_stems' using hint = 'Upload the stems first.'; end if;
  price := greatest(0, least(150000, coalesce(price, o.price_cents)));
  if on_ and price > 0 and (link is null or link !~ '^https://buy\.stripe\.com/[A-Za-z0-9_/-]+$') then raise exception 'needs_link' using hint = 'Add a Stripe Payment Link (https://buy.stripe.com/…) for this price.'; end if;
  if on_ and not coalesce(accepted, false) then raise exception 'seller_terms' using hint = 'Accept the seller terms first.'; end if;
  lcur := lower(coalesce(nullif(lcur, ''), 'usd')); if lcur !~ '^[a-z]{3}$' then raise exception 'bad_currency'; end if;
  if lcur = 'usd' then lamt := price; elsif on_ and price > 0 and coalesce(lamt, 0) <= 0 then raise exception 'needs_amount' using hint = 'Enter the amount shown on the Payment Link.'; end if;
  update public.stem_offers set want = on_, want_price = price, want_link = case when on_ then link else null end, want_cur = case when on_ then lcur end, want_amt = case when on_ then greatest(0, coalesce(lamt, price)) end,
    want_at = now(), confirm_hash = md5(code || ':' || tk || ':' || o.owner::text), confirmed = false,
    terms_version = case when on_ then '2026-12' else terms_version end, terms_accepted_at = case when on_ then now() else terms_accepted_at end,
    stripe_ok = case when on_ and price > 0 then null else true end where track_key = tk;
  select email into mail from auth.users where id = o.owner;
  insert into public.mail_out (to_user, to_email, subject, body) values (o.owner, mail, 'Confirm your stems change: ' || code,
    format('You asked to switch stems %s for “%s”%s. Enter this code in sapphirekeep to confirm: %s. The change takes effect 24 hours after you asked. If this wasn’t you, ignore this email and nothing changes.',
      case when on_ then 'on' else 'off' end, coalesce(nullif(o.title, ''), tk), case when on_ and price > 0 then format(' at %s USD (Payment Link: %s %s)', to_char(price / 100.0, 'FM999990.00'), to_char(coalesce(lamt, price) / 100.0, 'FM999999990.00'), upper(lcur)) else '' end, code)
    || case when on_ and price > 0 then ' When it takes effect, Sapphire locks this price: every buyer pays exactly this amount, and a new price needs a new code and another 24 hours.' else '' end);
  insert into public.user_notifications (user_id, kind, title, body) values (o.owner, 'system', 'Check your email', 'We sent a 6-digit code to confirm your stems change. It takes effect 24 hours after you asked.');
  return now() + interval '24 hours';
end $$;
create or replace function public.stems_confirm(tk text, code text) returns boolean language plpgsql security definer set search_path = public as $$
declare o record;
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  select * into o from public.stem_offers where track_key = tk; if not found or o.want is null then raise exception 'nothing_pending'; end if;
  if o.confirm_hash is distinct from md5(trim(coalesce(code, '')) || ':' || tk || ':' || o.owner::text) then raise exception 'bad_code'; end if;
  update public.stem_offers set confirmed = true where track_key = tk; perform public.stems_settle(tk); return true;
end $$;
-- the email check, from the server function that reads Stripe (service role only)
create or replace function public.svc_stems_stripe(tk text, ok boolean) returns void language sql security definer set search_path = public as $$ update public.stem_offers set stripe_ok = ok where track_key = tk and want is not null $$;
-- who may hear stems: VIP, Creator, VIP Creator, a Master with 1.9 million IQ, the artist and Devs
drop function if exists public.svc_stems_pending();
create or replace function public.svc_stems_pending() returns table (track_key text, want_link text, want_price int, want_cur text, want_amt int) language sql stable security definer set search_path = public as $$
  select track_key, want_link, want_price, coalesce(want_cur, 'usd'), coalesce(want_amt, want_price) from public.stem_offers where want and coalesce(want_price, 0) > 0 and stripe_ok is null and want_link is not null
$$;
create or replace function public.stems_entitled() returns boolean language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and (public.is_owner() or public.has_badge('critic') or coalesce((select iq from public.profiles where id = auth.uid()), 0) >= 1900000)
$$;
create or replace function public.stems_state(tk text) returns jsonb language plpgsql security definer set search_path = public as $$
declare o record; own boolean := public.is_owner(); lic record; lk record;
begin
  perform public.stems_settle(tk);
  select * into o from public.stem_offers where track_key = tk; if not found then return null; end if;
  if not o.enabled and not own then return jsonb_build_object('enabled', false); end if;
  select * into lic from public.stem_licenses where track_key = tk and buyer = auth.uid() order by id desc limit 1;
  select * into lk from public.stem_price_locks where id = o.lock_id;
  return jsonb_build_object('enabled', o.enabled,
    'lock', case when lk.id is null or not o.enabled then null else jsonb_build_object('v', lk.version, 'price_cents', lk.price_cents, 'currency', lk.currency, 'link_amount', lk.link_amount, 'fp', lk.fp, 'at', lk.locked_at) end, 'title', o.title, 'price_cents', o.price_cents, 'holder', o.holder, 'year', o.year, 'pro', o.pro, 'terms', o.terms, 'seller_code', o.seller_code,
    'files', (select coalesce(jsonb_agg(f - 'path'), '[]'::jsonb) from jsonb_array_elements(o.files) f), 'scan', o.scan, 'entitled', public.stems_entitled(),
    'license', case when lic.id is null then null else jsonb_build_object('code', lic.buyer_code, 'seller_code', lic.seller_code, 'at', lic.created_at, 'wm', lic.wm, 'sale_no', lic.sale_no, 'milestone', lic.milestone, 'lock_fp', lic.lock_fp, 'amount', lic.amount, 'currency', lic.currency, 'version', lic.license_version) end,
    'owner', case when own then jsonb_build_object('pay_link', o.pay_link, 'want', o.want, 'want_price', o.want_price, 'want_cur', o.want_cur, 'want_amt', o.want_amt, 'want_at', o.want_at, 'terms_accepted_at', o.terms_accepted_at,
      'holds', (select count(*) from public.stem_payment_holds h where h.track_key = tk and h.resolved_at is null),
      'locks', (select coalesce(jsonb_agg(jsonb_build_object('v', version, 'price_cents', price_cents, 'currency', currency, 'link_amount', link_amount, 'fp', fp, 'at', locked_at) order by version desc), '[]'::jsonb) from public.stem_price_locks where track_key = tk), 'confirmed', o.confirmed, 'stripe_ok', o.stripe_ok, 'changed_at', o.changed_at,
      'cooldown_until', case when o.changed_at is null then null else o.changed_at + interval '24 hours' end, 'files', o.files,
      'sales', (select count(*) from public.stem_licenses where track_key = tk)) end);
end $$;
-- the decryption key for one stem file: entitled listeners while stems are on; buyers of the license; the artist
create or replace function public.stems_key(fid text) returns text language plpgsql security definer set search_path = public as $$
declare k record; o record;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  select * into k from public.stem_keys where file_id = fid; if not found then raise exception 'no_stem'; end if;
  perform public.stems_settle(k.track_key); select * into o from public.stem_offers where track_key = k.track_key;
  if public.is_owner() or exists (select 1 from public.stem_licenses where track_key = k.track_key and buyer = auth.uid()) or (o.enabled and public.stems_entitled()) then return k.k; end if;
  raise exception 'stems_locked' using hint = 'Instrumental and a cappella are for VIP members and up (Masters at 1.9 million IQ).';
end $$;
-- start buying stems: a quote tied to the current price lock, held for 24 hours. Its id goes to Stripe as client_reference_id (stem_<id>)
create or replace function public.stems_buy(tk text) returns jsonb language plpgsql security definer set search_path = public as $$
declare o record; lk record; q record;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  if not public.can_post() then raise exception 'blocked'; end if;
  perform public.stems_settle(tk); select * into o from public.stem_offers where track_key = tk;
  if not found or not o.enabled or o.price_cents <= 0 or o.pay_link is null then raise exception 'not_for_sale'; end if;
  if o.owner = auth.uid() then raise exception 'own_stems'; end if;
  select * into lk from public.stem_price_locks where id = o.lock_id; if not found then raise exception 'not_for_sale'; end if;
  select * into q from public.stem_requests where track_key = tk and buyer = auth.uid() and status = 'started' and lock_id = lk.id and expires_at > now() order by created_at desc limit 1;
  if q.id is null then insert into public.stem_requests (track_key, buyer, lock_id, expires_at) values (tk, auth.uid(), lk.id, now() + interval '24 hours') returning * into q; end if;
  return jsonb_build_object('request', q.id, 'link', lk.pay_link, 'price_cents', lk.price_cents, 'currency', lk.currency, 'link_amount', lk.link_amount, 'expires_at', q.expires_at,
    'lock', jsonb_build_object('v', lk.version, 'fp', lk.fp, 'at', lk.locked_at));
end $$;
-- Stripe says it's paid (webhook, service role only). The amount must match the buyer's locked quote exactly, or the payment is
-- held: no license, both told, the artist asked to refund. Then the license, both codes (milestone sales end in 100, 200…),
-- notifications and both emails
create or replace function public.svc_stem_paid(rid uuid, sess text, amt int, cur text, mail text) returns bigint language plpgsql security definer set search_path = public as $$
declare q record; o record; lk record; bc text; lid bigint; bname text; amail text; wm bigint; n int; ms boolean;
begin
  select * into q from public.stem_requests where id = rid; if not found then return null; end if;
  if exists (select 1 from public.stem_licenses where request_id = rid or stripe_session = sess) then return (select id from public.stem_licenses where request_id = rid or stripe_session = sess limit 1); end if;
  if exists (select 1 from public.stem_payment_holds where stripe_session = sess) then return null; end if;
  select * into o from public.stem_offers where track_key = q.track_key;
  select * into lk from public.stem_price_locks where id = coalesce(q.lock_id, o.lock_id);
  select display_name into bname from public.profiles where id = q.buyer; select email into amail from auth.users where id = o.owner;
  if lk.id is null or lower(coalesce(cur, '')) <> lk.currency or amt is distinct from lk.link_amount then
    insert into public.stem_payment_holds (request_id, stripe_session, track_key, buyer, lock_id, paid_amount, paid_currency, want_amount, want_currency)
      values (rid, sess, q.track_key, q.buyer, lk.id, amt, lower(cur), lk.link_amount, lk.currency) on conflict (stripe_session) do nothing;
    update public.stem_requests set status = 'held' where id = rid;
    insert into public.user_notifications (user_id, kind, title, body, link) values
      (q.buyer, 'system', 'Payment held: it didn’t match the locked price', format('Stripe reported %s %s for “%s”, but the locked price is %s %s. No license was issued; the artist has been asked to refund you.', to_char(coalesce(amt, 0) / 100.0, 'FM999999990.00'), upper(coalesce(cur, '?')), o.title, to_char(coalesce(lk.link_amount, 0) / 100.0, 'FM999999990.00'), upper(coalesce(lk.currency, 'usd'))), null),
      (o.owner, 'system', 'A stems payment needs a refund', format('%s paid %s %s for “%s”, which doesn’t match the locked price (%s %s). No license was issued. Please refund it in Stripe.', coalesce(bname, 'A listener'), to_char(coalesce(amt, 0) / 100.0, 'FM999999990.00'), upper(coalesce(cur, '?')), o.title, to_char(coalesce(lk.link_amount, 0) / 100.0, 'FM999999990.00'), upper(coalesce(lk.currency, 'usd'))), '#/dev/stems');
    insert into public.mail_out (to_user, to_email, subject, body) values
      (q.buyer, mail, 'Your stems payment is on hold', format('Stripe reported a payment of %s %s for the stems of “%s”, which doesn’t match the price Sapphire locked (%s %s). No license was issued and the artist has been asked to refund you. If the refund doesn’t arrive, you can dispute the charge with your card issuer.', to_char(coalesce(amt, 0) / 100.0, 'FM999999990.00'), upper(coalesce(cur, '?')), o.title, to_char(coalesce(lk.link_amount, 0) / 100.0, 'FM999999990.00'), upper(coalesce(lk.currency, 'usd')))),
      (o.owner, amail, 'Refund needed: stems payment didn’t match the lock', format('%s paid %s %s for the stems of “%s”, but the locked price is %s %s. No license was issued. Please refund the payment in your Stripe Dashboard (session %s) and check the Payment Link.', coalesce(bname, 'A listener'), to_char(coalesce(amt, 0) / 100.0, 'FM999999990.00'), upper(coalesce(cur, '?')), o.title, to_char(coalesce(lk.link_amount, 0) / 100.0, 'FM999999990.00'), upper(coalesce(lk.currency, 'usd')), sess));
    perform public.dev_notify('stems', 'Stems payment held', format('%s paid %s %s for %s; the lock says %s %s.', coalesce(bname, 'A listener'), coalesce(amt, 0), coalesce(cur, '?'), o.title, lk.link_amount, lk.currency), rid::text);
    return null;
  end if;
  perform pg_advisory_xact_lock(hashtext('stemcode:' || o.owner::text));
  select count(*) + 1 into n from public.stem_licenses where seller = o.owner; ms := n >= 100 and n % 100 = 0;
  bc := public.stem_code(o.owner, n); wm := nextval('public.stem_wm_seq');
  insert into public.stem_licenses (track_key, title, buyer, seller, buyer_code, seller_code, request_id, stripe_session, amount, currency, email, holder, year, pro, terms, wm, lock_id, lock_fp, sale_no, milestone, license_version)
    values (q.track_key, o.title, q.buyer, o.owner, bc, coalesce(o.seller_code, public.stem_code(o.owner)), rid, sess, amt, cur, mail, o.holder, o.year, o.pro, o.terms, wm, lk.id, lk.fp, n, ms, '2026-12') returning id into lid;
  update public.stem_requests set status = 'paid' where id = rid;
  insert into public.user_notifications (user_id, kind, title, body, link) values
    (q.buyer, 'system', case when ms then format('Your stems license · sale No. %s', n) else 'Your stems license' end, format('“%s” stems are yours to use under the artist’s license. Your license number: %s.%s Keep it: it’s written into the files you download.', o.title, bc, case when ms then format(' You’re the artist’s %sth stems buyer, so your number ends in %s.', n, n) else '' end), '#/stems/' || q.track_key),
    (o.owner, 'system', case when ms then format('Milestone: stems sale No. %s', n) else 'Stems sold' end, format('%s bought the stems for “%s” (license %s…%s, %s %s).', coalesce(bname, 'A listener'), o.title, left(bc, 6), case when ms then n::text else '' end, to_char(coalesce(amt, 0) / 100.0, 'FM999999990.00'), upper(coalesce(cur, 'usd'))), '#/dev/stems');
  insert into public.mail_out (to_user, to_email, subject, body) values
    (q.buyer, mail, 'Your stems license for ' || o.title, format('Thank you. Your purchase of the stems for “%s” is complete.%s License number: %s (bought %s; price lock %s, fingerprint %s…). What you may do: %s The full license (version 2026-12) is in LICENSE.txt with your download; removing the license information or marks from the files can be unlawful (17 U.S.C. § 1202). %s',
       o.title, case when ms then format(' You’re the artist’s %sth stems buyer.', n) else '' end, bc, to_char(now() at time zone 'utc', 'Mon DD, YYYY'), lk.version, left(lk.fp, 12), coalesce(nullif(o.terms, ''), 'personal, non-commercial use.'),
       'Payment: the artist sold these stems and Stripe processed the payment; sapphirekeep never holds your money. Billing errors are for Stripe or your card issuer to correct, and this doesn’t limit your legal rights (in the U.S., the Fair Credit Billing Act covers credit card billing errors).')),
    (o.owner, amail, case when ms then format('Milestone: stems sale No. %s · ', n) else 'Stems sold: ' end || o.title, format('%s bought the stems for “%s” on %s. Their license number starts %s%s. Amount: %s %s (price lock %s).', coalesce(bname, 'A listener'), o.title, to_char(now() at time zone 'utc', 'Mon DD, YYYY'), left(bc, 6), case when ms then format(' and ends in %s: your %sth sale', n, n) else '' end, to_char(coalesce(amt, 0) / 100.0, 'FM999999990.00'), upper(coalesce(cur, 'usd')), lk.version));
  perform public.dev_notify('order', case when ms then format('Stems sale No. %s', n) else 'Stems sold' end, format('%s bought the stems for %s (license %s…).', coalesce(bname, 'A listener'), o.title, left(bc, 6)), lid::text);
  return lid;
end $$;
create or replace function public.stems_my_licenses() returns setof public.stem_licenses language sql stable security definer set search_path = public as $$ select * from public.stem_licenses where buyer = auth.uid() order by id desc $$;
drop function if exists public.stems_sales(text);
create or replace function public.stems_sales(tk text) returns table (id bigint, buyer_name text, buyer_code text, amount int, currency text, created_at timestamptz, wm bigint, sale_no int, milestone boolean) language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  return query select l.id, p.display_name, l.buyer_code, l.amount, l.currency, l.created_at, l.wm, l.sale_no, l.milestone from public.stem_licenses l left join public.profiles p on p.id = l.buyer where l.track_key = tk order by l.id desc;
end $$;
-- the song's mark secret (artist only; made once, never changed)
create or replace function public.stems_mark_secret(tk text) returns text language plpgsql security definer set search_path = public as $$
declare sec text;
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  select secret into sec from public.stem_marks where track_key = tk;
  if sec is null then sec := encode(sha256(convert_to(gen_random_uuid()::text || gen_random_uuid()::text || clock_timestamp()::text || random()::text, 'UTF8')), 'hex');
    insert into public.stem_marks (track_key, secret) values (tk, sec) on conflict (track_key) do nothing; select secret into sec from public.stem_marks where track_key = tk; end if;
  return sec;
end $$;
-- a buyer's own mark key, derived from the secret and their license number (they never see the secret)
create or replace function public.stems_mark_key(tk text) returns jsonb language plpgsql security definer set search_path = public as $$
declare lic record; sec text;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  select * into lic from public.stem_licenses where track_key = tk and buyer = auth.uid() order by id desc limit 1; if not found then raise exception 'no_license'; end if;
  select secret into sec from public.stem_marks where track_key = tk; if sec is null then raise exception 'no_mark'; end if;
  return jsonb_build_object('base', encode(sha256(convert_to(sec || ':license:' || lic.buyer_code || ':' || sec, 'UTF8')), 'hex'), 'code', lic.buyer_code, 'wm', lic.wm);
end $$;
-- the artist found a license's mark in a file somewhere: flag that license holder
create or replace function public.stems_flag(w bigint, ctx text) returns jsonb language plpgsql security definer set search_path = public as $$
declare lic record;
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  select * into lic from public.stem_licenses where wm = w; if not found then return jsonb_build_object('known', false); end if;
  insert into public.stem_flags (wm, track_key, reporter, context, note) values (w, lic.track_key, auth.uid(), left(coalesce(ctx, ''), 120), 'found by the artist');
  update public.profiles set resale_flags = resale_flags + 1 where id = lic.buyer;
  insert into public.user_notifications (user_id, kind, title, body) values (lic.buyer, 'system', 'About your stems license', format('The artist found the hidden mark from your license %s (“%s”) in a file shared outside your license (%s). If this wasn’t you, reply through the app.', lic.buyer_code, lic.title, left(coalesce(ctx, 'a shared file'), 120)));
  perform public.dev_notify('stems', 'Stems license flagged by the artist', format('License %s… (“%s”): %s', left(lic.buyer_code, 6), lic.title, left(coalesce(ctx, ''), 120)), w::text);
  return jsonb_build_object('known', true, 'code', lic.buyer_code, 'title', lic.title);
end $$;
create or replace function public.stems_holds(tk text) returns setof public.stem_payment_holds language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  return query select * from public.stem_payment_holds where track_key = tk order by id desc;
end $$;
-- resale guard: a sold stem's hidden license number turned up in someone's upload
create or replace function public.stem_report(w bigint, ctx text) returns jsonb language plpgsql security definer set search_path = public as $$
declare lic record; mine boolean;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  select * into lic from public.stem_licenses where wm = w; if not found then return jsonb_build_object('known', false); end if;
  mine := lic.buyer = auth.uid() or lic.seller = auth.uid();
  insert into public.stem_flags (wm, track_key, reporter, context, note) values (w, lic.track_key, auth.uid(), left(coalesce(ctx, ''), 80), case when mine then 'own copy' else 'someone else’s licensed stems' end);
  if not mine then
    update public.profiles set resale_flags = resale_flags + 1 where id = auth.uid();
    update public.profiles set resale_flags = resale_flags + 1 where id = lic.buyer;
    perform public.dev_notify('stems', 'Possible stems resale', format('Stems licensed to license %s… (“%s”) were uploaded by someone else (%s).', left(lic.buyer_code, 6), lic.title, left(coalesce(ctx, 'an upload'), 80)), w::text);
  end if;
  return jsonb_build_object('known', true, 'mine', mine, 'title', lic.title);
end $$;
-- an upload matched sold stems by fingerprint (the hidden marks need the artist's keys, so uploads are checked this way)
create or replace function public.stem_print_flag(tk text, ctx text) returns jsonb language plpgsql security definer set search_path = public as $$
declare mine boolean := public.is_owner(); o record;
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  select * into o from public.stem_offers where track_key = tk; if not found then return jsonb_build_object('known', false); end if;
  if (select count(*) from public.stem_flags where reporter = auth.uid() and created_at > now() - interval '1 day') >= 20 then return jsonb_build_object('known', true, 'mine', mine); end if;
  insert into public.stem_flags (wm, track_key, reporter, context, note) values (null, tk, auth.uid(), left(coalesce(ctx, ''), 80), case when mine then 'own copy' else 'matching stems uploaded by someone else' end);
  if not mine then
    update public.profiles set resale_flags = resale_flags + 1 where id = auth.uid();
    perform public.dev_notify('stems', 'Stems uploaded by someone else', format('Audio matching the stems of “%s” was uploaded by someone else (%s).', o.title, left(coalesce(ctx, 'an upload'), 80)), tk);
  end if;
  return jsonb_build_object('known', true, 'mine', mine, 'title', o.title);
end $$;
create or replace function public.stems_prints_save(tk text, hs int[]) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  delete from public.stem_prints where track_key = tk; insert into public.stem_prints (track_key, h) select tk, x from unnest(hs[1:4000]) x on conflict do nothing;
end $$;
create or replace function public.stem_match(hs int[]) returns text language sql stable security definer set search_path = public as $$
  select track_key from public.stem_prints where h = any(hs[1:4000]) group by track_key having count(*) >= greatest(12, least(array_length(hs, 1), 4000) * 0.25) order by count(*) desc limit 1
$$;
-- the mail queue, for the server function that sends email (service role only)
create or replace function public.svc_mail_next(lim int) returns setof public.mail_out language sql security definer set search_path = public as $$ select * from public.mail_out where sent_at is null and error is null and to_email is not null order by id limit least(coalesce(lim, 20), 50) $$;
create or replace function public.svc_mail_done(mid bigint, err text) returns void language sql security definer set search_path = public as $$ update public.mail_out set sent_at = case when err is null then now() end, error = err where id = mid $$;
-- ---------- release countdowns: "Notify me", and followers hear when it drops ----------
create table if not exists public.release_schedule (release_id text primary key check (char_length(release_id) between 1 and 120), title text not null default '' check (char_length(title) <= 160), release_at timestamptz not null, sent boolean not null default false);
create table if not exists public.release_reminders (user_id uuid not null default auth.uid() references auth.users on delete cascade, release_id text not null check (char_length(release_id) between 1 and 120), title text not null default '' check (char_length(title) <= 160), release_at timestamptz not null, sent boolean not null default false, created_at timestamptz not null default now(), primary key (user_id, release_id));
alter table public.release_schedule enable row level security; alter table public.release_reminders enable row level security;
drop policy if exists "own reminders" on public.release_reminders; create policy "own reminders" on public.release_reminders for select using (user_id = auth.uid());
create or replace function public.remind_release(rid text, ttl text, at timestamptz) returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'signin'; end if;
  if at is null or at < now() - interval '1 day' or at > now() + interval '400 days' then raise exception 'bad_time'; end if;
  insert into public.release_reminders (user_id, release_id, title, release_at) values (auth.uid(), left(rid, 120), left(coalesce(ttl, ''), 160), coalesce((select release_at from public.release_schedule where release_id = rid), at))
    on conflict (user_id, release_id) do update set title = excluded.title, release_at = excluded.release_at, sent = false;
end $$;
create or replace function public.schedule_release(rid text, ttl text, at timestamptz) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'owner_only'; end if;
  insert into public.release_schedule (release_id, title, release_at) values (left(rid, 120), left(coalesce(ttl, ''), 160), at) on conflict (release_id) do update set title = excluded.title, release_at = excluded.release_at, sent = case when excluded.release_at > now() then false else public.release_schedule.sent end;
  update public.release_reminders set release_at = at where release_id = rid and not sent;
end $$;
-- anyone's visit after a drop sends the notifications, once
create or replace function public.release_drops() returns int language plpgsql security definer set search_path = public as $$
declare n int := 0; m int; s record;
begin
  for s in select * from public.release_schedule where not sent and release_at <= now() for update skip locked loop
    insert into public.user_notifications (user_id, kind, title, body, link)
      select distinct f.follower, 'release', left(s.title || ' is out now', 120), 'New music from the artist you follow.', '#/p/' || s.release_id from public.follows f join public.owners o on o.user_id = f.followee
      where not exists (select 1 from public.release_reminders r where r.user_id = f.follower and r.release_id = s.release_id);
    get diagnostics m = row_count; n := n + m; update public.release_schedule set sent = true where release_id = s.release_id;
  end loop;
  with due as (update public.release_reminders set sent = true where not sent and release_at <= now() returning user_id, release_id, title)
    insert into public.user_notifications (user_id, kind, title, body, link) select user_id, 'release', left(title || ' is out now', 120), 'The release you asked about just dropped.', '#/p/' || release_id from due;
  get diagnostics m = row_count; return n + m;
end $$;

insert into public.sk_migrations (version, name) values ('0006', 'v3_19_1') on conflict (version) do nothing;
