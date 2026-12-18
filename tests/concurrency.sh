#!/bin/zsh
# Multi-process scenarios (R02) against the fake desktop. Never touches Skydive.
# Usage: tests/concurrency.sh [path/to/sky]
set -u
SKY=${1:-${0:A:h}/../.build/release/sky}
export SKY_TEST_FAKE=1
export SKY_HOME=$(mktemp -d "${TMPDIR:-/tmp}/sky-conc.XXXXXX")
export TMPDIR=$SKY_HOME  # isolates the upstream-compat lock path too
pass=0; fail=0
ok()  { print "ok   $1"; pass=$((pass+1)); }
bad() { print "FAIL $1"; fail=$((fail+1)); }
j()   { python3 -I -c "import json,sys; d=json.loads(sys.argv[1]); v=($2); print(' '.join(map(str,v)) if isinstance(v,tuple) else v)" "$3"; }
reset_fake() { rm -f $SKY_HOME/fake-*(N); }

# S02/S03 — 8 sessions at once: all answered, never overlapping, served in arrival order.
reset_fake
export SKY_TEST_WORK_MS=250
for i in 1 2 3 4 5 6 7 8; do
  $SKY run --json --quiet "task $i" > $SKY_HOME/out.$i 2>/dev/null &
  print $! > $SKY_HOME/pid.$i
  sleep 0.08
done
wait
oks=0; for i in 1 2 3 4 5 6 7 8; do [[ $(j _ "d['ok']" "$(cat $SKY_HOME/out.$i)") == True ]] && oks=$((oks+1)); done
[[ $oks == 8 ]] && ok "S03 8 concurrent sessions all answered" || bad "S03 only $oks/8 answered"
grep -q OVERLAP $SKY_HOME/fake-log && bad "S02 tasks overlapped" || ok "S02 no two tasks overlapped"
python3 -I - $SKY_HOME <<'EOF2' && ok "S03 FIFO: served in ticket order" || bad "S03 not FIFO"
import json,sys,os
h=sys.argv[1]
pid_ticket={}
for i in range(1,9):
    d=json.load(open(f"{h}/out.{i}")); pid=open(f"{h}/pid.{i}").read().strip()
    pid_ticket[pid]=d["queue"]["ticket"]
starts=[l.split()[1] for l in open(f"{h}/fake-log") if l.startswith("start")]
t=[pid_ticket[p] for p in starts]
sys.exit(0 if t==sorted(t) and len(set(t))==8 else 1)
EOF2
# Serialised: each start is after the previous end.
python3 -I - $SKY_HOME/fake-log <<'EOF' && ok "S02 strictly serialised (start ≥ previous end)" || bad "S02 not serialised"
import sys
ev=[l.split() for l in open(sys.argv[1])]
last_end=0
for e in ev:
    if e[0]=="start":
        if int(e[2]) < last_end: sys.exit(1)
    if e[0]=="end": last_end=int(e[2])
EOF
pos=$(j _ "d['queue']['position']" "$(cat $SKY_HOME/out.8)")
[[ $pos -ge 1 ]] && ok "S02 last caller saw a queue position ($pos)" || bad "S02 position $pos"
ans=$(j _ "d['answer']" "$(cat $SKY_HOME/out.3)")
[[ $ans == fake-$(cat $SKY_HOME/pid.3) ]] && ok "S12 each caller got its own answer (marker match)" || bad "S12 answer $ans"

# S04 — --no-wait while busy: exit 75, retryable, nothing sent.
reset_fake; export SKY_TEST_WORK_MS=1500
$SKY run --quiet "holder" >/dev/null 2>&1 & h=$!
sleep 0.4
out=$($SKY run --json --quiet --no-wait "impatient" 2>/dev/null); rc=$?
[[ $rc == 75 && $(j _ "d['kind'],d['retryable'],d['submitted']" "$out") == "busy True False" ]] \
  && ok "S04 --no-wait: busy, retryable, not submitted" || bad "S04 rc=$rc $out"
wait $h

# S08 — Ctrl-C while queued: cancelled, nothing sent.
reset_fake
$SKY run --quiet "holder" >/dev/null 2>&1 & h=$!
sleep 0.3
$SKY run --json --quiet "waiter" > $SKY_HOME/w.out 2>/dev/null & w=$!
sleep 0.4; kill -INT $w; wait $w; rc=$?
[[ $rc == 130 && $(j _ "d['kind'],d['submitted']" "$(cat $SKY_HOME/w.out)") == "cancelled False" ]] \
  && ok "S08 Ctrl-C in queue: cancelled, nothing sent" || bad "S08 rc=$rc $(cat $SKY_HOME/w.out)"
wait $h

# S10 — a waiter is SIGKILLed: its ticket is cleaned and the next waiter still runs.
reset_fake
$SKY run --quiet "holder" >/dev/null 2>&1 & h=$!
sleep 0.3
$SKY run --quiet "doomed" >/dev/null 2>&1 & d=$!
sleep 0.2
$SKY run --json --quiet "survivor" > $SKY_HOME/s.out 2>/dev/null & s=$!
sleep 0.2; kill -9 $d 2>/dev/null
wait $h; wait $s
[[ $(j _ "d['ok']" "$(cat $SKY_HOME/s.out)") == True ]] && ok "S10 killed waiter doesn't block the queue" || bad "S10 $(cat $SKY_HOME/s.out)"
left=$(ls $SKY_HOME/queue | wc -l | tr -d ' ')
[[ $left == 0 ]] && ok "S10 stale ticket removed" || bad "S10 $left tickets left"

