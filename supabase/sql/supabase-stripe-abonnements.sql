-- 46. Abonnements vendeurs payés avec Stripe (Pro, Max, Ultra)
-- Le paiement se fait sur les pages Stripe ; Stripe prévient Orleoo (fonction serveur « orleoo-stripe »,
-- signature vérifiée), qui appelle stripe_apply() pour mettre l'abonnement à jour.
-- Les identifiants Stripe restent dans une table privée : la table « subscriptions » est lisible par tous (badges).

create table if not exists public.stripe_customers (
  customer_id text primary key,
  user_id uuid unique references auth.users(id) on delete set null,
  subscription_id text,
  status text,
  plan text,
  period_start timestamptz,
  period_end timestamptz,
  cancel_at_end boolean not null default false,
  updated_at timestamptz not null default now()
);
alter table public.stripe_customers enable row level security;          -- aucune règle : réservé au serveur
revoke all on public.stripe_customers from anon, authenticated;

-- Applique l'état connu d'un client Stripe à l'abonnement Orleoo du membre
create or replace function public.stripe_sync(p_customer text)
returns void language plpgsql security definer set search_path = public as $$
declare c record;
begin
  select * into c from public.stripe_customers where customer_id = p_customer;
  if c is null or c.user_id is null or c.status is null then return; end if;
  if c.status in ('active','trialing','past_due') and c.plan in ('pro','max','ultra') then
    insert into public.subscriptions (user_id, plan, current_period_start, current_period_end, cancel_at_period_end, demo, updated_at)
      values (c.user_id, c.plan, coalesce(c.period_start, now()), coalesce(c.period_end, now() + interval '30 days'), c.cancel_at_end, false, now())
    on conflict (user_id) do update set plan = excluded.plan, current_period_start = excluded.current_period_start,
      current_period_end = excluded.current_period_end, cancel_at_period_end = excluded.cancel_at_period_end, demo = false, updated_at = now();
  elsif c.status in ('canceled','unpaid','incomplete_expired') then
    delete from public.subscriptions where user_id = c.user_id and demo = false;
  end if;
  perform public.apply_plan_limits(c.user_id);
end $$;

-- Appelée par la fonction serveur, avec ce que contient l'alerte Stripe (dans n'importe quel ordre)
create or replace function public.stripe_apply(p_customer text, p_user uuid, p_subscription text, p_status text, p_plan text,
  p_period_start timestamptz, p_period_end timestamptz, p_cancel_at_end boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_customer is null or p_customer !~ '^cus_[A-Za-z0-9]+$' then raise exception 'Client Stripe invalide'; end if;
  if p_plan is not null and p_plan not in ('pro','max','ultra') then p_plan := null; end if;
  insert into public.stripe_customers as s (customer_id, user_id, subscription_id, status, plan, period_start, period_end, cancel_at_end, updated_at)
    values (p_customer, p_user, p_subscription, p_status, p_plan, p_period_start, p_period_end, coalesce(p_cancel_at_end, false), now())
  on conflict (customer_id) do update set
    user_id = coalesce(s.user_id, excluded.user_id),            -- le lien membre ↔ client ne change jamais une fois posé
    subscription_id = coalesce(excluded.subscription_id, s.subscription_id),
    status = coalesce(excluded.status, s.status),
    plan = coalesce(excluded.plan, s.plan),
    period_start = coalesce(excluded.period_start, s.period_start),
    period_end = coalesce(excluded.period_end, s.period_end),
    cancel_at_end = case when excluded.status is not null then excluded.cancel_at_end else s.cancel_at_end end,
    updated_at = now();
  perform public.stripe_sync(p_customer);
end $$;
revoke execute on function public.stripe_apply(text,uuid,text,text,text,timestamptz,timestamptz,boolean) from public, anon, authenticated;
revoke execute on function public.stripe_sync(text) from public, anon, authenticated;
grant execute on function public.stripe_apply(text,uuid,text,text,text,timestamptz,timestamptz,boolean) to service_role;

-- Un abonnement payé se gère sur l'espace Stripe : les boutons de démo ne doivent pas le modifier
create or replace function public.cancel_subscription()
returns void language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.subscriptions where user_id = auth.uid() and demo = false) then
    raise exception 'Ton abonnement se gère depuis l’espace de paiement sécurisé (bouton « Gérer mon abonnement »)';
  end if;
  update public.subscriptions set cancel_at_period_end = true, updated_at = now() where user_id = auth.uid();
  if not found then raise exception 'Aucun abonnement en cours'; end if;
end $$;

create or replace function public.resume_subscription()
returns void language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.subscriptions where user_id = auth.uid() and demo = false) then
    raise exception 'Ton abonnement se gère depuis l’espace de paiement sécurisé (bouton « Gérer mon abonnement »)';
  end if;
  update public.subscriptions set cancel_at_period_end = false, updated_at = now()
   where user_id = auth.uid() and current_period_end > now();
  if not found then raise exception 'Aucun abonnement à reprendre'; end if;
end $$;

create or replace function public.subscribe_demo(p_plan text)
returns void language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); s record;
begin
  if me is null then raise exception 'Connexion requise'; end if;
  if p_plan not in ('pro','max','ultra') then raise exception 'Formule inconnue'; end if;
  perform public.settle_subscriptions();
  select * into s from public.subscriptions where user_id = me for update;
  if s is not null and s.demo = false then raise exception 'Ton abonnement se gère depuis l’espace de paiement sécurisé'; end if;
  if s is null then
    insert into public.subscriptions (user_id, plan) values (me, p_plan);
  else
    update public.subscriptions set plan = p_plan, cancel_at_period_end = false, updated_at = now() where user_id = me;
  end if;
  perform public.apply_plan_limits(me);
end $$;
