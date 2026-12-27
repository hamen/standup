#!/usr/bin/env bash
# Regression test: run it with `bash test_send.sh`.
#
# The renderer has its own tests. This covers the wiring, which is where the
# 2026-09-09 failure lived: the report was rendered correctly and then sent with
# the wrong parse_mode. Every assertion reads what the script actually handed to
# curl, through a stub, so nothing reaches Telegram.
#
# Everything runs from a COPY of the checkout. An earlier version replaced
# bin/standup-publish.py in place to test the broken-renderer path, which left
# the repository damaged if it was interrupted between the two moves.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
failures=()

WORK="$TMP/work"
mkdir -p "$WORK/bin" "$TMP/stub" "$TMP/fakehome"
cp "$ROOT/bin/daily-standup.sh" "$ROOT/bin/standup-publish.py" "$WORK/bin/"
cp "$ROOT/standup.rb" "$WORK/"
printf 'projects_root: %s\n' "$TMP/projects" > "$WORK/standup.yml"

# curl: records every argument, then answers as Telegram would. FAIL_FIRST makes
# the first call fail, which is how the plain-text retry gets exercised.
cat > "$TMP/stub/curl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$CURL_LOG"
printf -- '--- end of call ---\n' >> "$CURL_LOG"
if [ -n "${FAIL_FIRST:-}" ] && [ ! -f "$CURL_LOG.first" ]; then
  : > "$CURL_LOG.first"
  echo '{"ok":false,"description":"Bad Request: stubbed failure"}'
  exit 0
fi
# The X preview is a reply, and the only call carrying reply_to_message_id.
if [ -n "${FAIL_LAST:-}" ] && printf '%s\n' "$@" | grep -q reply_to_message_id; then
  echo '{"ok":false,"description":"Bad Request: stubbed preview failure"}'
  exit 7
fi
# The same rejection the way Telegram actually sends one: HTTP 200 with a body
# saying no, which curl reports as complete success.
if [ -n "${REJECT_PREVIEW:-}" ] && printf '%s\n' "$@" | grep -q reply_to_message_id; then
  echo '{"ok":false,"description":"Bad Request: message to reply not found"}'
  exit 0
fi
# Every send of one project, both the MarkdownV2 try and the plain retry, but
# never the message with the buttons: how a rejected project message looks.
if [ -n "${REJECT_PROJECT:-}" ] && printf '%s\n' "$@" | grep -qF -- "$REJECT_PROJECT" \
   && ! printf '%s\n' "$@" | grep -q -e inline_keyboard -e reply_to_message_id; then
  echo '{"ok":false,"description":"Bad Request: stubbed project rejection"}'
  exit 0
fi
# Accepted, but not the shape the script expects. This is what killed it.
if [ -n "${OK_BUT_ODD:-}" ]; then
  echo '{"ok":true,"result":{"chat":{"id":1}}}'
  exit 0
fi
echo '{"ok":true,"result":{"message_id":1,"chat":{"id":1}}}'
SH
chmod +x "$TMP/stub/curl"

# GNU timeout is what the morning run wraps the formatter with. env -i on macOS
# has none on PATH, so without a stub every formatter call fails instantly and
# the suite only ever exercises the raw fallback.
cat > "$TMP/stub/timeout" <<'SH'
#!/usr/bin/env bash
shift
exec "$@"
SH
chmod +x "$TMP/stub/timeout"

# Real ruby still handles -ryaml / -e for share_* loading. Captured before PATH
# is narrowed by env -i in run().
REAL_RUBY="$(command -v ruby)"

# As above, but with the locale and the Python UTF-8 variables removed — the
# environment cron actually provides. The script is supposed to supply those
# itself; nothing else here proves it does.
run_no_utf8() {
  local log="$1"; shift
  : > "$log"; rm -f "$log.first"
  # LC_ALL=C and PYTHONCOERCECLOCALE=0: the environment cron gives the script,
  # with CPython's own C-locale promotion turned off as well.
  #
  # Even so, this build reports getpreferredencoding()=utf-8, so removing the
  # script's encoding="utf-8" and PYTHONUTF8 does NOT make this test fail here.
  # Measured, both ways round. What it pins is that the state file round-trips
  # non-ASCII under the environment cron provides; on a build where the default
  # is not UTF-8 it would also catch their removal. Keeping them is explicitness
  # that costs nothing, not something this suite can prove locally.
  env -i HOME="$TMP/fakehome" PATH="$TMP/stub:/usr/bin:/bin" CURL_LOG="$log" \
      LC_ALL=C PYTHONCOERCECLOCALE=0 \
      TELEGRAM_BOT_TOKEN=not-a-token TELEGRAM_CHAT_ID=not-a-chat \
      bash "$WORK/bin/daily-standup.sh" "$@" 2>&1
}

# ${CLAUDE_BIN+...}, not ${CLAUDE_BIN:+...}: the colon form drops an empty
# value, so a test for "empty beats the profile" would never hand the child
# the empty value it is testing. That is how the first version of test 11
# failed against correct code.
run() { # run <log> <args...>
  local log="$1"; shift
  : > "$log"; rm -f "$log.first"
  # LC_ALL because env -i drops it: CPython coerces a C locale to UTF-8 on this
  # build, so the emoji in the title survives, but that is a build option and
  # not something a test should rely on.
  env -i HOME="$TMP/fakehome" PATH="$TMP/stub:/usr/bin:/bin" CURL_LOG="$log" \
      LC_ALL=C.UTF-8 PYTHONUTF8=1 PYTHONIOENCODING=utf-8 \
      ${FAIL_FIRST:+FAIL_FIRST=1} ${OK_BUT_ODD:+OK_BUT_ODD=1} ${FAIL_LAST:+FAIL_LAST=1} \
      ${REJECT_PREVIEW:+REJECT_PREVIEW=1} ${TMPDIR:+TMPDIR=$TMPDIR} \
      ${REJECT_PROJECT:+REJECT_PROJECT=$REJECT_PROJECT} \
      ${CLAUDE_BIN+CLAUDE_BIN=$CLAUDE_BIN} \
      ${STANDUP_CONFIG+STANDUP_CONFIG=$STANDUP_CONFIG} \
      ${STANDUP_FORMATTER+STANDUP_FORMATTER=$STANDUP_FORMATTER} \
      ${FORMATTER_BIN+FORMATTER_BIN=$FORMATTER_BIN} \
      ${FORMATTER_MODEL+FORMATTER_MODEL=$FORMATTER_MODEL} \
      ${AGENT_LOG+AGENT_LOG=$AGENT_LOG} \
      ${CLAUDE_CALLED+CLAUDE_CALLED=$CLAUDE_CALLED} \
      TELEGRAM_BOT_TOKEN=not-a-token TELEGRAM_CHAT_ID=not-a-chat \
      bash "$WORK/bin/daily-standup.sh" "$@" 2>&1
}

# The text of the Nth curl call, so an assertion can say which request it means.
call() { awk -v n="$2" 'BEGIN{c=1} /^--- end of call ---$/{c++; next} c==n' "$1"; }

# --- 1. --test goes out as MarkdownV2 -------------------------------------
out=$(run "$TMP/test.log" --test)
call "$TMP/test.log" 1 | grep -q 'parse_mode=MarkdownV2' ||
  failures+=("--test did not send MarkdownV2")
call "$TMP/test.log" 1 | grep -qx 'parse_mode=Markdown' &&
  failures+=("--test still sends legacy Markdown")
echo "$out" | grep -q 'Test message sent' ||
  failures+=("--test did not report success through the stub")

# --- 2. The whole report path, with the underscore that caused all this ----
# Stub ruby and claude so the script reaches its real send with known text.
# Real ruby still handles -ryaml / -e: daily-standup.sh loads share_* and
# formatter settings that way, and a stub that answers every ruby call with a
# standup body makes `eval` try to run "•" as a command.
cat > "$TMP/stub/ruby" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -ryaml "*|*" -e "*) exec "$REAL_RUBY" "\$@" ;;
esac
printf '#alpha\n• Build config: dart_defines from production.env\n'
SH
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '📋 *Daily Standup*\n\n*#alpha*\n• Build config: dart_defines from production.env\n\n1 project.\n'
SH
chmod +x "$TMP/stub/ruby" "$TMP/stub/claude"

out=$(run "$TMP/report.log")
first=$(call "$TMP/report.log" 1)
echo "$first" | grep -q 'parse_mode=MarkdownV2' ||
  failures+=("the report was not sent as MarkdownV2")
echo "$first" | grep -q 'dart\\_defines' ||
  failures+=("the underscore reached Telegram unescaped")
echo "$first" | grep -q 'inline_keyboard' ||
  failures+=("the report lost its publish buttons")

# The state file must hold the UNESCAPED text: that is what X and wip.co get.
state=$(cat "$TMP/fakehome/.local/state/standup/pending-"*.json 2>/dev/null)
[ -n "$state" ] || failures+=("no pending state was written")
case "$state" in
  *'dart\\_defines'*) failures+=("the state file holds escaped text; X would publish backslashes") ;;
  *dart_defines*) : ;;
  *) failures+=("the state file lost the commit subject") ;;