# S11 — holder SIGKILLed mid-task: Skydive still "working", next caller must wait, not overlap.
reset_fake; export SKY_TEST_WORK_MS=3000
$SKY run --quiet "long" >/dev/null 2>&1 & h=$!
sleep 0.5; kill -9 $h; wait $h 2>/dev/null
out=$($SKY run --json --quiet --queue-timeout 1.5 "next" 2>/dev/null); rc=$?
[[ $rc == 75 && $(j _ "d['kind'],d['submitted']" "$out") == "queue_timeout False" ]] \
  && ok "S11 task still running after holder died: next caller waits, never overlaps" || bad "S11 rc=$rc $out"
rm -f $SKY_HOME/fake-busy; export SKY_TEST_WORK_MS=100
out=$($SKY run --json --quiet "next" 2>/dev/null)
[[ $(j _ "d['ok']" "$out") == True ]] && ok "S11 runs once Skydive is idle again" || bad "S11b $out"

# S05 — queue timeout while another session holds the slot.
reset_fake; export SKY_TEST_WORK_MS=2500
$SKY run --quiet "holder" >/dev/null 2>&1 & h=$!
sleep 0.3
out=$($SKY run --json --quiet --queue-timeout 1 "late" 2>/dev/null); rc=$?
[[ $rc == 75 && $(j _ "d['kind'],d['retryable']" "$out") == "queue_timeout True" ]] && ok "S05 queue timeout, retryable" || bad "S05 rc=$rc $out"
wait $h

# Interop — the upstream skydive-mac-cli lock counts as a holder, both ways.
reset_fake; export SKY_TEST_WORK_MS=100
python3 -I -c "
import fcntl,os,sys,time
fd=os.open(os.path.join(sys.argv[1],'upstream.lock'),os.O_CREAT|os.O_RDWR,0o600)
fcntl.flock(fd,fcntl.LOCK_EX); time.sleep(2)" $SKY_HOME & u=$!
sleep 0.3
out=$($SKY run --json --quiet --no-wait "while upstream runs" 2>/dev/null); rc=$?
[[ $rc == 75 ]] && ok "interop: upstream CLI holding its lock blocks sky" || bad "interop rc=$rc $out"
out=$($SKY run --json --quiet "after upstream" 2>/dev/null)
[[ $(j _ "d['ok']" "$out") == True ]] && ok "interop: sky waits for upstream, then runs" || bad "interop2 $out"
wait $u

# S09 — detach, then wait by id; status and jobs read the journal.
reset_fake; export SKY_TEST_WORK_MS=100
out=$($SKY run --json --quiet --detach "detached" 2>/dev/null); rc=$?
id=$(j _ "d['job']['id']" "$out")
[[ $rc == 2 && $(j _ "d['kind'],d['submitted']" "$out") == "pending True" ]] && ok "S09 --detach returns a job id after sending" || bad "S09 rc=$rc $out"
out=$($SKY wait $id --json --quiet 2>/dev/null)
[[ $(j _ "d['ok'],d['job']['state']" "$out") == "True done" ]] && ok "S09 sky wait <id> gets the answer, no resend" || bad "S09 wait $out"
[[ $(grep -c '^start' $SKY_HOME/fake-log) == 1 ]] && ok "S09 the task was sent exactly once" || bad "S09 sent $(grep -c '^start' $SKY_HOME/fake-log) times"
$SKY jobs --quiet | grep -q $id && ok "jobs lists the job" || bad "jobs"
$SKY status $id --json | grep -q '"state" : "done"' && ok "status <id> reads the journal" || bad "status id"

# Guard (usability r1, T1): --detach returns right after sending while the task keeps working.
reset_fake; export SKY_TEST_WORK_MS=3000
t0=$(python3 -I -c 'import time;print(time.time())')
out=$($SKY run --json --quiet --detach "slow one" 2>/dev/null)
dt=$(python3 -I -c "import time;print(round(time.time()-$t0,2))")
id=$(j _ "d['job']['id']" "$out")
python3 -I -c "import sys; sys.exit(0 if $dt < 1.5 else 1)" && ok "G1 --detach returned in ${dt}s while the task runs" || bad "G1 --detach took ${dt}s"
out=$($SKY wait $id --json --quiet --timeout 1 2>/dev/null); rc=$?
[[ $rc == 2 && $(j _ "d['kind'],d['job']['state']" "$out") == "pending working" ]] && ok "G1 wait before it finishes: pending, working" || bad "G1 early wait rc=$rc $out"
out=$($SKY wait $id --json --quiet --timeout 10 2>/dev/null)
[[ $(j _ "d['ok']" "$out") == True ]] && ok "G1 wait after: answered" || bad "G1 late wait $out"
$SKY status $id --json 2>/dev/null | grep -q '"fake" : true' && ok "G2 status <job> says fake" || bad "G2 status lacks fake"
export SKY_TEST_WORK_MS=100

# Usage errors are exit 64 and never queue.
$SKY run --json --quiet >/dev/null 2>&1; [[ $? == 64 ]] && ok "usage error exit 64" || bad "usage"

rm -rf $SKY_HOME
print "\n$pass passed, $fail failed"
exit $(( fail > 0 ))
