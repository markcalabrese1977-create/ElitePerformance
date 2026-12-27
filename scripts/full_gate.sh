#!/bin/bash
# The full gate, run ONCE at a final head: default test plan on the Oct 30 fixture (or $GATE_FIXTURE), then a Release device build.
# Prints wall time per phase (Debug build, test run, Release build) and the 10 slowest tests from the xcresult.
#
# Usage: scripts/full_gate.sh [tag]      Env: GATE_FIXTURE (default: the 2026-10-30 backup in ~/Downloads), OUT_DIR
# Exit: the test run's exit if nonzero (run_bounded.sh: 1 FAIL, 2 CRASH/HANG/TIMEOUT, 3 build problem), else the Release build's; 5 = another gate holds the lock.

# One gate at a time: a mkdir lock holding the owner's PID. A live holder -> exit 5 before OUT_DIR is touched; a dead holder's lock is taken over.
LOCK="${TMPDIR:-/tmp}/ep_gate.lock"
take_lock() { mkdir "$LOCK" 2>/dev/null && echo $$ > "$LOCK/pid"; }
if ! take_lock; then
  HOLDER="$(cat "$LOCK/pid" 2>/dev/null)"
  if [ -n "$HOLDER" ] && kill -0 "$HOLDER" 2>/dev/null; then
    echo "gate lock $LOCK is held by PID $HOLDER ($(ps -o command= -p "$HOLDER" 2>/dev/null)); exiting"
    exit 5
  fi
  echo "gate lock $LOCK was held by PID ${HOLDER:-unknown}, which is not running; taking it over"
  rm -rf "$LOCK"
  take_lock || { echo "could not take gate lock $LOCK; exiting"; exit 5; }
