-- ВРЕМЯ: PostgreSQL reference schema for the MVP.
-- This migration defines the data model only. It is not connected to a running API yet.
create extension if not exists pgcrypto;

create type public.profile_status as enum ('active','restricted','blocked');
create type public.service_mode as enum ('time','money','mixed');
create type public.deal_status as enum ('draft','requested','accepted','in_progress','awaiting_confirmation','completed','disputed','cancelled');
create type public.ledger_entry_side as enum ('debit','credit');
create type public.dispute_status as enum ('open','reviewing','resolved','appealed','closed');

create table public.users (
  id uuid primary key default gen_random_uuid(),
  auth_provider text not null,
  auth_subject text not null,
  email text,
  phone text,
  created_at timestamptz not null default now(),
  unique (auth_provider, auth_subject),
  check (email is not null or phone is not null)
);

create table public.profiles (
  id uuid primary key references public.users(id) on delete cascade,
  display_name text not null check (char_length(display_name) between 2 and 80),
  city text,
  district text,
  avatar_url text,
  bio text check (char_length(bio) <= 1200),
  status public.profile_status not null default 'active',
  identity_verified_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.services (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references public.profiles(id),
  title text not null check (char_length(title) between 4 and 120),
  description text not null check (char_length(description) between 10 and 3000),
  category text not null,
  service_mode public.service_mode not null,
  money_amount_minor bigint check (money_amount_minor is null or money_amount_minor > 0),
  time_amount_minutes integer check (time_amount_minutes is null or time_amount_minutes > 0),
  currency char(3) not null default 'RUB',
  delivery_mode text not null default 'in_person' check (delivery_mode in ('in_person','online','both')),
  city text,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (
    (service_mode = 'time' and time_amount_minutes is not null and money_amount_minor is null) or
    (service_mode = 'money' and money_amount_minor is not null and time_amount_minutes is null) or
    (service_mode = 'mixed' and money_amount_minor is not null and time_amount_minutes is not null)
  )
);
create index services_active_category_idx on public.services(category, created_at desc) where is_active;
create index services_owner_idx on public.services(owner_id, created_at desc);

create table public.deals (
  id uuid primary key default gen_random_uuid(),
  service_id uuid not null references public.services(id),
  requester_id uuid not null references public.profiles(id),
  provider_id uuid not null references public.profiles(id),
  status public.deal_status not null default 'requested',
  agreed_description text not null,
  agreed_minutes integer check (agreed_minutes is null or agreed_minutes > 0),
  money_amount_minor bigint check (money_amount_minor is null or money_amount_minor > 0),
  currency char(3) not null default 'RUB',
  accepted_at timestamptz,
  started_at timestamptz,
  submitted_at timestamptz,
  completed_at timestamptz,
  cancelled_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (requester_id <> provider_id)
);
create index deals_requester_idx on public.deals(requester_id, created_at desc);
create index deals_provider_idx on public.deals(provider_id, created_at desc);

-- TIME is recorded as minutes. 60 confirmed minutes = 1 TIME.
-- No RUB balance is stored in this ledger. Money is processed by an external PSP.
create table public.time_accounts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid unique references public.profiles(id),
  account_code text unique,
  account_type text not null check (account_type in ('user','system')),
  created_at timestamptz not null default now(),
  check ((account_type = 'user' and user_id is not null and account_code is null) or
         (account_type = 'system' and user_id is null and account_code is not null))
);

create table public.time_transactions (
  id uuid primary key default gen_random_uuid(),
  deal_id uuid references public.deals(id),
  idempotency_key text not null unique,
  reason text not null check (reason in ('deal_settlement','gift','adjustment','reversal','opening_grant')),
  description text not null,
  created_by uuid references public.profiles(id),
  created_at timestamptz not null default now()
);

create table public.time_ledger_entries (
  id uuid primary key default gen_random_uuid(),
  transaction_id uuid not null references public.time_transactions(id),
  account_id uuid not null references public.time_accounts(id),
  side public.ledger_entry_side not null,
  amount_minutes bigint not null check (amount_minutes > 0),
  created_at timestamptz not null default now()
);
create index time_ledger_account_idx on public.time_ledger_entries(account_id, created_at desc);
create index time_ledger_transaction_idx on public.time_ledger_entries(transaction_id);

-- Entries are append-only. Corrections must be new reversing transactions.
create function public.reject_ledger_mutation() returns trigger language plpgsql as $$
begin
  raise exception 'TIME ledger entries are immutable; post a reversal instead';
end;
$$;
create trigger time_ledger_no_update before update or delete on public.time_ledger_entries
for each row execute function public.reject_ledger_mutation();

create table public.messages (
  id uuid primary key default gen_random_uuid(),
  deal_id uuid not null references public.deals(id),
  sender_id uuid not null references public.profiles(id),
  body text not null check (char_length(body) between 1 and 5000),
  created_at timestamptz not null default now(),
  read_at timestamptz
);
create index messages_deal_idx on public.messages(deal_id, created_at);

create table public.reviews (
  id uuid primary key default gen_random_uuid(),
  deal_id uuid not null unique references public.deals(id),
  author_id uuid not null references public.profiles(id),
  subject_id uuid not null references public.profiles(id),
  rating smallint not null check (rating between 1 and 5),
  comment text check (char_length(comment) <= 1500),
  created_at timestamptz not null default now(),
  check (author_id <> subject_id)
);

create table public.disputes (
  id uuid primary key default gen_random_uuid(),
  deal_id uuid not null unique references public.deals(id),
  opened_by uuid not null references public.profiles(id),
  status public.dispute_status not null default 'open',
  reason text not null check (char_length(reason) between 10 and 2000),
  resolution text,
  resolved_by uuid references public.profiles(id),
  resolved_at timestamptz,
  created_at timestamptz not null default now()
);

-- Production requirements before launch:
-- 1) Enable RLS on every user-facing table and add participant/owner policies.
-- 2) Post ledger transactions only through a SECURITY DEFINER settlement function
--    that locks accounts, checks available balance, enforces zero-sum postings,
--    and is idempotent on idempotency_key.
-- 3) Never let clients write ledger rows directly.
-- 4) Use a licensed payment service provider for RUB payments; do not store card data.
