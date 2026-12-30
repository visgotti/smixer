#!/bin/bash
# Tests sound-guard's own functions against real processes:  ./guard/test.sh
# Only the text of `pmset -g assertions` is written here, in the form macOS 26.3 prints it.
cd "$(dirname "$0")" || exit 1
. ./sound-guard

ran=0 failed=0
is() { # what, expected, actual
  ran=$((ran + 1))
  [ "$2" = "$3" ] && return
  failed=$((failed + 1)); echo "FAILED: $1"; echo "  expected [$2]"; echo "  got      [$3]"
}

stream() { # owner, owner's name, program the stream is for
  printf '   pid %s(%s): [0x0001a67f00018b58] 07:14:49 PreventUserIdleSystemSleep named: "com.apple.audio.BuiltInSpeakerDevice.context.preventuseridlesleep"  \n\tCreated for PID: %s. \n\tResources: audio-out BuiltInSpeakerDevice \n' "$1" "$2" "$3"
}

sleep 60 & playing=$!
bash -c 'exec -a /Applications/smixer.app/Contents/MacOS/smixer sleep 60' & mixer=$!
true & ended=$!; wait "$ended"
# A parent that never collects its child: the child ends at once and stays a zombie.
coproc_file=$(mktemp -t sound-guard-test) # volatile-ok: one id, read back two lines below
perl -e '$c = fork // die; exit 0 unless $c; open F, ">", shift; print F $c; close F; sleep 60' "$coproc_file" & parent=$!
until [ -s "$coproc_file" ]; do sleep 0.1; done
zombie=$(cat "$coproc_file"); rm -f "$coproc_file"
trap 'kill "$playing" "$mixer" "$parent" 2>/dev/null' EXIT
sleep 0.3

# Whose streams count: the sound service's, each program once, and nobody else's assertions.
text=$(stream 186 coreaudiod 501; stream 186 coreaudiod 19263; stream 186 coreaudiod 501
       stream 742 bluetoothd 777; printf '   pid 27523(node): [0x1] 10:44:35 NoIdleSleepAssertion named: "Download in progress"  \n')
is 'the programs the service holds a stream for' $'501\n19263' "$(echo "$text" | stream_owners)"
is 'no streams at all' '' "$(printf 'Assertion status system-wide:\n' | stream_owners)"
# pmset cuts long names in the middle of a letter, and awk stops reading at such a byte in a UTF-8 terminal.
is 'streams listed after a broken letter' 19263 \
   "$(export LANG=en_US.UTF-8; { printf '   pid 415(WindowServer): "\xe2\x80s Magic Keyboard"\n'; stream 186 coreaudiod 19263; } | stream_owners 2>&1)"

# Who is gone and who is listening.
is 'the zombie really is one' Z "$(ps -o stat= -p "$zombie" | cut -c1)"
look <<< "$(printf '%s\n' "$playing" "$ended" "$zombie" "$mixer")"
is 'ended programs' " $ended $zombie " "$GONE"
is 'programs playing, without the mixer' " $playing " "$PLAYING"
look < /dev/null
is 'nothing gone when nothing is held' ' ' "$GONE"

# Whether the service answers, asked with real commands in place of the two questions and shorter waits.
FIRST=1 OTHER=2 MORE=1
says() { if answers; then echo answers; else echo hung; fi; }
is 'answered at once'                      answers "$(ASK_SOUND=(true);     ASK_OTHER=(false);    says)"
is 'answered late, on a slow Mac'          answers "$(ASK_SOUND=(sleep 1.6); ASK_OTHER=(true);     says)"
is 'only the sound question unanswered'    hung    "$(ASK_SOUND=(sleep 61); ASK_OTHER=(true);     says)"
is 'neither question answered'             answers "$(ASK_SOUND=(sleep 62); ASK_OTHER=(sleep 63); says)"
is 'no question left running'              ''      "$(pgrep -f '^sleep 6[123]$')"

# Gone in both looks, so a program that ended between them is not a stuck stream.
is 'seen twice' ' 7 9 ' "$(in_both ' 5 7 9 ' ' 7 9 12 ')"
is 'a different one each time' ' ' "$(in_both ' 5 ' ' 7 ')"
is 'one id inside another' ' ' "$(in_both ' 19 ' ' 1926 ')"

# The size `top` prints.
is '98M+'  98    "$(echo '98M+' | megabytes)"
is '38G'   38912 "$(echo '38G' | megabytes)"
is '9216K' 9     "$(echo '9216K-' | megabytes)"

# When to restart: at once if nobody listens, and past the limit whoever listens.
is 'nobody listening'            restart "$(decide ' ' 30)"
is 'somebody listening, small'   wait    "$(decide ' 501 ' 249)"
is 'somebody listening, at 250'  restart "$(decide ' 501 ' 250)"

echo "$((ran - failed)) of $ran passed"
[ "$failed" = 0 ]
