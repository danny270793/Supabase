-- The exam or certification code of a certification, such as DP-100.
--
-- Nullable and additive: every existing row keeps NULL, which means "no code". The Flutter app
-- ignores the column and keeps working. The iOS app writes it on every save.

alter table public.cert_certifications
  add column if not exists "code" text
    check ("code" is null or length(btrim("code")) > 0);
