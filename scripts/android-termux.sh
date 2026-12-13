#!/usr/bin/env bash
# Runs the smoke tests in the Termux app on an Android emulator or device
# (over adb). Unlike a Termux container, the app runs under Android's
# seccomp filter, which kills a process that makes a forbidden system call.
#
#   scripts/android-termux.sh termux.apk pdftools-termux.deb
#
# The Termux APK must be debuggable, as the GitHub builds are, for run-as.
# The tests run from Termux's login shell on its first start.
set -euo pipefail

apk=$1
deb=$2
tmp=/data/local/tmp/pdftools
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
termux() { adb shell run-as com.termux "$@"; } # in Termux's data directory

cat > "$work/test.sh" <<'EOF'
set -euo pipefail
echo "Android $(/system/bin/getprop ro.build.version.release) (API $(/system/bin/getprop ro.build.version.sdk)), $(uname -m)"
grep -q '^Seccomp:[[:space:]]*2' /proc/self/status || { echo "no seccomp filter: not in the Termux app"; exit 1; }
cd ~
dpkg -i pdftools.deb
mkdir -p src
tar -xf src.tar -C src
cd src
pdftools version
bash scripts/smoke.sh "$PREFIX/bin/pdftools"
# Termux builds for Android 10 and later start programs through the system
# linker (termux-exec), which loads only position-independent executables.
linker=/system/bin/linker64
[ -e "$linker" ] || linker=/system/bin/linker
"$linker" "$PREFIX/bin/pdftools" version
printf '#!%s/bin/sh\nexec %s %s "$@"\n' "$PREFIX" "$linker" "$PREFIX/bin/pdftools" > ~/pdftools-linker
chmod +x ~/pdftools-linker
bash scripts/smoke.sh ~/pdftools-linker
# serve --open runs termux-open-url through the linker too.
printf '#!%s/bin/sh\necho "$1" > %s/opened\n' "$PREFIX" "$HOME" > "$PREFIX/bin/termux-open-url"
chmod +x "$PREFIX/bin/termux-open-url"
~/pdftools-linker serve --port 8129 --open > /dev/null &
for _ in $(seq 100); do [ -s ~/opened ] && break; sleep 0.1; done
kill $!
grep ":8129" ~/opened
EOF
# Termux can start more than one login shell; mkdir lets only one run the tests.
cat > "$work/.bash_profile" <<'EOF'
if mkdir ~/test.started 2> /dev/null; then
	bash ~/test.sh > ~/test.log 2>&1
	echo $? > ~/test.status
fi
EOF
tar -cf "$work/src.tar" scripts/smoke.sh tests/fixtures
cp "$deb" "$work/pdftools.deb"

adb install -r "$apk" > /dev/null
adb shell rm -rf "$tmp"
adb shell mkdir -p "$tmp"
for f in test.sh .bash_profile src.tar pdftools.deb; do
	adb push "$work/$f" "$tmp/$f" > /dev/null
	adb shell chmod 644 "$tmp/$f"
done
termux mkdir -p files/home
for f in test.sh .bash_profile src.tar pdftools.deb; do
	termux cp "$tmp/$f" "files/home/$f"
done

adb shell wm dismiss-keyguard > /dev/null 2>&1 || true
adb shell am start -n com.termux/.app.TermuxActivity > /dev/null
status=
for _ in $(seq 1 300); do
	status=$(termux cat files/home/test.status 2> /dev/null | tr -d '\r' || true)
	[ -n "$status" ] && break
	sleep 2
done
termux cat files/home/test.log 2> /dev/null | tr -d '\r' || true
if [ "$status" != 0 ]; then
	echo "tests in Termux failed (status '${status:-none}')"
	adb logcat -d | grep -i -E 'seccomp|SIGSYS|com\.termux' | tail -40 || true
	exit 1
fi
