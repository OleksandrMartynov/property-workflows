#!/usr/bin/env bash
# Гонка «запуск ↔ збереження версії» на справжньому Postgres (відгук викладача до WS6, пункт 1; ADR 0006).
# PGlite у тестах має одне з'єднання, тож відкриту транзакцію з другої сесії там не відтворити; тут — дві сесії psql
# до одноразової бази db-check (`supabase db start`). Адреса бази — зі змінної DB_URL (у CI — з `supabase status`).
#
# Що доводимо (ADR 0006, «Збереження версії»):
#   1. Поки запуск (launch_run) не завершив транзакцію, збереження нової версії того самого шаблону (save_template_version,
#      `for update`) ЧЕКАЄ: з lock_timeout = 1s воно падає з «lock timeout», а не проходить.
#   2. Другий запуск того самого шаблону НЕ чекає (обидва беруть `for share`) — проходить у межах lock_timeout.
#   3. Коли перший запуск завершився, збереження більше не впирається в блокування.
# Транзакцію сесії 1 закриває сам скрипт (commit через FIFO) лише після перевірок 1 і 2 — без розрахунку на час.
# Користувачів Auth створюємо тут (сид їх не має); дані — синтетичні, база одноразова.
set -euo pipefail

DB="${DB_URL:?Задайте DB_URL — рядок підключення до одноразової бази (у CI: supabase status -o env)}"
TEMPLATE=10000000-0000-0000-0000-000000000001 # «Tenant move-in» з міграції 20261019174350_run_launch.sql
ADMIN=e0000000-0000-0000-0000-00000000a0a1
TMP="$(mktemp -d)"
AS_ADMIN="set local role authenticated; select set_config('request.jwt.claims', '{\"sub\":\"$ADMIN\",\"role\":\"authenticated\"}', true);"
S1=""

cleanup() {
  exec 3>&- 2>/dev/null || true
  if [ -n "$S1" ]; then kill "$S1" 2>/dev/null || true; fi
  rm -rf "$TMP"
}
trap cleanup EXIT
fail() { echo "::error title=launch-lock-race::$1"; exit 1; }
q() { psql "$DB" -X -q -v ON_ERROR_STOP=1 "$@"; }

q <<SQL
insert into auth.users (id, email) values ('$ADMIN', 'race.admin@example.test') on conflict (id) do nothing;
update public.profiles set role = 'admin' where id = '$ADMIN';
SQL
[ "$(q -tA -c "select current_version is not null from public.templates where id = '$TEMPLATE'")" = "t" ] ||
  fail "Шаблон $TEMPLATE без поточної версії — запускати нічого."

# Сесія 1 читає команди з FIFO: запуск у відкритій транзакції, commit — лише коли скрипт його надішле.
# idle_in_transaction_session_timeout — запобіжник: якщо скрипт зависне, Postgres сам закриє сесію.
mkfifo "$TMP/s1.in"
psql "$DB" -X -q -tA -v ON_ERROR_STOP=1 < "$TMP/s1.in" > "$TMP/s1.log" 2>&1 &
S1=$!
exec 3> "$TMP/s1.in"
cat >&3 <<SQL
set idle_in_transaction_session_timeout = '60s';
begin;
$AS_ADMIN
select public.launch_run('$TEMPLATE', 'Race check, session 1', '{}'::jsonb) is not null;
select 'S1_READY';
SQL

for _ in $(seq 1 100); do
  grep -q '^S1_READY$' "$TMP/s1.log" && break
  kill -0 "$S1" 2>/dev/null || break
  sleep 0.2
done
grep -q '^S1_READY$' "$TMP/s1.log" || { cat "$TMP/s1.log"; fail "Сесія 1 не відкрила транзакцію із запуском."; }

# 2. Другий запуск не чекає.
q > "$TMP/s2.log" 2>&1 <<SQL || { cat "$TMP/s2.log"; fail "Другий запуск чекав на перший або впав — запуски мають іти паралельно (for share)."; }
set lock_timeout = '1s';
begin;
$AS_ADMIN
select public.launch_run('$TEMPLATE', 'Race check, session 2', '{}'::jsonb);
commit;
SQL
echo "OK: другий запуск не чекав на відкритий перший."

# 1. Збереження версії чекає на відкритий запуск: очікувана відмова — саме «lock timeout».
set +e
q > "$TMP/s3.log" 2>&1 <<SQL
set lock_timeout = '1s';
begin;
$AS_ADMIN
select public.save_template_version('$TEMPLATE');
rollback;
SQL
s3=$?
set -e
[ "$s3" -ne 0 ] && grep -q "lock timeout" "$TMP/s3.log" ||
  { cat "$TMP/s3.log"; fail "Збереження версії не чекало на відкритий запуск — поточна версія могла б змінитись посеред запуску."; }
echo "OK: збереження версії чекає, поки запуск не завершить транзакцію."

# Сесія 1 ще відкрита (транзакцію ніхто не закривав) — тепер закриваємо її.
kill -0 "$S1" 2>/dev/null || { cat "$TMP/s1.log"; fail "Сесія 1 завершилась до перевірок — блокування не утримувалось."; }
echo "commit;" >&3
exec 3>&-
wait "$S1" || { cat "$TMP/s1.log"; fail "Сесія 1 (запуск) впала."; }
S1=""

# 3. Після завершення запуску збереження вже не впирається в блокування. Допустимо: успіх або відмова
#    NO_UNPUBLISHED_CHANGES (у шаблоні немає незбережених змін). Будь-що інше (підключення, lock timeout) — помилка.
set +e
q > "$TMP/s4.log" 2>&1 <<SQL
set lock_timeout = '1s';
begin;
$AS_ADMIN
select public.save_template_version('$TEMPLATE');
rollback;
SQL
s4=$?
set -e
if [ "$s4" -ne 0 ] && ! grep -q "NO_UNPUBLISHED_CHANGES" "$TMP/s4.log"; then
  cat "$TMP/s4.log"
  fail "Збереження після завершення запуску впало не з очікуваною відмовою (див. журнал вище)."
fi
echo "OK: після завершення запуску збереження не чекає."