fi
release_lock() { [ "$(cat "$LOCK/pid" 2>/dev/null)" = "$$" ] && rm -rf "$LOCK"; }
# Stop every process the gate started (run_bounded.sh, xcodebuild, the simulator test host...), deepest first, so an interrupted gate
# leaves nothing running behind it. The children run in the background and are waited for below: bash only runs a trap while it is in `wait`.
kill_tree() { local c; for c in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$c"; kill "$c" 2>/dev/null; done; }
cleanup() { release_lock; kill_tree $$; }
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

cd "$(dirname "$0")/.." || exit 3
TAG="${1:-full}"
OUT_DIR="${OUT_DIR:-${TMPDIR:-/tmp}/ep_gate_$TAG}"; mkdir -p "$OUT_DIR"; export OUT_DIR
FIX="${GATE_FIXTURE:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-10-30_19-02-11.json}"
export TEST_RUNNER_EP_BACKUP_FIXTURE="$FIX"
# Angela's 1.2.2 backup and the 1.3.0 backup first launch produced (PlaceholderRefreshAngelaFixtureTests); the tests skip when absent.
A122="${GATE_ANGELA_122:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-11-20_14-25-03.json}"
A130="${GATE_ANGELA_130:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-11-20_14-29-53.json}"
[ -f "$A122" ] && export TEST_RUNNER_EP_ANGELA_122="$A122"
[ -f "$A130" ] && export TEST_RUNNER_EP_ANGELA_130="$A130"
# Angela's Nov 25 backup (before she converted with "Make every week the same"): SameEveryWeekAngelaTests; skips when absent.
A1125="${GATE_ANGELA_1125:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-11-25_19-04-35.json}"
[ -f "$A1125" ] && export TEST_RUNNER_EP_ANGELA_1125="$A1125"
# Mark's live backup (MesoComparisonTests: the Meso Summary badge agrees with the PR events on every row); the test skips when absent.
LIVE="${GATE_LIVE_BACKUP:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-11-20_17-18-55.json}"
[ -f "$LIVE" ] && export TEST_RUNNER_EP_LIVE_BACKUP="$LIVE"

# CoachingPolicyTests: `.shipped` reproduces every compound decision on Mark's and Angela's backups (golden dumps from the commit that introduced the policy).
PB1="${GATE_POLICY_MARK:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-11-22_09-28-39.json}"; PB2="${GATE_POLICY_ANGELA:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-11-27_19-06-39.json}"
PG1="$HOME/Downloads/EP_policy_golden_mark_v3.json"; PG2="$HOME/Downloads/EP_policy_golden_angela_1127_v2.json"
if [ -f "$PB1" ] && [ -f "$PB2" ] && [ -f "$PG1" ] && [ -f "$PG2" ]; then export TEST_RUNNER_EP_POLICY_BACKUPS="$PB1,$PB2" TEST_RUNNER_EP_POLICY_GOLDEN="$PG1,$PG2"; fi
# SameEveryWeekReferenceTests.test_property_onTheRealBackups_forEveryKeptLetter: the golden test's backups PLUS Angela's Nov 20 19:37 and Nov 25 19:04 backups (the
# Hammer Curl reproducer: before her conversion) and Mark's Nov 25 18:57 backup. Only files that exist are listed.
SW_LIST=""
for f in "${PB1:-}" "${PB2:-}" "${GATE_SW_ANGELA_1120:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-11-20_19-37-34.json}" "${GATE_SW_ANGELA_1125:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-11-25_19-04-35.json}" "${GATE_SW_MARK_1125:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-11-25_18-57-55.json}"; do
  [ -f "$f" ] && SW_LIST="${SW_LIST:+$SW_LIST,}$f"
done
[ -n "$SW_LIST" ] && export TEST_RUNNER_EP_SW_BACKUPS="$SW_LIST"
# LaunchCheckTests: a first launch of this build (every startup backfill, completion flags cleared, as after a restore) changes no completed session
# on Mark's Nov 22, Nov 25 18:57 and Nov 28 16:42 backups and Angela's Nov 27 19:06 backup. Only files that exist are listed.
LC_LIST=""
for f in "${PB1:-}" "${GATE_SW_MARK_1125:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-11-25_18-57-55.json}" "${GATE_LC_MARK_1128:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-11-28_16-42-11.json}" "${PB2:-}"; do
  [ -f "$f" ] && LC_LIST="${LC_LIST:+$LC_LIST,}$f"
done
[ -n "$LC_LIST" ] && export TEST_RUNNER_EP_LAUNCH_BACKUPS="$LC_LIST"
# WaveGuardConvertedBlockTests: Angela's Dec 3 backup (a converted block: Lower C propagation reaches Dec 10 .. the Jan 28 deload) and Mark's Dec 2 backup
# (a wave block: every guarded path stays refused, nothing changes). Each test skips when its file is absent.
A1203="${GATE_ANGELA_1203:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-12-03_18-30-54.json}"; [ -f "$A1203" ] && export TEST_RUNNER_EP_ANGELA_1203="$A1203"
M1202="${GATE_MARK_1202:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-12-02_19-01-47.json}"; [ -f "$M1202" ] && export TEST_RUNNER_EP_MARK_1202="$M1202"
# Scheduled-block ship rule: Mark's Dec 8 11:21 backup (his seeded wave block): every startup pass leaves every planned session, item and load as it was,
# a scheduled block never changes it, and his curl customs agree with the built-ins. Needs the file; the test skips without it.
M1121=""
for f in "${GATE_MARK_1121:-}" "$HOME/Library/Mobile Documents/com~apple~CloudDocs/ElitePerformance_Backup_v1_2026-12-08_11-21-33.json" "$HOME/Downloads/ElitePerformance_Backup_v1_2026-12-08_11-21-33.json" "/tmp/ep_fixtures/mark_1208_1121.json"; do
  [ -n "$f" ] && [ -f "$f" ] && { M1121="$f"; break; }
done
[ -n "$M1121" ] && export TEST_RUNNER_EP_MARK_1121="$M1121"
# Mark's Dec 8 backups (StubTests / PreparedWaveProgramTests): 08:59 is the Tuesday-morning state the schedule-then-activate test (EP_MARK_1208) needs;
# 14:39 and 15:29 are the work-phone backups (EP_MARK_1439, EP_MARK_1529). The 10:29 accidental-deload backup (EP_MARK_1208B) is not on this Mac.
for pair in "EP_MARK_1208:${GATE_MARK_1208:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-12-08_08-59-13.json}" \
            "EP_MARK_1208B:${GATE_MARK_1208B:-}" \
            "EP_MARK_1439:${GATE_MARK_1439:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-12-08_14-39-31.json}" \
            "EP_MARK_1529:${GATE_MARK_1529:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-12-08_15-29-45.json}"; do
  [ -f "${pair#*:}" ] && export "TEST_RUNNER_${pair%%:*}=${pair#*:}"
done
# PlaceholderRefreshSkippedPredecessorBackupTests: Mark's Dec 16 17:21 backup with the Dec 17 Pull B skipped; the launch pass at Dec 18 06:36 leaves the Dec 30 Pull B loads
# at 97.5 / 85 / 35 (the earlier rule lowered them to 90 / 77 / 30). The test skips when the file is absent.
M1216="${GATE_MARK_1216:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-12-16_17-21-10.json}"; [ -f "$M1216" ] && export TEST_RUNNER_EP_MARK_1216="$M1216"
# FinishOnceRealBackupTests: Mark's Dec 18 18:16 backup; the Dec 19 Legs A logged at its plan and finished four ways (normal, Reduced, walked away then
# launched, a load-override reason) with the clock pinned to Dec 19/20 2026. The tests skip when the file is absent.
F1218="${GATE_FINISH_1218:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-12-18_18-16-16.json}"; [ -f "$F1218" ] && export TEST_RUNNER_EP_FINISH_1218="$F1218"
# NextMesoProgramSessionsTests / MesoVerdictFallbackTests: Angela's Dec 15 19:07 backup (a converted block with two added sessions). Skips when absent.
for f in "${GATE_ANGELA_1215:-}" "$HOME/Downloads/Angela_ElitePerformance_Backup_v1_2026-12-15_19-07-31.json" "$HOME/Library/Mobile Documents/com~apple~CloudDocs/Angela_ElitePerformance_Backup_v1_2026-12-15_19-07-31.json"; do
  [ -n "$f" ] && [ -f "$f" ] && { export TEST_RUNNER_EP_ANGELA_1215="$f"; break; }
done
# StillAheadAngelaBackupTests: Angela's Dec 25 20:33 backup, seen 3 days later with nothing logged; a Flexible block changes no planned load,
# note or date. FlexibleOrderAngelaBackupTests: the same backup, sessions finished late and out of calendar order. They skip when absent.
A1225="${GATE_ANGELA_1225:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-12-25_20-33-52.json}"; [ -f "$A1225" ] && export TEST_RUNNER_EP_ANGELA_1225="$A1225"
# SkipHandForwardBackupTests and FlexibleOrderAngelaBackupTests' cases on Mark's own block: his Dec 25 20:31 backup. They skip when absent.
M1225="${GATE_MARK_1225:-$HOME/Downloads/ElitePerformance_Backup_v1_2026-12-25_20-31-48.json}"; [ -f "$M1225" ] && export TEST_RUNNER_EP_MARK_1225="$M1225"
export TEST_CAP="${TEST_CAP:-900}"  # a full test run takes 550-590s, past run_bounded.sh's 480s default; a caller's TEST_CAP still wins
scripts/run_bounded.sh > "$OUT_DIR/full.out" 2>&1 &
wait $!
TEST_RC=$?
grep -E "^\[phase\]|^== |^VERDICT" "$OUT_DIR/full.out"
# Tests that skipped (a pinned fixture was absent, or the test skips itself): named, so a silent gap is never read as a pass.
SKIPPED="$(grep -hE "^Test Case .* skipped " "$OUT_DIR/test.log" 2>/dev/null | sed -E "s/^Test Case '-\[ElitePerformanceTests\.([^ ]+) ([^]]+)\]'.*/\1.\2/" | sort -u)"
echo "== SKIPPED tests: $(printf '%s' "$SKIPPED" | grep -c .)"
[ -n "$SKIPPED" ] && printf '%s\n' "$SKIPPED" | sed 's/^/   skipped: /'

REL_START=$SECONDS
xcodebuild build -configuration Release -project ElitePerformance.xcodeproj -scheme ElitePerformance \
  -destination "generic/platform=iOS" -derivedDataPath "$OUT_DIR/rel" CODE_SIGNING_ALLOWED=NO EP_ALLOW_DIRTY=1 > "$OUT_DIR/rel.log" 2>&1 &
wait $!
RC=$?
echo "[phase] release build $((SECONDS - REL_START))s (exit $RC)"

echo "== 10 slowest tests"
XCR="$(ls -dt "$OUT_DIR"/DD/Logs/Test/*.xcresult 2>/dev/null | head -1)"
if [ -n "$XCR" ] && xcrun xcresulttool get test-results tests --path "$XCR" > "$OUT_DIR/tests.json" 2>/dev/null; then
  python3 - "$OUT_DIR/tests.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
rows=[]
def walk(n,path):
    if n.get("nodeType")=="Test Case":
        dur=n.get("durationInSeconds")
        if dur is None:
            t=n.get("duration","")
            try: dur=float(str(t).split()[0].replace(",",""))
            except: dur=0
        rows.append((float(dur),n.get("name",""),path))
    for c in n.get("children",[]) or []: walk(c,path+[n.get("name","")])
for n in d.get("testNodes",[]): walk(n,[])
for dur,name,path in sorted(rows,reverse=True)[:10]: print(f"{dur:8.2f}s  {path[-1] if path else ''}.{name}")
PY
else
  grep -hE "^Test Case .* (passed|failed) \(" "$OUT_DIR/test.log" 2>/dev/null \
    | sed -E "s/^Test Case '-\[(.*)\]' (passed|failed) \(([0-9.]+) seconds\)\./\3s  \1/" | sort -rn | head -10
fi
echo "GATE: tests exit $TEST_RC, release exit $RC"
[ "$TEST_RC" -ne 0 ] && exit "$TEST_RC"
exit "$RC"