esac

# --- 3. The retry, when Telegram rejects the first request -----------------
export FAIL_FIRST=1
out=$(run "$TMP/retry.log")
unset FAIL_FIRST   # it would otherwise stub the next test's only call into failing
retry=$(call "$TMP/retry.log" 2)
[ -n "$retry" ] || failures+=("a rejected send was not retried")
echo "$retry" | grep -q 'parse_mode' &&
  failures+=("the retry still carried a parse_mode")
echo "$retry" | grep -q 'dart\\_defines' &&
  failures+=("the retry sent escaped text, which would display backslashes")
echo "$retry" | grep -q 'dart_defines' ||
  failures+=("the retry did not carry the report")

# --- 3b. send_telegram's own retry, which test 3 does not reach ------------
# Test 3 drives the report path. This drives the other send site, which carries
# --test, the rest-day message and the standup-failed alarm.
export FAIL_FIRST=1
out=$(run "$TMP/test-retry.log" --test)
unset FAIL_FIRST
[ -n "$(call "$TMP/test-retry.log" 2)" ] ||
  failures+=("a rejected --test was not retried")
call "$TMP/test-retry.log" 2 | grep -q 'parse_mode' &&
  failures+=("the --test retry still carried a parse_mode")
echo "$out" | grep -q 'Test message sent' ||
  failures+=("--test reported failure after a successful retry")

# --- 3c. A report over Telegram's limit ------------------------------------
# The trim has to reach the wire, and the plain-text retry has to be trimmed
# too — otherwise a busy day plus any rejection means no message at all.
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '📋 *Daily Standup*\n\n*#alpha*\n'
for i in $(seq 1 400); do printf '• a long commit subject number %s, with words in it.\n' "$i"; done
printf '\n1 project.\n'
SH
chmod +x "$TMP/stub/claude"

export FAIL_FIRST=1
out=$(run "$TMP/big.log")
unset FAIL_FIRST
big_first=$(call "$TMP/big.log" 1)
big_retry=$(call "$TMP/big.log" 2)
echo "$big_first" | grep -q 'trimmed to fit Telegram' ||
  failures+=("the oversized report was sent untrimmed")
[ -n "$big_retry" ] || failures+=("the oversized report was not retried after rejection")
echo "$big_retry" | grep -q 'trimmed to fit Telegram' ||
  failures+=("the plain-text retry sent the untrimmed report, which Telegram also rejects")
# Without the keyboard there is nothing to press, so the day cannot be published.
echo "$big_retry" | grep -q 'inline_keyboard' ||
  failures+=("the retry lost the publish buttons")

# Restore the ordinary formatter for anything added after this point.
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '📋 *Daily Standup*\n\n*#alpha*\n• Build config: dart_defines from production.env\n\n1 project.\n'
SH
chmod +x "$TMP/stub/claude"

# --- 3d. The retry keeps its buttons on an ordinary report -----------------
export FAIL_FIRST=1
out=$(run "$TMP/retry2.log")
unset FAIL_FIRST
call "$TMP/retry2.log" 2 | grep -q 'inline_keyboard' ||
  failures+=("the ordinary retry lost the publish buttons")

# --- 4. A broken renderer must not stop the message -----------------------
cp "$WORK/bin/standup-publish.py" "$TMP/publisher.good"
printf 'not python\n' > "$WORK/bin/standup-publish.py"
out=$(run "$TMP/broken.log" --test)
cp "$TMP/publisher.good" "$WORK/bin/standup-publish.py"   # a later test must not inherit this
call "$TMP/broken.log" 1 | grep -q 'parse_mode' &&
  failures+=("a doomed MarkdownV2 request was sent with unescaped text")
call "$TMP/broken.log" 1 | grep -q 'text=' ||
  failures+=("a broken renderer stopped the message going out at all")
echo "$out" | grep -q 'Test message sent' ||
  failures+=("a broken renderer made --test fail instead of falling back")
echo "$out" | grep -q 'Could not render MarkdownV2' ||
  failures+=("a broken renderer failed silently")

cp "$TMP/stub/claude" "$TMP/claude.good"

# --- 4b. A broken publisher on the REPORT path now stops the report ---------
# This asserted the opposite until the private-line filter landed, and the
# reversal is the point. Every other fallback in the sender degrades to sending
# something; this one degrades to sending nothing. A publisher that cannot run
# cannot strip the security lines either, and a report nobody filtered must not
# reach X, wip.co, or the message you approve.
cp "$WORK/bin/standup-publish.py" "$TMP/publisher.good2"
printf 'not python\n' > "$WORK/bin/standup-publish.py"
out=$(run "$TMP/broken-report.log") && \
  failures+=("a broken publisher let the report path exit 0")
cp "$TMP/publisher.good2" "$WORK/bin/standup-publish.py"
first=$(call "$TMP/broken-report.log" 1)
echo "$first" | grep -q 'dart_defines' &&
  failures+=("an unfiltered report went out when the filter could not run")
echo "$first" | grep -q 'inline_keyboard' &&
  failures+=("a report nobody filtered was sent with publish buttons")
echo "$out" | grep -q 'private-line filter itself failed' ||
  failures+=("the report path did not say why it sent nothing")

# There is deliberately no end-to-end case for exit 3 ("no project blocks").
# The repair step runs first, and when the formatter returns prose the repair
# fails and the raw report — which does carry headers — replaces it. So the
# pipeline cannot reach that branch, and a test that pretended otherwise would
# be asserting a fiction. The CLI path is covered in --selftest.

# --- 4b-iii. LinkedIn arms the keyboard, and only when fully configured -----
# fakehome is the config dir under env -i, so buffer.env lands there.
BUF="$TMP/fakehome/.config/standup/buffer.env"
mkdir -p "$(dirname "$BUF")"

out=$(run "$TMP/no-buffer.log")
kb=$(call "$TMP/no-buffer.log" 1 | grep -o 'inline_keyboard.*')
echo "$kb" | grep -q ':both' ||
  failures+=("without buffer.env the keyboard lost its Entrambi button")
echo "$kb" | grep -q 'LinkedIn' &&
  failures+=("LinkedIn was offered with no buffer.env at all")

# Half-configured must not arm: a button that fails hours later is worse than
# one that was never offered.
printf 'BUFFER_API_KEY=k\n' > "$BUF"
out=$(run "$TMP/half-buffer.log")
call "$TMP/half-buffer.log" 1 | grep -q 'LinkedIn' &&
  failures+=("a buffer.env missing the channel id still armed LinkedIn")

# An empty value in quotes is empty once the quotes come off, which is what the
# publisher does. The keyboard must not claim otherwise.
printf 'BUFFER_API_KEY="k"\nBUFFER_LINKEDIN_CHANNEL=""\n' > "$BUF"
out=$(run "$TMP/quoted-empty.log")
call "$TMP/quoted-empty.log" 1 | grep -q 'LinkedIn' &&
  failures+=("an empty quoted value armed LinkedIn; the publisher would disagree")

printf 'BUFFER_API_KEY=k\nBUFFER_LINKEDIN_CHANNEL=c\n' > "$BUF"
out=$(run "$TMP/full-buffer.log")
kb=$(call "$TMP/full-buffer.log" 1 | grep -o 'inline_keyboard.*')
echo "$kb" | grep -q 'LinkedIn' ||
  failures+=("a complete buffer.env did not arm the LinkedIn button")
echo "$kb" | grep -q ':all' ||
  failures+=("the armed keyboard has no Tutti button")
echo "$kb" | grep -q ':both' &&
  failures+=("Entrambi is still offered alongside Tutti")
state=$(cat "$TMP/fakehome/.local/state/standup/pending-"*.json 2>/dev/null)
echo "$state" | grep -q '"linkedin"' ||
  failures+=("the pending state did not record linkedin as armed")
echo "$state" | grep -q '"posted_linkedin": false' ||
  failures+=("the pending state has no posted_linkedin flag")
rm -f "$BUF" "$TMP/fakehome/.local/state/standup/pending-"*.json

# --- 4b-iv. --check answers the question the README sends people to it for --
# The function it calls used to be defined below the --check block, which exits
# first, so bash never reached the definition and --check always said "not
# armed" — on every machine, armed or not. test_send.sh passed throughout,
# because the send path runs after the definition.
printf 'BUFFER_API_KEY=k\nBUFFER_LINKEDIN_CHANNEL=c\n' > "$BUF"
out=$(run "$TMP/check-armed.log" --check)
echo "$out" | grep -q 'command not found' &&
  failures+=("--check called a function that was not defined yet")
echo "$out" | grep -qE 'LinkedIn: +armed' ||
  failures+=("--check did not report LinkedIn as armed with a complete buffer.env")
rm -f "$BUF"
out=$(run "$TMP/check-bare.log" --check)
echo "$out" | grep -qE 'LinkedIn: +not armed' ||
  failures+=("--check did not report LinkedIn as unarmed without buffer.env")

