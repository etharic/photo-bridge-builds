#!/usr/bin/env bash
# The real iPhone app in a simulator sends real library items through the real relay code to the Receiver's real code. Runs on the build Mac.
set -euo pipefail
cd "$(dirname "$0")/.."
W=$PWD/e2e; R=$W/report; ID=com.etharic.photobridge; SRC=receiver/app/src
mkdir -p "$R" "$W/pixel" "$W/media"
say() { echo "== $*" | tee -a "$R/result.txt"; }
# The app's own log says why each connection ended.
applog() { cat "$(xcrun simctl get_app_container "$UDID" $ID data)/Library/Application Support/sender.log" > "$R/app.log" 2>/dev/null || true; }
bad() { say "FAILED: $*"; exit 1; }

command -v kotlinc >/dev/null || brew install -q kotlin >/dev/null
curl -sfL -o "$W/json.jar" https://repo1.maven.org/maven2/org/json/json/20240303/json-20240303.jar
kotlinc -nowarn -cp "$W/json.jar" $SRC/main/java/com/etharic/photobridge/{Relay,Store,Shelf,Api,Devices}.kt receiver/shared/com/etharic/photobridge/Seal.kt $SRC/test/java/com/etharic/photobridge/MapRecords.kt tools/DevServer.kt -include-runtime -d "$W/server.jar" &
KC=$!
UDID=$(xcrun simctl list devices available -j | python3 -c "
import sys,json
d=json.load(sys.stdin)['devices']
print([x['udid'] for k in sorted(d) if 'iOS' in k for x in d[k] if x['name'].startswith('iPhone')][-1])")
xcrun simctl boot "$UDID" || true
(cd sender && xcodebuild -project PhotoBridge.xcodeproj -scheme PhotoBridge -configuration Debug -sdk iphonesimulator -destination "id=$UDID" \
  -derivedDataPath ../derived-sim build-for-testing > "$R/xcodebuild-sim.log" 2>&1) || { grep error: "$R/xcodebuild-sim.log"; exit 1; }
APP=$(ls -d derived-sim/Build/Products/Debug-iphonesimulator/PhotoBridge.app)
wait $KC
xcrun simctl bootstatus "$UDID" >/dev/null

# Media: a HEIC, a JPEG, and a real MP4 padded to 200 MB with an empty box, so it needs four chunks.
xcrun simctl io "$UDID" screenshot "$W/s.png" >/dev/null
sips -s format heic "$W/s.png" --out "$W/media/A.heic" >/dev/null
sips -s format jpeg "$W/s.png" --out "$W/media/B.jpg" >/dev/null
xcrun simctl io "$UDID" recordVideo --codec h264 -f "$W/media/C.mp4" & REC=$!; sleep 6; kill -INT $REC; wait $REC || true
python3 - "$W/media/C.mp4" <<'P'
import sys,os,struct
with open(sys.argv[1],'ab') as f:
    n=200_000_000; f.write(struct.pack('>I',n)+b'free'+os.urandom(n-8))
P
xcrun simctl addmedia "$UDID" "$W"/media/*

PB_BACKLOG=
SECRET=$(python3 -c "import secrets;print(secrets.token_hex(32))")
echo 'RELAY_KEY=test-key' > relay/.dev.vars
(cd relay && npx --yes wrangler@4 dev --local --port 8787 > "$R/relay.log" 2>&1) &
for _ in $(seq 60); do curl -s -o /dev/null http://127.0.0.1:8787/ && break; sleep 1; done
serve() { java -cp "$W/server.jar:$W/json.jar" com.etharic.photobridge.DevServerKt "$W/pixel" http://127.0.0.1:8787 test-key $SECRET >> "$R/server.log" 2>&1 & SRV=$!; sleep 3; kill -0 $SRV || bad "receiver did not start"; }
link() { echo "photobridge://pair?u=http://127.0.0.1:8787&r=test-key&k=${1:-$SECRET}"; }
# app [secret]: (re)opens the app. install [secret]: installs it first and allows photo access.
app() { xcrun simctl terminate "$UDID" $ID 2>/dev/null || true; SIMCTL_CHILD_PB_BACKLOG="$PB_BACKLOG" SIMCTL_CHILD_PB_PAIR="$(link "${1:-}")" xcrun simctl launch "$UDID" $ID >/dev/null; }
# Installs the app, opens it paired as given, and answers the photo access question.
install() { (cd sender && TEST_RUNNER_PB_BACKLOG="$PB_BACKLOG" TEST_RUNNER_PB_PAIR="$(link "${1:-}")" xcodebuild -project PhotoBridge.xcodeproj -scheme PhotoBridge -destination "id=$UDID" -derivedDataPath ../derived-sim test-without-building >> "$R/uitest.log" 2>&1) || bad "could not allow photo access"; }
shot() { xcrun simctl io "$UDID" screenshot "$R/$1.png" >/dev/null; }
received() { python3 -c "
import json;print(sum(x['state']=='received' for x in json.load(open('$W/pixel/records.json'))))" 2>/dev/null || echo 0; }
check() { # every original's SHA-256 must be among the received files; prints both lists for the report
  (cd "$W/media" && shasum -a 256 -- *) > "$R/sha-iphone.txt"; (cd "$W/pixel/Camera" && shasum -a 256 -- *) > "$R/sha-pixel.txt" 2>/dev/null || return 1
  python3 - "$R/sha-iphone.txt" "$R/sha-pixel.txt" <<'P'
import sys
sent,got=[{l.split()[0] for l in open(f)} for f in sys.argv[1:3]]
sys.exit(0 if sent and sent<=got else 1)
P
}

trap 'kill $SRV 2>/dev/null || true; applog; cp ~/Library/Logs/DiagnosticReports/PhotoBridge* "$R/" 2>/dev/null || true; ls -la "$W/pixel/Camera" > "$R/files.txt" 2>/dev/null || true; shot last || true' EXIT
serve
WRONG=$(printf '0%.0s' $(seq 64)); install $WRONG; app $WRONG
for _ in $(seq 45); do applog; grep -q "refused this pairing" "$R/app.log" && break; sleep 2; done
grep -q "refused this pairing" "$R/app.log" || bad "the app never got as far as being refused, so this proves nothing"
grep -q PUT "$R/server.log" && bad "a request with the wrong key was let in"
say "wrong key refused"; shot wrong-key

app
for _ in $(seq 240); do grep -q 'PUT .*67108864' "$R/server.log" && break; sleep .25; done
kill -9 $SRV; say "server killed during the big video ($(received) received so far)"; sleep 4
serve; app
for _ in $(seq 40); do check && break; sleep 2; done
check || bad "not every original arrived intact"
applog; grep -q "the Pixel warns: Test warning" "$R/app.log" || bad "the Pixel's battery warning did not reach the app"
say "all originals arrived byte for byte after the interruption"; sleep 8; shot done
N=$(received); F=$(ls "$W/pixel/Camera" | wc -l); P=$(grep -c PUT "$R/server.log")
app; sleep 10
[ "$(grep -c PUT "$R/server.log")" = "$P" ] || bad "opening the app again sent something again"
say "opening the app again sent nothing"
rm -f "$W"/pixel/Camera/*                       # as after Free up space
applog; cp "$R/app.log" "$R/app-before-reinstall.log"
xcrun simctl uninstall "$UDID" $ID; install; app
for _ in $(seq 45); do applog; [ "$(grep -c "looking for new items" "$R/app.log")" -ge 3 ] && grep -q "new files" "$R/app.log" && break; sleep 2; done; sleep 10
[ "$(grep -c PUT "$R/server.log")" = "$P" ] || bad "a lost ledger caused repeats"
say "a reinstalled app rebuilt its ledger and sent nothing, with the Pixel's copies gone"; shot reinstalled
# The same library again, as photos older than the start date, with an empty Pixel: nothing until the Pixel allows it, then everything.
kill $SRV; rm -rf "$W/pixel"; mkdir -p "$W/pixel"; PB_BACKLOG=1; serve; P=$(grep -c PUT "$R/server.log")
xcrun simctl uninstall "$UDID" $ID; install; app; sleep 12
[ "$(grep -c PUT "$R/server.log")" = "$P" ] || bad "older photos were sent before the Pixel allowed it"
say "older photos wait until they are allowed"
# The Pixel takes older photos at once, but keeps them back from Google Photos; the iPhone goes on to another app meanwhile.
kill $SRV; export BACKLOG=trial; touch "$W/pixel/hold"; serve; app; sleep 3; xcrun simctl launch "$UDID" com.apple.Preferences >/dev/null
held() { python3 -c "
import json;print(sum(x['state']=='held' for x in json.load(open('$W/pixel/records.json'))))" 2>/dev/null || echo 0; }
for _ in $(seq 60); do [ "$(held)" = "$N" ] && break; sleep 2; done
[ "$(held)" = "$N" ] || bad "only $(held) of $N older photos were taken in"
[ -z "$(ls "$W/pixel/Camera" 2>/dev/null)" ] || bad "Google Photos got older photos before their turn"
applog; [ "$(grep -c "did not answer" "$R/app.log")" = 0 ] || bad "an older photo was turned away"
rm "$W/pixel/hold"; for _ in $(seq 30); do check && break; sleep 1; done
check || bad "not every older photo reached Google Photos intact"
say "older photos were taken in with another app open, and handed over later without the iPhone"
say "the trial's older photos arrived byte for byte"; sleep 5; shot older
kill $SRV; export BACKLOG=on; serve; P=$(grep -c PUT "$R/server.log"); app; sleep 12; app; sleep 8; applog
[ "$(grep -c PUT "$R/server.log")" = "$P" ] || bad "the photos of the trial were sent again"
[ "$(grep -c "every older photo is listed" "$R/app.log")" = 1 ] || bad "the end of the older photos was not remembered"
say "after the trial, nothing was sent twice"
# The phone of someone in the family joins with a one-time invitation; a second one with the same photos sends none of them.
kill $SRV; rm -rf "$W/pixel"; mkdir -p "$W/pixel"; export BACKLOG=off INVITE=P2; PB_BACKLOG=; serve
join() { echo "photobridge://join?u=http://127.0.0.1:8787&r=test-key&k=$(cat "$W/pixel/$1")"; }
link() { join "$INV"; }
INV=invite; xcrun simctl uninstall "$UDID" $ID; install; app; sleep 5; applog
grep -q "\] paired" "$R/app.log" || bad "the invitation was not accepted"
fam() { python3 - "$W/media" "$W/pixel/Pictures/P2" <<'P'
import sys,os,hashlib
def all(d): return {hashlib.sha256(open(os.path.join(d,f),'rb').read()).hexdigest() for f in os.listdir(d)} if os.path.isdir(d) else set()
a,b=all(sys.argv[1]),all(sys.argv[2]); sys.exit(0 if a and a<=b else 1)
P
}
for _ in $(seq 60); do fam && break; sleep 2; done; shot family
fam || bad "the family phone's photos did not reach their own folder"
[ -z "$(ls "$W/pixel/Camera" 2>/dev/null)" ] || bad "a family photo went among the owner's"
say "a phone joined by invitation, and its photos reached their own folder"
sleep 5; P=$(grep -c PUT "$R/server.log"); INV=invite2; xcrun simctl uninstall "$UDID" $ID; install; app
for _ in $(seq 40); do applog; [ "$(grep -c "was already on the Pixel" "$R/app.log")" -ge 3 ] && break; sleep 2; done; sleep 5; applog
[ "$(grep -c PUT "$R/server.log")" = "$P" ] || bad "a new phone sent photos that were already here"
say "a new phone with the same photos sent none of them again"
say "PASSED: $N items, $F files"
