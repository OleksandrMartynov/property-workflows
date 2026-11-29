#!/usr/bin/env bash
# Гонка «запуск ↔ збереження версії» на справжньому Postgres (відгук викладача до WS6, пункт 1; ADR 0006).
# PGlite у тестах має одне з'єднання, тож відкриту транзакцію з другої сесії там не відтворити; тут — дві сесії psql
# до одноразової бази db-check (`supabase db start`, порт 54322).
#
# Що доводимо (ADR 0006, «Збереження версії»):
#   1. Поки запуск (launch_run) не завершив транзакцію, збереження нової версії того самого шаблону (save_template_version,
#      `for update`) ЧЕКАЄ: з lock_timeout = 1s воно падає з «lock timeout», а не проходить.
#   2. Другий запуск того самого шаблону НЕ чекає (обидва беруть `for share`) — проходить у межах lock_timeout.
#   3. Коли перший запуск завершився, збереження більше не впирається в блокування.
# Користувачів Auth створюємо тут (сид їх не має); дані — синтетичні, база одноразова.
set -euo pipefail

DB="${DB_URL:-postgresql://postgres:postgres@127.0.0.1:54322/postgres}"
TEMPLATE=10000000-0000-0000-0000-000000000001 # «Tenant move-in» з міграції 20261019174350_run_launch.sql
ADMIN=e0000000-0000-0000-0000-00000000a0a1
TMP="$(mktemp -d)"
AS_ADMIN="set local role authenticated; select set_config('request.jwt.claims', '{\"sub\":\"$ADMIN\",\"role\":\"authenticated\"}', true);"

fail() { echo "::error title=launch-lock-race::$1"; exit 1; }
q() { psql "$DB" -X -q -v ON_ERROR_STOP=1 "$@"; }

q <<SQL
insert into auth.users (id, email) values ('$ADMIN', 'race.admin@example.test') on conflict (id) do nothing;
update public.profiles set role = 'admin' where id = '$ADMIN';
SQL
[ "$(q -tA -c "select current_version is not null from public.templates where id = '$TEMPLATE'")" = "t" ] ||
  fail "Шаблон $TEMPLATE без поточної версії — запускати нічого."

# Сесія 1: запуск у відкритій транзакції; тримає рядок шаблону `for share`, доки не мине pg_sleep.
q > "$TMP/s1.log" 2>&1 <<SQL &
begin;
$AS_ADMIN
select public.launch_run('$TEMPLATE', 'Race check, session 1', '{}'::jsonb);
select pg_sleep(6);
commit;
SQL
S1=$!

# Чекаємо, доки сесія 1 дійде до pg_sleep, тобто launch_run уже виконано й транзакція відкрита.
for _ in $(seq 1 50); do
  [ "$(q -tA -c "select count(*) from pg_stat_activity where state = 'active' and query like 'select pg_sleep(6)%'")" = "1" ] && break
  sleep 0.2
done
[ "$(q -tA -c "select count(*) from pg_stat_activity where state = 'active' and query like 'select pg_sleep(6)%'")" = "1" ] ||
  { cat "$TMP/s1.log"; fail "Сесія 1 не дійшла до відкритої транзакції запуску."; }

# 2. Другий запуск не чекає.
q > "$TMP/s2.log" 2>&1 <<SQL || { cat "$TMP/s2.log"; fail "Другий запуск чекав на перший або впав — запуски мають іти паралельно (for share)."; }
set lock_timeout = '1s';
begin;
$AS_ADMIN
select public.launch_run('$TEMPLATE', 'Race check, session 2', '{}'::jsonb);
commit;
SQL
echo "OK: другий запуск не чекав на відкритий перший."

# 1. Збереження версії чекає на відкритий запуск.
psql "$DB" -X -q > "$TMP/s3.log" 2>&1 <<SQL || true
set lock_timeout = '1s';
begin;
$AS_ADMIN
select public.save_template_version('$TEMPLATE');
rollback;
SQL
grep -q "lock timeout" "$TMP/s3.log" ||
  { cat "$TMP/s3.log"; fail "Збереження версії не чекало на відкритий запуск — поточна версія могла б змінитись посеред запуску."; }
echo "OK: збереження версії чекає, поки запуск не завершить транзакцію."

wait "$S1" || { cat "$TMP/s1.log"; fail "Сесія 1 (запуск) впала."; }

# 3. Після завершення запуску збереження вже не впирається в блокування (інша відмова, наприклад «немає змін», — норма).
psql "$DB" -X -q > "$TMP/s4.log" 2>&1 <<SQL || true
set lock_timeout = '1s';
begin;
$AS_ADMIN
select public.save_template_version('$TEMPLATE');
rollback;
SQL
if grep -q "lock timeout" "$TMP/s4.log"; then cat "$TMP/s4.log"; fail "Збереження чекає й після завершення запуску."; fi
echo "OK: після завершення запуску збереження не чекає."