# --- 4c. A report that is nothing but security lines ------------------------
# Not a rest day, and not a title with a trailer and no content: both of those
# would be a lie about what happened. Say so, send no report, arm no button.
cp "$TMP/stub/claude" "$TMP/claude.good"
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '\xf0\x9f\x93\x8b *Daily Standup*\n\n*#alpha*\n\xe2\x80\xa2 Security: remove the demo account\n\n1 project.\n'
SH
chmod +x "$TMP/stub/claude"
out=$(run "$TMP/all-dropped.log") ||
  failures+=("an all-security report should exit 0, not fail")
cp "$TMP/claude.good" "$TMP/stub/claude"
first=$(call "$TMP/all-dropped.log" 1)
echo "$first" | grep -q 'inline_keyboard' &&
  failures+=("an empty report was sent with publish buttons")
echo "$first" | grep -q 'demo account' &&
  failures+=("the security line reached Telegram")
echo "$out" | grep -q 'dropped by the private-line filter' ||
  failures+=("nothing said why the report was empty")
echo "$first" | grep -q 'todo su wip' ||
  failures+=("the empty-report note did not warn that no wip.co todo goes out")

# --- 5. Accepted by Telegram, but not the shape we expected ----------------
# The report is already in the chat at this point. The script used to die here
# on an unguarded substitution: no pending state, two buttons that could never
# work, and a log with neither a "sent" line nor an error in it.
# The state directory is emptied first. Earlier successful runs leave their own
# pending files here, and a check that globs the directory would have matched
# those and passed no matter what this run did.
rm -f "$TMP/fakehome"/.local/state/standup/pending-*.json
export OK_BUT_ODD=1
out=$(run "$TMP/odd.log")
rc=$?
unset OK_BUT_ODD
[ "$rc" -ne 0 ] ||
  failures+=("a report with no usable state reported success")
echo "$out" | grep -q 'WITHOUT a working publish button' ||
  failures+=("a dead publish button was not reported")
# Nothing at all may be left for the poller: not a half-written file, and not
# the .partial the atomic write uses on its way there.
compgen -G "$TMP/fakehome/.local/state/standup/pending-*" > /dev/null &&
  failures+=("a pending state was left behind for a report whose button is dead")

# --- 6. A cron-line override beats a profile that exports the same name ----
# The README documents setting these on the cron line. The profile is sourced
# after they are already in the environment, so without the restore it wins and
# the override looks ignored.
#
# Asserted on what reached curl, not on --check: --check prints "set" for a
# credential rather than its value, so it cannot tell which one won — which is
# exactly how the first version of this test passed with the restore removed.
# One profile at a time. The script prefers .zshrc when it exists, so writing
# both meant the .bashrc branch — a different block, with its own set +eu —
# was never taken.
for rc_file in .zshrc .bashrc; do
  rm -f "$TMP/fakehome/.zshrc" "$TMP/fakehome/.bashrc"
  printf 'export CLAUDE_BIN=/profile/wins/claude\nexport TELEGRAM_CHAT_ID=profile-chat\n' \
    > "$TMP/fakehome/$rc_file"
  rm -f "$TMP/fakehome"/.local/state/standup/pending-*.json
  out=$(CLAUDE_BIN=/cron/line/claude run "$TMP/override-$rc_file.log")

  grep -q 'chat_id=not-a-chat' "$TMP/override-$rc_file.log" ||
    failures+=("$rc_file redirected where the standup is posted")
  grep -q 'chat_id=profile-chat' "$TMP/override-$rc_file.log" &&
    failures+=("$rc_file's chat id was used for the report")

  out=$(CLAUDE_BIN=/cron/line/claude run "$TMP/override-$rc_file-check.log" --check)
  echo "$out" | grep -q 'formatter:.*claude.*/cron/line/claude' ||
    failures+=("$rc_file overrode the CLAUDE_BIN set on the cron line")
done
rm -f "$TMP/fakehome/.zshrc" "$TMP/fakehome/.bashrc"

# --- 7. The X preview failing must not cost the run ------------------------
# It is the last thing the script does, and a bare curl under set -e would
# abort after the report, the state file and the buttons were all in place.
rm -f "$TMP/fakehome"/.local/state/standup/pending-*.json
export FAIL_LAST=1
out=$(run "$TMP/preview.log")
rc=$?
unset FAIL_LAST
[ "$rc" -eq 0 ] ||
  failures+=("a failed X preview aborted a run that had otherwise succeeded")
echo "$out" | grep -q 'waiting for the publish button' ||
  failures+=("the run did not report success after a failed X preview")
compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" > /dev/null ||
  failures+=("the pending state was lost when the X preview failed")

# --- 8. No temporary file for the renderer's diagnostic --------------------
# mktemp fails when TMPDIR points nowhere. That must cost the diagnostic and
# nothing else.
#
# 8a: a WORKING renderer with no temp file must still produce MarkdownV2. An
# earlier version fell back to /dev/null here, and the success path then ran
# `rm -f /dev/null`, which fails for an ordinary user — so the function
# returned non-zero and the report quietly went out unformatted. Delivered,
# and wrong, which is the hardest kind of failure to notice.
out=$(TMPDIR=/nonexistent-tmpdir run "$TMP/notmp-ok.log" --test)
call "$TMP/notmp-ok.log" 1 | grep -q 'parse_mode=MarkdownV2' ||
  failures+=("a broken TMPDIR silently downgraded the report to plain text")
# And it must do it quietly. An earlier version fell back to /dev/null, whose
# cleanup then failed for an ordinary user and put "cannot remove" in the cron
# log every single morning — harmless, and exactly the kind of daily noise that
# trains everyone to stop reading that log.
echo "$out" | grep -qi 'cannot remove' &&
  failures+=("the run put a spurious rm failure in the log")

# 8b: a BROKEN renderer with no temp file must still deliver, and still say so.
cp "$WORK/bin/standup-publish.py" "$TMP/publisher.good3"
printf 'not python\n' > "$WORK/bin/standup-publish.py"
out=$(TMPDIR=/nonexistent-tmpdir run "$TMP/notmp.log" --test)
rc=$?
cp "$TMP/publisher.good3" "$WORK/bin/standup-publish.py"
[ "$rc" -eq 0 ] ||
  failures+=("a missing TMPDIR turned a deliverable message into a failure")
call "$TMP/notmp.log" 1 | grep -q 'text=' ||
  failures+=("no message was sent when mktemp could not provide a scratch file")
echo "$out" | grep -q 'Could not render MarkdownV2' ||
  failures+=("the renderer failure went unreported without a temp file")

# --- 9. A preview Telegram rejects with HTTP 200 ---------------------------
rm -f "$TMP/fakehome"/.local/state/standup/pending-*.json
export REJECT_PREVIEW=1
out=$(run "$TMP/reject.log")
unset REJECT_PREVIEW
echo "$out" | grep -q 'The X preview could not be sent' ||
  failures+=("a preview Telegram refused was reported as sent")
echo "$out" | grep -q 'waiting for the publish button' ||
  failures+=("a refused preview cost the run its success")

# --- 10. The state file, written with no locale at all ---------------------
# Every other test hands the script a UTF-8 environment. This one does not, and
# asserts the pending file the poller depends on comes back correct — text,
# integer ids, and both posted flags false — parsed rather than grepped.
rm -f "$TMP/fakehome"/.local/state/standup/pending-*.json
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '📋 *Daily Standup*\n\n*#alpha*\n• Somnoroase păsărele, e un più lungo\n\n1 project.\n'
SH
chmod +x "$TMP/stub/claude"
out=$(run_no_utf8 "$TMP/nolocale.log")
rc=$?
[ "$rc" -eq 0 ] ||
  failures+=("the report could not be written with no locale: $out")

state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
if [ -z "$state_file" ]; then
  failures+=("no pending state was written under a C locale")
else
  # Parsed, not grepped: the fields are what the poller depends on, and the
  # writer was rewritten wholesale in this branch.
  python3 - "$state_file" <<'PYEOF' || echo "STATE_BAD"
import json, sys
s = json.load(open(sys.argv[1], encoding="utf-8"))
assert "păsărele" in s["text"] and "più lungo" in s["text"], "text lost its characters"
assert isinstance(s["message_id"], int) and isinstance(s["chat_id"], int), "ids are not integers"
assert s["posted_x"] is False and s["posted_wip"] is False, "a fresh state claims to be posted"
assert s["id"], "no pending id"
PYEOF
  [ $? -eq 0 ] || failures+=("the pending state written under a C locale is wrong")
fi
compgen -G "$TMP/fakehome/.local/state/standup/pending-*.partial" > /dev/null &&
  failures+=("a .partial file was left behind by a successful write")

# --- 11. An override deliberately set to empty ----------------------------
# VAR= on the cron line means "empty", and has to beat a profile export just
# like any other value. Only non-empty ones used to be saved.
printf 'export CLAUDE_BIN=/profile/wins/claude\n' > "$TMP/fakehome/.zshrc"
out=$(CLAUDE_BIN= run "$TMP/empty.log" --check)
rm -f "$TMP/fakehome/.zshrc"
echo "$out" | grep -q 'formatter:.*claude.*/profile/wins/claude' &&
  failures+=("an empty CLAUDE_BIN on the cron line did not clear the profile export")

