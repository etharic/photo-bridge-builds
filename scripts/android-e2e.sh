#!/usr/bin/env bash
# The real Android sender on an emulated phone sends camera files through the real relay code to the Receiver's real code.
set -euo pipefail
cd "$(dirname "$0")/.."
W=$PWD/e2e; R=$W/report; PK=com.etharic.photobridge.phone; SRC=receiver/app/src; CAM=/sdcard/DCIM/Camera
mkdir -p "$R" "$W/pixel" "$W/media"
say() { echo "== $*" | tee -a "$R/result.txt"; }
if [ "$1" = build ]; then
  curl -sfL -o "$W/json.jar" https://repo1.maven.org/maven2/org/json/json/20240303/json-20240303.jar
  command -v kotlinc >/dev/null || { curl -sfL -o "$W/k.zip" https://github.com/JetBrains/kotlin/releases/download/v2.2.0/kotlin-compiler-2.2.0.zip; unzip -q "$W/k.zip" -d "$W"; PATH=$W/kotlinc/bin:$PATH; }
  kotlinc -nowarn -cp "$W/json.jar" $SRC/main/java/com/etharic/photobridge/{Relay,Store,Shelf,Api,Devices}.kt receiver/shared/com/etharic/photobridge/Seal.kt $SRC/test/java/com/etharic/photobridge/MapRecords.kt tools/DevServer.kt -include-runtime -d "$W/server.jar" & K=$!
  (cd receiver && bash gradlew --console=plain -q :phone:assembleDebug); wait $K
  pip install -q pillow piexif
  python3 - "$W/media" <<'P'
import sys,os,piexif
from PIL import Image
d=sys.argv[1]
def photo(name,colour):
    place={piexif.GPSIFD.GPSLatitudeRef:b"N",piexif.GPSIFD.GPSLatitude:((10,1),(0,1),(0,1)),piexif.GPSIFD.GPSLongitudeRef:b"E",piexif.GPSIFD.GPSLongitude:((20,1),(0,1),(0,1))}
    Image.new("RGB",(1200,900),colour).save(f"{d}/{name}",exif=piexif.dump({"0th":{},"Exif":{piexif.ExifIFD.DateTimeOriginal:b"2026:05:01 10:00:00"},"GPS":place}))
photo("OLD_1.jpg","navy"); photo("NEW_1.jpg","green"); photo("SCREENSHOT.jpg","red"); photo("DOWNLOAD.jpg","gray")
open(f"{d}/BIG_1.mp4","wb").write(os.urandom(300_000_000))
P
  exit
fi
SRV=; REL=
finish() { c=$?; adb logcat -d > "$R/logcat.txt" 2>/dev/null || true; adb exec-out run-as $PK cat files/phone.log > "$R/phone.log" 2>/dev/null || true; adb exec-out screencap -p > "$R/last.png" || true
  adb shell dumpsys jobscheduler $PK > "$R/jobs.txt" || true; tail -20 "$R/phone.log" || true; pkill -f DevServerKt || true; pkill -f wrangler || true; exit $c; }
trap finish EXIT
bad() { say "FAILED: $*"; exit 1; }
wait_for() { local what=$1 n=$2; shift 2; for _ in $(seq "$n"); do "$@" && return; sleep 1; done; bad "$what"; }
have() { [ "$(cd "$W/pixel/Pictures/P3" 2>/dev/null && sha256sum -- * 2>/dev/null | cut -d' ' -f1 | grep -c "$(sha256sum "$W/media/$1" | cut -d' ' -f1)")" = 1 ]; }
give() { adb push "$W/media/$1" "$2/$1" >/dev/null; adb shell content call --uri content://media --method scan_volume --arg external_primary >/dev/null 2>&1 || true; }
indexed() { adb shell content query --uri content://media/external/file --projection _display_name | grep -q "$1"; }
job() { adb shell cmd jobscheduler run $PK 1 >> "$R/jobs-run.txt" 2>&1 || true; } # without -f: Android checks the charger and the Wi-Fi itself
sent() { job; have "$1"; }

echo 'RELAY_KEY=test-key' > relay/.dev.vars
(cd relay && npx --yes wrangler@4 dev --local --ip 0.0.0.0 --port 8787 > "$R/relay.log" 2>&1) &
wait_for "the relay did not start" 90 curl -s -o /dev/null http://127.0.0.1:8787/
SECRET=$(python3 -c "import secrets;print(secrets.token_hex(32))")
INVITE=P3 BACKLOG=on java -cp "$W/server.jar:$W/json.jar" com.etharic.photobridge.DevServerKt "$W/pixel" http://127.0.0.1:8787 test-key "$SECRET" >> "$R/server.log" 2>&1 &
wait_for "the receiver did not start" 20 test -s "$W/pixel/invite"
LINK="photobridge://join?u=http://10.0.2.2:8787&r=test-key&k=$(cat "$W/pixel/invite")"

adb shell svc wifi enable; adb shell svc data enable; adb shell dumpsys battery set ac 1; adb shell mkdir -p $CAM /sdcard/DCIM/Screenshots
give OLD_1.jpg $CAM; give SCREENSHOT.jpg /sdcard/DCIM/Screenshots; give DOWNLOAD.jpg /sdcard/Download
wait_for "the phone did not index its photos" 60 indexed OLD_1.jpg
adb install -r receiver/phone/build/outputs/apk/debug/phone-debug.apk >/dev/null
adb shell settings put global hide_error_dialogs 1
adb shell am start -W -a android.intent.action.VIEW -d "'$LINK'" $PK >/dev/null
joined() { adb exec-out run-as $PK cat files/phone.log 2>/dev/null | grep -q "joined as"; }
wait_for "the invitation was not accepted" 40 joined; sleep 2
adb exec-out screencap -p > "$R/1-permission.png"
for p in READ_EXTERNAL_STORAGE READ_MEDIA_IMAGES READ_MEDIA_VIDEO ACCESS_MEDIA_LOCATION; do adb shell pm grant $PK android.permission.$p 2>/dev/null || true; done
adb shell dumpsys deviceidle whitelist +$PK >/dev/null; sleep 4
adb exec-out screencap -p > "$R/2-ready.png"
scheduled() { adb shell dumpsys jobscheduler $PK | grep -q "JOB #.*$PK"; }
wait_for "nothing was scheduled" 20 scheduled
adb shell input keyevent KEYCODE_HOME; adb shell input keyevent KEYCODE_SLEEP
say "joined with a one-time invitation; the app is closed and the screen is off"

give NEW_1.jpg $CAM; wait_for "the new photo was not indexed" 30 indexed NEW_1.jpg
wait_for "the new photo did not arrive" 90 sent NEW_1.jpg; wait_for "the older photo did not arrive" 60 sent OLD_1.jpg
say "photos arrived bit for bit, with their place"

give BIG_1.mp4 $CAM; wait_for "the video was not indexed" 60 indexed BIG_1.mp4
before=$(grep -c "PUT " "$R/server.log"); started() { job; [ "$(grep -c "PUT " "$R/server.log")" -gt "$before" ]; }
wait_for "the video did not start" 90 started
adb shell svc wifi disable; sleep 8; at=$(grep -c "PUT " "$R/server.log")
have BIG_1.mp4 && bad "the video was too quick for this test"
adb shell dumpsys connectivity | grep -E "NetworkAgentInfo.*(CELLULAR|MOBILE)" | head -2 | cut -c1-200 > "$R/mobile.txt" || true
adb shell ping -c 1 -W 5 10.0.2.2 >/dev/null 2>&1 && say "mobile data worked meanwhile" || say "NOTE: mobile data did not work, so this proves less"
for _ in 1 2 3 4; do job; sleep 5; done
[ "$(grep -c "PUT " "$R/server.log")" = "$at" ] || bad "something was sent on mobile data"
say "Wi-Fi went off in the middle of a video: nothing more was sent"
# With its screen off, the emulated phone does not look for its Wi-Fi again, so it is woken until it has it.
adb shell svc wifi enable; adb shell input keyevent KEYCODE_WAKEUP
wifi() { adb shell cmd wifi connect-network AndroidWifi open >/dev/null 2>&1 || true; adb shell cmd wifi status 2>/dev/null | grep -q "Wifi is connected"; }
wait_for "the emulated Wi-Fi did not come back" 60 wifi; adb shell input keyevent KEYCODE_SLEEP; say "Wi-Fi is back, the screen is off again"
wait_for "the video did not finish after the Wi-Fi came back" 150 sent BIG_1.mp4
say "the video continued and arrived bit for bit"

n=$(grep -c "PUT " "$R/server.log"); for _ in 1 2 3; do job; sleep 4; done
[ "$(grep -c "PUT " "$R/server.log")" = "$n" ] || bad "something was sent twice"
[ "$(ls "$W/pixel/Pictures/P3" | wc -l)" = 3 ] || bad "other files than the camera's were sent: $(ls "$W/pixel/Pictures/P3")"
adb shell input keyevent KEYCODE_WAKEUP; adb shell wm dismiss-keyguard; adb shell am start -W -n $PK/.MainActivity >/dev/null; sleep 3; adb exec-out screencap -p > "$R/3-done.png"
say "PASSED on Android $(adb shell getprop ro.build.version.release)"