# --- 12. share_header from config is the only title after strip -----------
# A share_header that is itself a #hashtag used to be prepended BEFORE
# strip-private and then dropped as an empty project. Prepend after strip.
printf 'projects_root: %s\nshare_header: "#alpha"\n' "$TMP/projects" > "$WORK/standup.yml"

# Raw standup must name the same projects the formatter emits, or
# --repair-headers falls back to raw and the assertions below never see them.
cat > "$TMP/stub/ruby" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -ryaml "*|*" -e "*) exec "$REAL_RUBY" "\$@" ;;
esac
printf '#beta\n• one\n'
SH
chmod +x "$TMP/stub/ruby"

# 12a. Formatter wrote no title — body starts with a project.
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '*#beta*\n• one\n'
SH
chmod +x "$TMP/stub/claude"
out=$(run "$TMP/share-no-title.log")
first=$(call "$TMP/share-no-title.log" 1)
echo "$first" | grep -q 'text=\*\\#alpha\*' ||
  failures+=("share_header #alpha did not lead Telegram when the formatter omitted a title: $first")
echo "$first" | grep -q '\\#beta' ||
  failures+=("project #beta was lost when share_header was prepended")

# 12b. Formatter wrote the old default title — must be dropped, not stacked.
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '📋 *Daily Standup*\n\n*#beta*\n• one\n'
SH
chmod +x "$TMP/stub/claude"
out=$(run "$TMP/share-wrong-title.log")
first=$(call "$TMP/share-wrong-title.log" 1)
echo "$first" | grep -q 'Daily Standup' &&
  failures+=("LLM title survived after share_header enforce: $first")
echo "$first" | grep -q 'text=\*\\#alpha\*' ||
  failures+=("share_header #alpha did not replace the LLM title: $first")

# 12c. Formatter started with a project line — still prepend config header.
# The header differs from the project, or a match on the project alone would
# pass with no header at all.
printf 'projects_root: %s\nshare_header: "#gamma"\n' "$TMP/projects" > "$WORK/standup.yml"
cat > "$TMP/stub/ruby" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -ryaml "*|*" -e "*) exec "$REAL_RUBY" "\$@" ;;
esac
printf '#alpha\n• one\n'
SH
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '*#alpha*\n• one\n'
SH
chmod +x "$TMP/stub/ruby" "$TMP/stub/claude"
out=$(run "$TMP/share-hash-project.log")
first=$(call "$TMP/share-hash-project.log" 1)
echo "$first" | grep -q 'text=\*\\#gamma\*' ||
  failures+=("share_header #gamma missing when body already started with *#alpha*: $first")
echo "$first" | grep -qx '\*\\#alpha\*' ||
  failures+=("project #alpha lost under share_header #gamma: $first")

# 12d. A failed --drop-title keeps the filtered report instead of sending
# only the header under live buttons.
REAL_PYTHON="$(command -v python3)"
cat > "$TMP/stub/python3" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" --drop-title "*) exit 1 ;;
esac
exec "$REAL_PYTHON" "\$@"
SH
chmod +x "$TMP/stub/python3"
out=$(run "$TMP/drop-fail.log")
rm -f "$TMP/stub/python3"
first=$(call "$TMP/drop-fail.log" 1)
echo "$first" | grep -qx '\*\\#alpha\*' ||
  failures+=("a failed --drop-title emptied the report: $first")
echo "$first" | grep -q '• one' ||
  failures+=("a failed --drop-title lost the bullet: $first")
echo "$out" | grep -q -- '--drop-title failed' ||
  failures+=("a failed --drop-title was not logged: $out")

# 12e. No share_header: the default title, with {date} filled in, leads.
printf 'projects_root: %s\n' "$TMP/projects" > "$WORK/standup.yml"
today_esc=$(date '+%Y-%m-%d' | sed 's/-/\\-/g')
out=$(run "$TMP/share-default.log")
call "$TMP/share-default.log" 1 | grep -qxF "text=*📋 Daily Standup — ${today_esc}*" ||
  failures+=("default share_header did not lead Telegram: $(call "$TMP/share-default.log" 1)")

# 12f. An empty share_header means the default, not a blank title.
printf 'projects_root: %s\nshare_header: ""\n' "$TMP/projects" > "$WORK/standup.yml"
out=$(run "$TMP/share-empty.log")
call "$TMP/share-empty.log" 1 | grep -qxF "text=*📋 Daily Standup — ${today_esc}*" ||
  failures+=("empty share_header did not fall back to the default: $(call "$TMP/share-empty.log" 1)")

# 12g. share_footer closes the Telegram text and the text X and wip.co get.
printf 'projects_root: %s\nshare_footer: "#buildinpublic"\n' "$TMP/projects" > "$WORK/standup.yml"
rm -f "$TMP/fakehome"/.local/state/standup/pending-*.json
out=$(run "$TMP/share-footer.log")
tg_text=$(call "$TMP/share-footer.log" 1 | awk '/^text=/{on=1} /^--data-urlencode$/{if(on) exit} on')
# A lone hashtag line is rendered bold like a project header; position is what counts.
printf '%s\n' "$tg_text" | tail -n 1 | grep -qxE '\*?\\#buildinpublic\*?' ||
  failures+=("share_footer is not the last Telegram line: $tg_text")
[ -z "$(printf '%s\n' "$tg_text" | tail -n 2 | head -n 1)" ] ||
  failures+=("share_footer is not preceded by a blank line: $tg_text")
python3 - "$TMP"/fakehome/.local/state/standup/pending-*.json <<'PYEOF' ||
import json, sys
text = json.load(open(sys.argv[1], encoding="utf-8"))["text"]
assert text.endswith("\n\n#buildinpublic"), repr(text[-60:])
PYEOF
  failures+=("the pending state text does not end with share_footer")

# Restore default yml and ruby stub for clarity.
printf 'projects_root: %s\n' "$TMP/projects" > "$WORK/standup.yml"
cat > "$TMP/stub/ruby" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -ryaml "*|*" -e "*) exec "$REAL_RUBY" "\$@" ;;
esac
printf '#alpha\n• Build config: dart_defines from production.env\n'
SH
chmod +x "$TMP/stub/ruby"

# --- 13. Cursor agent as formatter ----------------------------------------
# Stub agent records argv so we can assert -p / --output-format / --mode / --model.
# Restore the ordinary claude stub: the share_header tests above leave a different body.
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '📋 *Daily Standup*\n\n*#alpha*\n• Build config: dart_defines from production.env\n\n1 project.\n'
SH
chmod +x "$TMP/stub/claude"
cat > "$TMP/stub/agent" <<'SH'
#!/usr/bin/env bash
# Without --trust the real CLI prints Workspace Trust Required; mirror that.
has_trust=0
for a in "$@"; do
  [ "$a" = "--trust" ] && has_trust=1
done
if [ "$has_trust" -eq 0 ]; then
  echo "Workspace Trust Required" >&2
  exit 1
fi
if [ -n "${AGENT_LOG:-}" ]; then
  # Flags only — the prompt after -- can be huge and is not what we assert on.
  {
    pwd
    for a in "$@"; do
      [ "$a" = "--" ] && break
      printf '%s\n' "$a"
    done
  } > "$AGENT_LOG"
fi
printf '📋 *Daily Standup*\n\n*#alpha*\n• Build config: dart_defines from production.env\n\n1 project.\n'
SH
chmod +x "$TMP/stub/agent"

rm -f "$TMP/fakehome"/.local/state/standup/pending-*.json
: > "$TMP/agent.args"
out=$(STANDUP_FORMATTER=cursor FORMATTER_BIN="$TMP/stub/agent" \
      AGENT_LOG="$TMP/agent.args" run "$TMP/cursor.log")
call "$TMP/cursor.log" 1 | grep -q 'dart\\_defines' ||
  failures+=("cursor formatter output did not reach Telegram escaped")
grep -qx -- '-p' "$TMP/agent.args" ||
  failures+=("agent was not invoked with -p")
grep -qx -- '--trust' "$TMP/agent.args" ||
  failures+=("agent was not invoked with --trust")
grep -qx -- '--output-format' "$TMP/agent.args" ||
  failures+=("agent was not invoked with --output-format")
grep -qx -- 'text' "$TMP/agent.args" ||
  failures+=("agent was not invoked with text output")
grep -qx -- '--mode' "$TMP/agent.args" ||
  failures+=("agent was not invoked with --mode")
grep -qx -- 'ask' "$TMP/agent.args" ||
  failures+=("agent was not invoked with --mode ask")
grep -q -- '--model' "$TMP/agent.args" &&
  failures+=("agent got --model when FORMATTER_MODEL was unset")
# First line of AGENT_LOG is pwd — must not be $HOME or the work tree.
agent_pwd=$(head -n 1 "$TMP/agent.args")
case "$agent_pwd" in
  "$TMP/fakehome"|"$TMP/fakehome"/*|"$WORK"|"$WORK"/*|"$ROOT"|"$ROOT"/*)
    failures+=("agent --trust cwd was home or the repo: $agent_pwd")
    ;;
esac

: > "$TMP/agent.args"
out=$(STANDUP_FORMATTER=cursor FORMATTER_BIN="$TMP/stub/agent" \
      FORMATTER_MODEL=composer-2 AGENT_LOG="$TMP/agent.args" \
      run "$TMP/cursor-model.log")
grep -qx -- '--model' "$TMP/agent.args" ||
  failures+=("agent did not receive --model when FORMATTER_MODEL was set")
grep -qx -- 'composer-2' "$TMP/agent.args" ||
  failures+=("agent did not receive the FORMATTER_MODEL value")

# yml formatter: cursor — agent on PATH (stub), no STANDUP_FORMATTER env.
printf 'projects_root: %s\nformatter: cursor\nformatter_model: composer-2\n' \
  "$TMP/projects" > "$WORK/standup.yml"
: > "$TMP/agent.args"
out=$(AGENT_LOG="$TMP/agent.args" run "$TMP/cursor-yml.log")
grep -qx -- '--model' "$TMP/agent.args" ||
  failures+=("yml formatter: cursor did not call agent with --model")
grep -qx -- 'composer-2' "$TMP/agent.args" ||
  failures+=("yml formatter_model did not reach agent")
out=$(run "$TMP/cursor-yml-check.log" --check)
echo "$out" | grep -q 'formatter:.*cursor' ||
  failures+=("--check did not report formatter cursor from yml")

# Env wins over yml: STANDUP_FORMATTER=claude must not call agent.
printf 'projects_root: %s\nformatter: cursor\n' "$TMP/projects" > "$WORK/standup.yml"
: > "$TMP/agent.args"
out=$(STANDUP_FORMATTER=claude AGENT_LOG="$TMP/agent.args" run "$TMP/cursor-env-wins.log")
[ ! -s "$TMP/agent.args" ] ||
  failures+=("STANDUP_FORMATTER=claude still invoked agent despite yml cursor")
call "$TMP/cursor-env-wins.log" 1 | grep -q 'dart\\_defines' ||
  failures+=("claude path after env override did not reach Telegram")
printf 'projects_root: %s\n' "$TMP/projects" > "$WORK/standup.yml"

# --- 14. Formatter exit code and unknown name -----------------------------
# A formatter that prints partial output and exits non-zero must not publish
# that partial — fall back to the raw standup instead.
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
# Shaped so --repair-headers accepts it: only the exit-code check can stop it.
printf '*#alpha*\n• partial-should-not-publish\n'
exit 1
SH
chmod +x "$TMP/stub/claude"
rm -f "$TMP/fakehome"/.local/state/standup/pending-*.json
out=$(run "$TMP/fmt-rc.log")
echo "$out" | grep -q 'formatter exited 1' ||
  failures+=("non-zero formatter exit was not logged: $out")
# MarkdownV2 escapes the dashes, so match the escaped form Telegram receives.
call "$TMP/fmt-rc.log" 1 | grep -q 'partial\\-should\\-not\\-publish' &&
  failures+=("partial formatter stdout reached Telegram despite non-zero exit")
call "$TMP/fmt-rc.log" 1 | grep -q 'dart_defines\|dart\\_defines' ||
  failures+=("raw fallback missing after formatter non-zero exit")

# Unknown STANDUP_FORMATTER falls back to claude with a warning.
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
[ -n "${CLAUDE_CALLED:-}" ] && touch "$CLAUDE_CALLED"
printf '📋 *Daily Standup*\n\n*#alpha*\n• Build config: dart_defines from production.env\n\n1 project.\n'
SH
chmod +x "$TMP/stub/claude"
: > "$TMP/agent.args"
rm -f "$TMP/claude.called"
out=$(STANDUP_FORMATTER=foo AGENT_LOG="$TMP/agent.args" CLAUDE_CALLED="$TMP/claude.called" \
      run "$TMP/unknown-fmt.log")
[ -f "$TMP/claude.called" ] ||
  failures+=("unknown formatter did not actually run claude")
echo "$out" | grep -q "unknown formatter 'foo'; using claude" ||
  failures+=("unknown formatter did not warn and fall back to claude: $out")
[ ! -s "$TMP/agent.args" ] ||
  failures+=("unknown formatter still invoked agent")
call "$TMP/unknown-fmt.log" 1 | grep -q 'dart\\_defines' ||
  failures+=("unknown-formatter fallback did not reach Telegram")

# --- 15. Config lookup: home, repo, both, empty STANDUP_CONFIG ------------
# Restore a working formatter first.
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '📋 *Daily Standup*\n\n*#alpha*\n• Build config: dart_defines from production.env\n\n1 project.\n'
SH
chmod +x "$TMP/stub/claude"

# 15a. Both home and repo configs → refuse (AMBIGUOUS), no Telegram send.
printf 'projects_root: %s\nshare_header: "HOMECFG {date}"\n' "$TMP/projects" \
  > "$TMP/fakehome/.standup.yml"
printf 'projects_root: %s\nshare_header: "REPOCFG {date}"\n' "$TMP/projects" \
  > "$WORK/standup.yml"
rm -f "$TMP/fakehome"/.local/state/standup/pending-*.json
: > "$TMP/both.log"
set +e
out=$(run "$TMP/both.log")
rc=$?
set -e
[ "$rc" -ne 0 ] || failures+=("both configs should refuse with exit != 0")
echo "$out" | grep -qi AMBIGUOUS || echo "$out" | grep -q 'both .* exist' ||
  failures+=("both configs did not report ambiguity: $out")
[ ! -s "$TMP/both.log" ] ||
  failures+=("both-config refuse still called Telegram")
out=$(run "$TMP/both-check.log" --check)
echo "$out" | grep -q 'AMBIGUOUS' ||
  failures+=("--check did not report AMBIGUOUS when both configs exist: $out")

# 15b. STANDUP_CONFIG=<repo> overrides the ambiguity and runs.
out=$(STANDUP_CONFIG="$WORK/standup.yml" run "$TMP/cfg-override.log")
echo "$out" | grep -q "using config:.*standup.yml" ||
  failures+=("STANDUP_CONFIG override was not logged")
call "$TMP/cfg-override.log" 1 | grep -q 'REPOCFG' ||
  failures+=("STANDUP_CONFIG=<repo> did not use the repo header")

# 15c. Home only works.
rm -f "$WORK/standup.yml"
out=$(run "$TMP/home-only.log")
echo "$out" | grep -q "using config:.*\.standup.yml" ||
  failures+=("home-only config was not selected")
call "$TMP/home-only.log" 1 | grep -q 'HOMECFG' ||
  failures+=("home-only run did not use the home header")

# 15d. Repo only works; empty STANDUP_CONFIG= is treated like unset.
rm -f "$TMP/fakehome/.standup.yml"
printf 'projects_root: %s\nshare_header: "REPOCFG {date}"\n' "$TMP/projects" \
  > "$WORK/standup.yml"
out=$(STANDUP_CONFIG= run "$TMP/empty-env.log")
echo "$out" | grep -q "using config:.*standup.yml" ||
  failures+=("empty STANDUP_CONFIG= did not fall through to repo config")
call "$TMP/empty-env.log" 1 | grep -q 'REPOCFG' ||
  failures+=("empty STANDUP_CONFIG= + repo-only did not use repo header")

# --- 16. Plain-text repo_name_mapping titles ------------------------------
# A mapping value like "My Food Mate - example.com" has no "#". The formatter
# writes no title, so that plain name opens the report: it must be kept as a
# project, not dropped as a title nor refused as "no project blocks".
printf 'projects_root: %s\n' "$TMP/projects" > "$WORK/standup.yml"
cat > "$TMP/stub/ruby" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -ryaml "*|*" -e "*) exec "$REAL_RUBY" "\$@" ;;
esac
printf 'My Food Mate - example.com\n• one\n\n#beta\n• two\n'
SH

# 16a. Report opens on the plain title.
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '*My Food Mate - example.com*\n• one\n\n*#beta*\n• two\n\n2 projects\n'
SH
chmod +x "$TMP/stub/ruby" "$TMP/stub/claude"
set +e
out=$(run "$TMP/plain-first.log")
rc=$?
set -e
[ "$rc" -eq 0 ] || failures+=("plain mapping title as first project exited $rc: $out")
# Two projects, so three messages: each project, then the header with the
# buttons. Read them all; the X preview reply is not among them.
first=$(cat "$TMP/plain-first.log" | grep -v '^reply_to_message_id')
echo "$first" | grep -q 'Daily Standup' ||
  failures+=("default share_header missing above a plain first project: $first")
echo "$first" | grep -q 'My Food Mate' ||
  failures+=("plain first project was dropped as a title: $first")
echo "$first" | grep -q '\\#beta' ||
  failures+=("#beta lost next to a plain mapping title: $first")

# 16b. An invented title above the plain title goes; the project stays.
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf 'Invented Title\n\n*My Food Mate - example.com*\n• one\n\n*#beta*\n• two\n\n2 projects\n'
SH
chmod +x "$TMP/stub/claude"
out=$(run "$TMP/plain-invented.log")
first=$(call "$TMP/plain-invented.log" 1)
echo "$first" | grep -q 'Invented Title' &&
  failures+=("invented title survived above a plain mapping title: $first")
echo "$first" | grep -q 'My Food Mate' ||
  failures+=("plain project lost with an invented title above it: $first")

printf 'projects_root: %s\n' "$TMP/projects" > "$WORK/standup.yml"

# --- 17. The GitHub links are cosmetic: a bad links file costs nothing ---------
# standup.rb writes the links for X to --links-out; the morning run keeps the
# public ones in the day's state. Whatever goes wrong there — a file that is not
# JSON, an entry that is not a GitHub URL — the message still goes out, with its
# buttons, and the state records no links rather than no state.
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '*#alpha*\n• one\n\n1 project\n'
SH
for links_body in 'this is not json' '{"alpha": {"name": "a", "url": "https://gitlab.com/o/a"}}'; do
  cat > "$TMP/stub/ruby" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -ryaml "*|*" -e "*) exec "$REAL_RUBY" "\$@" ;;
esac
while [ \$# -gt 0 ]; do
  if [ "\$1" = --links-out ]; then printf '%s' '$links_body' > "\$2"; fi
  shift
done
printf '#alpha\n• one\n'
SH
  chmod +x "$TMP/stub/ruby" "$TMP/stub/claude"
  rm -f "$TMP/fakehome"/.local/state/standup/pending-*.json
  set +e
  out=$(run "$TMP/links.log")
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || failures+=("a links file holding '$links_body' failed the run ($rc): $out")
  call "$TMP/links.log" 1 | grep -q 'inline_keyboard' ||
    failures+=("a links file holding '$links_body' cost the message its buttons")
  python3 - "$TMP"/fakehome/.local/state/standup/pending-*.json <<'PYEOF' ||
import json, sys
state = json.load(open(sys.argv[1], encoding="utf-8"))
assert state.get("links") == {}, state.get("links")
PYEOF
    failures+=("a links file holding '$links_body' did not become links: {} in the state")
done

# 17b. The success path: a public link reaches the day's state and the X preview.
# The HEAD check itself is the selftest's job; here --public-links answers from
# a wrapper around a copy of the publisher, so nothing touches the network.
cat > "$TMP/stub/ruby" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -ryaml "*|*" -e "*) exec "$REAL_RUBY" "\$@" ;;
esac
while [ \$# -gt 0 ]; do
  if [ "\$1" = --links-out ]; then printf '{"alpha": {}}' > "\$2"; fi
  shift
done
printf '#alpha\n• one\n'
SH
chmod +x "$TMP/stub/ruby"
cp "$WORK/bin/standup-publish.py" "$WORK/bin/real-publish.py"
cat > "$WORK/bin/standup-publish.py" <<'PY'
import json, os, runpy, sys
if sys.argv[1:2] == ["--public-links"]:
    print(json.dumps({"alpha": {"name": "alpha-repo", "url": "https://github.com/o/alpha-repo"}}))
    sys.exit(0)
real = os.path.join(os.path.dirname(os.path.abspath(__file__)), "real-publish.py")
sys.argv[0] = real
runpy.run_path(real, run_name="__main__")
PY
rm -f "$TMP/fakehome"/.local/state/standup/pending-*.json "$TMP/links-ok.log"
set +e
out=$(run "$TMP/links-ok.log")
rc=$?
set -e
[ "$rc" -eq 0 ] || failures+=("a public link failed the run ($rc): $out")
python3 - "$TMP"/fakehome/.local/state/standup/pending-*.json <<'PYEOF' ||
import json, sys
state = json.load(open(sys.argv[1], encoding="utf-8"))
want = {"alpha": {"name": "alpha-repo", "url": "https://github.com/o/alpha-repo"}}
assert state.get("links") == want, state.get("links")
PYEOF
  failures+=("a public link did not reach the pending state")
grep -q 'alpha-repo — https://github.com/o/alpha-repo' "$TMP/links-ok.log" ||
  failures+=("the X preview did not link the public GitHub repository")

# 17c. --public-links itself failing, in each way it can: a non-zero exit, output
# that is not JSON, JSON that is not an object. And a links file standup.rb
# never wrote. Every one is a normal morning message with no links.
for mode in exit1 notjson notobject nofile; do
  cat > "$TMP/stub/ruby" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -ryaml "*|*" -e "*) exec "$REAL_RUBY" "\$@" ;;
esac
while [ \$# -gt 0 ]; do
  if [ "\$1" = --links-out ] && [ "$mode" != nofile ]; then printf '{"alpha": {}}' > "\$2"; fi
  shift
done
printf '#alpha\n• one\n'
SH
  chmod +x "$TMP/stub/ruby"
  cat > "$WORK/bin/standup-publish.py" <<PY
import os, runpy, sys
if sys.argv[1:2] == ["--public-links"]:
    mode = "$mode"
    if mode == "exit1":
        print("Traceback: boom")
        sys.exit(1)
    print("not json" if mode == "notjson" else '[1, 2]')
    sys.exit(0)
real = os.path.join(os.path.dirname(os.path.abspath(__file__)), "real-publish.py")
sys.argv[0] = real
runpy.run_path(real, run_name="__main__")
PY
  rm -f "$TMP/fakehome"/.local/state/standup/pending-*.json
  set +e
  out=$(run "$TMP/links-$mode.log")
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || failures+=("--public-links failing ($mode) failed the run ($rc): $out")
  call "$TMP/links-$mode.log" 1 | grep -q 'inline_keyboard' ||
    failures+=("--public-links failing ($mode) cost the message its buttons")
  python3 - "$TMP"/fakehome/.local/state/standup/pending-*.json <<'PYEOF' ||
import json, sys
state = json.load(open(sys.argv[1], encoding="utf-8"))
assert state.get("links") == {}, state.get("links")
PYEOF
    failures+=("--public-links failing ($mode) did not become links: {} in the state")
done
cp "$WORK/bin/real-publish.py" "$WORK/bin/standup-publish.py"
rm -f "$WORK/bin/real-publish.py"

# 17d. --public-links on a file that is not there: an empty object, exit 0.
set +e
got=$(python3 "$WORK/bin/standup-publish.py" --public-links "$TMP/no-such-links.json" 2>/dev/null)
rc=$?
set -e
[ "$rc" -eq 0 ] && [ "$got" = '{}' ] ||
  failures+=("--public-links on a missing file did not print {} and exit 0 ($rc): $got")

# --- 18. One message per project, the buttons on the frame -----------------
# Reading only: the chat gets #alpha and #beta as separate messages, then the
# header with the buttons. The closing count ("2 projects.") stays in the
# state file, where it separates the projects from share_footer, but no
# message shows it (2026-12-16). The state file still holds every project.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf 'projects_root: %s\n' "$TMP/projects" > "$WORK/standup.yml"
cat > "$TMP/stub/ruby" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -ryaml "*|*" -e "*) exec "$REAL_RUBY" "\$@" ;;
esac
printf '#alpha\n• one\n\n#beta\n• two\n'
SH
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '*#alpha*\n• one\n\n*#beta*\n• two\n\n2 projects.\n'
SH
chmod +x "$TMP/stub/ruby" "$TMP/stub/claude"
out=$(run "$TMP/split.log")
c1=$(call "$TMP/split.log" 1); c2=$(call "$TMP/split.log" 2); c3=$(call "$TMP/split.log" 3)
echo "$c1" | grep -q '\\#alpha' && ! echo "$c1" | grep -q '\\#beta' ||
  failures+=("the first message is not #alpha alone: $c1")
echo "$c2" | grep -q '\\#beta' && ! echo "$c2" | grep -q '\\#alpha' ||
  failures+=("the second message is not #beta alone: $c2")
echo "$c1$c2" | grep -q 'inline_keyboard' &&
  failures+=("a project message carries the publish buttons")
echo "$c3" | grep -q 'inline_keyboard' && echo "$c3" | grep -q 'Daily Standup' &&
  ! echo "$c3" | grep -q '2 projects' && ! echo "$c3" | grep -q '\\#alpha' ||
  failures+=("the button message is not the header alone: $c3")
python3 - "$TMP"/fakehome/.local/state/standup/pending-*.json <<'PYEOF' ||
import json, sys
text = json.load(open(sys.argv[1], encoding="utf-8"))["text"]
assert "#alpha" in text and "#beta" in text and "2 projects" in text, text
PYEOF
  failures+=("the state file no longer holds the whole report")

# 18a. With a two-tag share_footer: the footer stays on the button message,
# never in the last project's message, and no message carries the count.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf 'projects_root: %s\nshare_footer: "#buildinpublic #indiehackers"\n' "$TMP/projects" > "$WORK/standup.yml"
out=$(run "$TMP/split-footer.log")
f1=$(call "$TMP/split-footer.log" 1); f2=$(call "$TMP/split-footer.log" 2); f3=$(call "$TMP/split-footer.log" 3)
echo "$f3" | grep -q 'inline_keyboard' && echo "$f3" | grep -q 'buildinpublic' ||
  failures+=("the footer is not on the button message: $f3")
echo "$f1$f2" | grep -q 'buildinpublic' &&
  failures+=("the footer was glued to a project message: $f1 / $f2")
echo "$f1$f2$f3" | grep -q '2 projects' &&
  failures+=("a Telegram message carried the closing count: $f3")
printf 'projects_root: %s\n' "$TMP/projects" > "$WORK/standup.yml"

# 18b. A rejected project message rides on the button message — only it, so
# a long report cannot push it past Telegram's limit.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
set +e
out=$(REJECT_PROJECT=alpha run "$TMP/split-fail.log")
rc=$?
set -e
[ "$rc" -eq 0 ] || failures+=("a rejected project message failed the run ($rc): $out")
grep -q 'rides on the button message' <<<"$out" ||
  failures+=("a rejected project message was not reported: $out")
last=$(awk '/^--- end of call ---$/{n++} END{print n}' "$TMP/split-fail.log")
# The last call is the X preview reply; the one before it holds the buttons.
btn=$(call "$TMP/split-fail.log" $((last - 1)))
echo "$btn" | grep -q 'inline_keyboard' && echo "$btn" | grep -q '\\#alpha' &&
  ! echo "$btn" | grep -q '\\#beta' && ! echo "$btn" | grep -q '2 projects' ||
  failures+=("the button message is not the rejected project plus the frame: $btn")

# 18c. A splitter that dies: one message, as before, with the whole report.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
mv "$WORK/bin/standup-publish.py" "$WORK/bin/real-publish.py"
cat > "$WORK/bin/standup-publish.py" <<'PY'
import os, sys
if "--split-messages" in sys.argv:
    sys.stdout.write("#alpha\n- partial\0")
    sys.exit(1)
real = os.path.join(os.path.dirname(os.path.abspath(__file__)), "real-publish.py")
os.execv(sys.executable, [sys.executable, real] + sys.argv[1:])
PY
out=$(run "$TMP/split-crash.log")
mv "$WORK/bin/real-publish.py" "$WORK/bin/standup-publish.py"
c1=$(call "$TMP/split-crash.log" 1)
echo "$c1" | grep -q 'inline_keyboard' && echo "$c1" | grep -q '\\#alpha' &&
  echo "$c1" | grep -q '\\#beta' ||
  failures+=("a dead splitter did not leave the single message with buttons: $c1")
grep -q 'Could not split' <<<"$out" ||
  failures+=("a dead splitter was not reported: $out")

# 18d. One project: the single message it always was.
cat > "$TMP/stub/ruby" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -ryaml "*|*" -e "*) exec "$REAL_RUBY" "\$@" ;;
esac
printf '#alpha\n• one\n'
SH
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '*#alpha*\n• one\n\n1 project.\n'
SH
chmod +x "$TMP/stub/ruby" "$TMP/stub/claude"
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
out=$(run "$TMP/split-one.log")
c1=$(call "$TMP/split-one.log" 1)
echo "$c1" | grep -q 'inline_keyboard' && echo "$c1" | grep -q '\\#alpha' ||
  failures+=("a one-project day did not stay one message: $c1")

# --- 19. Private domains never reach the wire ------------------------------
# Everything curl was handed, every call, is searched: the morning message, the
# X preview reply and any alarm. A private domain in any of them is the leak.
cat > "$TMP/stub/ruby" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -ryaml "*|*" -e "*) exec "$REAL_RUBY" "\$@" ;;
esac
printf '#alpha\n• Build config: dart_defines from production.env\n\n#beta\n• Published the tool on grab.example.org\n'
SH
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '*#alpha*\n• Build config: dart_defines from production.env\n\n*#beta*\n• Published the tool on grab.example.org\n\n2 projects\n'
SH
chmod +x "$TMP/stub/ruby" "$TMP/stub/claude"
private_cfg() { # private_cfg <file> <extra yaml>
  printf 'projects_root: %s\n%s' "$TMP/projects" "$2" > "$1"
}

# 19a. A bullet naming the domain is dropped; the rest goes out with buttons.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
private_cfg "$TMP/private.yml" $'private_domains:\n  - example.org\n'
export STANDUP_CONFIG="$TMP/private.yml"
set +e; out=$(run "$TMP/private.log"); rc=$?; set -e
grep -qi 'example\.org' "$TMP/private.log" &&
  failures+=("a private domain reached Telegram")
grep -q 'inline_keyboard' "$TMP/private.log" ||
  failures+=("the filtered report did not go out with its buttons ($rc): $out")
grep -q 'dart' "$TMP/private.log" ||
  failures+=("the clean project was lost with the private one")
grep -qi 'example\.org' "$TMP"/fakehome/.local/state/standup/pending-*.json 2>/dev/null &&
  failures+=("the pending state holds a private domain; the buttons would publish it")

# 19b. share_footer joins after the filter; the last check must catch it.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
private_cfg "$TMP/private.yml" $'private_domains:\n  - example.org\nshare_footer: "more at grab.example.org"\n'
set +e; out=$(run "$TMP/footer.log"); rc=$?; set -e
[ "$rc" -ne 0 ] || failures+=("a footer naming a private domain was not refused")
grep -qi 'example\.org' "$TMP/footer.log" &&
  failures+=("a footer naming a private domain reached Telegram")
grep -q 'inline_keyboard' "$TMP/footer.log" &&
  failures+=("a refused report still went out with buttons")
grep -q 'dominio privato' "$TMP/footer.log" ||
  failures+=("the refusal was not reported on Telegram: $out")
ls "$TMP"/fakehome/.local/state/standup/pending-*.json >/dev/null 2>&1 &&
  failures+=("a refused report left a pending state behind")

# 19c. A list that is not a list: nothing sent, and it says why.
private_cfg "$TMP/private.yml" $'private_domains: example.org\n'
set +e; out=$(run "$TMP/badlist.log"); rc=$?; set -e
[ "$rc" -ne 0 ] || failures+=("a malformed private_domains was not refused")
grep -q 'inline_keyboard' "$TMP/badlist.log" &&
  failures+=("a malformed private_domains still sent the report")
# Escaped for MarkdownV2 on the wire (private\_domains), so match around it.
grep -q 'Non riesco a leggere private' "$TMP/badlist.log" ||
  failures+=("the malformed list was not reported on Telegram: $out")
unset STANDUP_CONFIG

# --- 20. The written post for X and LinkedIn ------------------------------
# With a voice guide, a second formatter call writes the post: it goes into the
# state file and into the preview reply, while the report stays as the wip.co text.
mkdir -p "$TMP/fakehome/.config/standup"
printf 'Write like a person.\n' > "$TMP/fakehome/.config/standup/post-voice.md"
cat > "$TMP/stub/claude" <<'SH'
#!/usr/bin/env bash
prompt=$(cat)
printf '%s\n%s\n--- end of prompt ---\n' "$*" "$prompt" >> "$CLAUDE_CALLED"
case "$prompt" in
  "You write one social post"*)
    # The answer the test wants, from a file: env -i in run() would split it on spaces.
    reply="Yesterday Alpha got a build config a user will never see."
    [ -f "$CLAUDE_CALLED.reply" ] && reply=$(cat "$CLAUDE_CALLED.reply")
    [ "$reply" = FAIL ] && exit 1
    printf '%s\n' "$reply" ;;
  *) printf '*#alpha*\n• Build config: dart_defines from production.env\n\n1 project.\n' ;;
esac
SH
chmod +x "$TMP/stub/claude"
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
export CLAUDE_CALLED="$TMP/claude-calls.log"; : > "$CLAUDE_CALLED"
out=$(run "$TMP/post.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
python3 - "$state_file" <<'PYEOF2' || failures+=("the written post did not reach the state file next to the report: $out")
import json, sys
s = json.load(open(sys.argv[1], encoding="utf-8"))
assert s["post"] == "Yesterday Alpha got a build config a user will never see.", s
assert "dart_defines" in s["text"], s
PYEOF2
grep -q -- '--model' "$CLAUDE_CALLED" && grep -q 'sonnet' "$CLAUDE_CALLED" ||
  failures+=("the post was not written with the post model")
grep -q 'Write like a person.' "$CLAUDE_CALLED" ||
  failures+=("the voice guide did not reach the post prompt")
preview=$(awk '/reply_to_message_id/{p=1} p' "$TMP/post.log")
echo "$preview" | grep -q 'Yesterday Alpha got a build config' ||
  failures+=("the preview reply does not show the written post")

# The PROJECTS line is data for the links, never part of the post, and it does
# not count against the limit. Here wip.co is out of reach, so no link is added.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf '%s\n%s\n' 'Alpha starts faster now.' 'PROJECTS: #alpha' > "$CLAUDE_CALLED.reply"
out=$(run "$TMP/tags.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
python3 - "$state_file" <<'PYEOF2' || failures+=("the PROJECTS line was not taken out of the post: $out")
import json, sys
s = json.load(open(sys.argv[1], encoding="utf-8"))
assert s["post"] == "Alpha starts faster now.", s
PYEOF2
grep -q 'PROJECTS: #alpha' "$TMP/tags.log" && failures+=("the PROJECTS line reached Telegram")
grep -q 'write PROJECTS:' "$CLAUDE_CALLED" || failures+=("the prompt does not ask for the PROJECTS line")

# NONE means no post: X and LinkedIn get the report, as before.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf '%s' NONE > "$CLAUDE_CALLED.reply"
out=$(run "$TMP/none.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
grep -q '"post"' "$state_file" 2>/dev/null &&
  failures+=("a NONE answer was stored as the post")
echo "$out" | grep -q 'No post today' ||
  failures+=("a day with no post was not reported: $out")

# A post in Italian (2026-12-27) is no post: the report is English and goes out.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf '%s\n%s\n' 'Ho aggiornato Alpha: ora il controllo dei prezzi toglie dalla lista ogni libro che non è più gratuito.' 'PROJECTS: #alpha' > "$CLAUDE_CALLED.reply"
out=$(run "$TMP/italian.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
grep -q '"post"' "$state_file" 2>/dev/null &&
  failures+=("a post in Italian was stored as the post")
echo "$out" | grep -q 'The post is not in English' ||
  failures+=("a post in Italian was not reported: $out")
grep -q 'Write the post in English' "$CLAUDE_CALLED" ||
  failures+=("the prompt does not ask for English")

# The same NONE with a leading space and a full stop, as a model may write it.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf '%s' ' NONE.' > "$CLAUDE_CALLED.reply"
out=$(run "$TMP/none2.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
grep -q '"post"' "$state_file" 2>/dev/null &&
  failures+=("a NONE with a leading space was stored as the post")

# A post, then the model changes its mind and ends with NONE (2026-12-16):
# the last word wins, and none of it reaches the preview.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf 'Alpha starts faster now.\n\nPROJECTS: #alpha\n\nWait, that product name is missing from the guide, so I must leave the project out.\n\nNONE' > "$CLAUDE_CALLED.reply"
out=$(run "$TMP/none3.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
[ -n "$state_file" ] || failures+=("a post that ends with NONE cost the day its report: $out")
grep -q '"post"' "$state_file" 2>/dev/null &&
  failures+=("a post that ends with NONE was stored as the post")
grep -q 'Wait, that product' "$TMP/none3.log" &&
  failures+=("the model's second thoughts reached Telegram")
echo "$out" | grep -q 'No post today' ||
  failures+=("a post that ends with NONE was not reported as no post: $out")

# Second thoughts with no PROJECTS line and a NONE in a code fence: the
# closing fence must not hide the NONE.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf 'Wait, nothing here is user-facing.\n\n```\nNONE\n```' > "$CLAUDE_CALLED.reply"
out=$(run "$TMP/none4.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
[ -n "$state_file" ] || failures+=("a fenced final NONE cost the day its report: $out")
grep -q '"post"' "$state_file" 2>/dev/null &&
  failures+=("a fenced final NONE was stored as the post")
grep -q 'nothing here is user-facing' "$TMP/none4.log" &&
  failures+=("the text before a fenced NONE reached Telegram")
echo "$out" | grep -q 'No post today' ||
  failures+=("a fenced final NONE was not reported as no post: $out")

# A final "none." in lower case is still NONE.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf 'Alpha starts faster now.\n\nnone.' > "$CLAUDE_CALLED.reply"
out=$(run "$TMP/none5.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
[ -n "$state_file" ] || failures+=("the none5 case cost the day its report: $out")
grep -q '"post"' "$state_file" 2>/dev/null &&
  failures+=("a final lower-case none. was stored as the post")

# A last sentence that starts with "None" is prose, not NONE: the post stays.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf 'Alpha starts faster now.\nNone of the old screens changed.\nPROJECTS: #alpha' > "$CLAUDE_CALLED.reply"
out=$(run "$TMP/none-prose.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
grep -q '"post"' "$state_file" 2>/dev/null ||
  failures+=("a post whose last sentence starts with None was dropped: $out")

# Text after the PROJECTS line, with no NONE: the format is broken, no post.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf 'Alpha starts faster now.\nPROJECTS: #alpha\nActually, one more thing.' > "$CLAUDE_CALLED.reply"
out=$(run "$TMP/stray.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
[ -n "$state_file" ] || failures+=("a stray PROJECTS line cost the day its report: $out")
grep -q '"post"' "$state_file" 2>/dev/null &&
  failures+=("a post with text after its PROJECTS line was stored as the post")
grep -q 'one more thing' "$TMP/stray.log" &&
  failures+=("the text after a stray PROJECTS line reached Telegram")
echo "$out" | grep -q 'PROJECTS line that is not its last line' ||
  failures+=("a post with text after its PROJECTS line was not reported: $out")

# Two drafts, each with its own PROJECTS line: only the last one is removed,
# so the first still marks the answer as broken.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf 'Alpha starts faster now.\nPROJECTS: #alpha\nAlpha opens faster now.\nPROJECTS: #alpha' > "$CLAUDE_CALLED.reply"
out=$(run "$TMP/twodrafts.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
[ -n "$state_file" ] || failures+=("the twodrafts case cost the day its report: $out")
grep -q '"post"' "$state_file" 2>/dev/null &&
  failures+=("an answer with two drafts was stored as the post")
echo "$out" | grep -q 'PROJECTS line that is not its last line' ||
  failures+=("an answer with two drafts was not reported: $out")

# NONE, then the PROJECTS line the format asks for: still no post.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf 'Alpha starts faster now.\n\nWait, there is nothing new for users.\nNONE\nPROJECTS: #alpha' > "$CLAUDE_CALLED.reply"
out=$(run "$TMP/none-tags.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
[ -n "$state_file" ] || failures+=("a NONE before the PROJECTS line cost the day its report: $out")
grep -q '"post"' "$state_file" 2>/dev/null &&
  failures+=("a NONE before the PROJECTS line was stored as the post")

# Tags before the prose: the format is broken, no post.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf 'PROJECTS: #alpha\nAlpha starts faster now.' > "$CLAUDE_CALLED.reply"
out=$(run "$TMP/tags-first.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
[ -n "$state_file" ] || failures+=("tags before the prose cost the day its report: $out")
grep -q '"post"' "$state_file" 2>/dev/null &&
  failures+=("an answer with its tags before the prose was stored as the post")

# A valid post whose PROJECTS line is followed by a closing fence is still a post.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf 'Alpha starts faster now.\nPROJECTS: #alpha\n```' > "$CLAUDE_CALLED.reply"
out=$(run "$TMP/tags-fence.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
grep -q '"post"' "$state_file" 2>/dev/null ||
  failures+=("a post with a fence after its PROJECTS line was dropped: $out")

# Over the limit, counted in characters: X and LinkedIn get the report.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf '%s' $(printf 'è%.0s' $(seq 1501)) > "$CLAUDE_CALLED.reply"
out=$(run "$TMP/long.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
grep -q '"post"' "$state_file" 2>/dev/null &&
  failures+=("a post over 1500 characters was stored")
echo "$out" | grep -q '1501 characters, over the limit' ||
  failures+=("an overlong post was not reported in characters: $out")
# 1000 two-byte characters are 2000 bytes, and still a post.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf '%s%s' 'The app is now ' $(printf 'è%.0s' $(seq 985)) > "$CLAUDE_CALLED.reply"
out=$(run "$TMP/accent.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
grep -q '"post"' "$state_file" 2>/dev/null ||
  failures+=("a post of 1000 accented characters was counted in bytes and dropped")

# A failed second call is said as such, and the day still goes out.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
printf '%s' FAIL > "$CLAUDE_CALLED.reply"
out=$(run "$TMP/postfail.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
[ -n "$state_file" ] || failures+=("a failed post call cost the day its report: $out")
grep -q '"post"' "$state_file" 2>/dev/null && failures+=("a failed post call stored a post")
echo "$out" | grep -q 'no answer from the formatter' ||
  failures+=("a failed post call was reported as a day with no post: $out")

# A post that names a private domain is dropped, and the report still goes out.
rm -f "$TMP"/fakehome/.local/state/standup/pending-*.json
private_cfg "$TMP/private.yml" $'private_domains:\n  - example.org\n'
export STANDUP_CONFIG="$TMP/private.yml"
printf '%s' 'Alpha moved to grab.example.org' > "$CLAUDE_CALLED.reply"
out=$(run "$TMP/privpost.log")
state_file=$(compgen -G "$TMP/fakehome/.local/state/standup/pending-*.json" | head -1) || state_file=""
[ -n "$state_file" ] || failures+=("a private post cost the day its report: $out")
grep -qi 'example\.org' "$TMP/privpost.log" &&
  failures+=("a post naming a private domain reached Telegram")
grep -q '"post"' "$state_file" 2>/dev/null &&
  failures+=("a post naming a private domain was stored")
rm -f "$CLAUDE_CALLED.reply"
unset STANDUP_CONFIG CLAUDE_CALLED
rm -f "$TMP/fakehome/.config/standup/post-voice.md"

if [ ${#failures[@]} -eq 0 ]; then
  echo 'ok: the report reaches Telegram escaped, retries unescaped, and refuses to send what it could not filter'
else
  printf 'FAIL: %s\n' "${failures[@]}" >&2
  exit 1
fi
