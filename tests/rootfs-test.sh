#!/bin/sh
# shellcheck disable=SC2034,SC2009  # STORE_* are read by the sourced lib.sh
# Runs inside openwrt/rootfs:mips_24kc (under QEMU user mode) with the built
# packages unpacked over it: checks that the binaries run on the router's
# userland, and drives pirate-radio's scripts against mock radios.

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   - $*"; }
nok() { FAIL=$((FAIL + 1)); echo "FAIL - $*"; }
near() { [ $(($1 - $2)) -ge -1 ] && [ $(($1 - $2)) -le 1 ]; }
check() {
	local desc="$1"
	shift
	if "$@"; then ok "$desc"; else nok "$desc"; fi
}
has() { grep -q -- "$2" "$1" 2>/dev/null; }

T=/tmp/pirate-test
rm -rf "$T"
mkdir -p "$T"

echo "# binaries on the target userland"
# No USB bus in the container: hackrf_info gets as far as libusb's init.
check "hackrf_info runs" sh -c 'hackrf_info 2>&1 | grep -q -e "hackrf_info version" -e "hackrf_init()"'
check "hackrf_sweep runs" sh -c 'hackrf_sweep -h 2>&1 | grep -q "Usage"'
check "hackrf_sweep takes -P estimate (the survey job uses it)" sh -c 'hackrf_sweep -h 2>&1 | grep -q -- "-P estimate"'
check "hackrf_transfer runs" sh -c 'hackrf_transfer -h 2>&1 | grep -q "Usage"'
check "SoapySDR loads the HackRF module" sh -c 'SoapySDRUtil --info 2>&1 | grep -q "Available factories.*hackrf"'
check "SoapySDR loads the RTL-SDR module" sh -c 'SoapySDRUtil --info 2>&1 | grep -q "Available factories.*rtlsdr"'
check "SoapySDRServer runs" sh -c 'SoapySDRServer --help 2>&1 | grep -q "Soapy Server"'
check "rtl_433 runs" sh -c 'rtl_433 -V 2>&1 | grep -q "rtl_433 version"'
check "rtl_power runs" sh -c 'rtl_power 2>&1 | grep -q "No frequency range provided"'
check "rtl_ais runs" sh -c 'rtl_ais -x 2>&1 | grep -q "rtl_ais"'
check "rtl_433-soapy runs (ISM on the HackRF)" sh -c 'rtl_433-soapy -V 2>&1 | grep -q "rtl_433 version"'
# The web UI's receiver (the Listen page): with --sim it serves a simulated
# radio, so it runs here with no SDR. A plain request is told what the port
# is for; a WebSocket one is upgraded (RFC 6455's own example key and answer).
# ws_ask <request>: what the port answers within 3 s, to $T/ws.out
ws_ask() {
	(printf '%b' "$1"; sleep 2) | nc 127.0.0.1 18073 > "$T/ws.out" 2>/dev/null &
	local pid=$!
	sleep 3
	kill "$pid" 2>/dev/null
	wait "$pid" 2>/dev/null
}
pirate-websdr --sim --port 18073 > "$T/websdr.out" 2>&1 &
wsd=$!
sleep 2
check "pirate-websdr runs (simulated radio)" kill -0 "$wsd"
ws_ask 'GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n'
check "pirate-websdr: a plain HTTP request is answered 426" sh -c "head -n 1 $T/ws.out | grep -q ' 426 '"
ws_ask 'GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n'
check "pirate-websdr: a WebSocket handshake is accepted" grep -q 's3pPLMBiTxaQ9kYGzzhZRbK+xOo=' "$T/ws.out"
check "pirate-websdr: and greeted (hello, protocol 1)" grep -q '"type":"hello","proto":1' "$T/ws.out"
ws_ask 'GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: http://elsewhere.example\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n'
check "pirate-websdr: another site's page is refused (403)" sh -c "head -n 1 $T/ws.out | grep -q ' 403 '"
kill "$wsd" 2>/dev/null
i=0
while kill -0 "$wsd" 2>/dev/null && [ $i -lt 10 ]; do sleep 1; i=$((i + 1)); done
check "pirate-websdr stops on TERM" sh -c "! kill -0 $wsd 2>/dev/null"
kill -KILL "$wsd" 2>/dev/null
[ "$FAIL" = 0 ] || sed 's/^/  pirate-websdr: /' "$T/websdr.out"
# readsb-soapy and AIS-catcher link libraries (libzstd, ...) this QEMU test
# rootfs does not carry; the full-source build already proves they compile and
# link, and the mock-decoder argument tests below cover how they are driven.
check "shell has 64-bit arithmetic" [ $((20000000 * 3600)) = 72000000000 ]

echo "# lib.sh"
. /lib/functions.sh
. /usr/share/pirate-radio/lib.sh
check "to_hz 433.92M" [ "$(pirate_to_hz 433.92M)" = 433920000 ]
check "to_hz 2.4G" [ "$(pirate_to_hz 2.4G)" = 2400000000 ]
check "to_hz 100k" [ "$(pirate_to_hz 100k)" = 100000 ]
check "to_hz 1090000000" [ "$(pirate_to_hz 1090000000)" = 1090000000 ]
check "to_hz rejects 12abc" sh -c '. /usr/share/pirate-radio/lib.sh; ! pirate_to_hz 12abc'
b=$(pirate_secs_to_boundary hour)
e=$((3600 - $(date +%s) % 3600))
check "seconds to the next hour ($b)" near "$b" "$e"
b=$(pirate_secs_to_boundary day)
e=$((86400 - $(date +%s) % 86400))
check "seconds to midnight ($b, UTC)" near "$b" "$e"

# Two radios on a fake USB bus, plus a root hub that must be ignored.
mkusb() {
	mkdir -p "$T/sys/bus/usb/devices/$1"
	echo "$2" > "$T/sys/bus/usb/devices/$1/idVendor"
	echo "$3" > "$T/sys/bus/usb/devices/$1/idProduct"
	[ -n "$4" ] && echo "$4" > "$T/sys/bus/usb/devices/$1/serial"
	[ -n "$5" ] && echo "$5" > "$T/sys/bus/usb/devices/$1/product"
}
mkusb usb1 1d6b 0002
mkusb 1-1 0bda 2838 00000001 RTL2838UHIDIR
mkusb 1-2 1d50 6089 0000000000000000a06063c8234e925f "HackRF One"
export PIRATE_SYSFS="$T/sys"
check "finds both radios" [ "$(pirate_usb_radios | wc -l)" = 2 ]
check "rtlsdr present" pirate_radio_present rtlsdr
check "hackrf present" pirate_radio_present hackrf
check "HackRF product name" sh -c '. /usr/share/pirate-radio/lib.sh; pirate_usb_radios | grep -q "^hackrf 1d50:6089 0000000000000000a06063c8234e925f HackRF One$"'

# A fake /proc/mounts: card in or out.
export PIRATE_PROC="$T/proc"
mkdir -p "$PIRATE_PROC" /mnt/sdcard
card_out() { echo "rootfs / rootfs rw 0 0" > "$PIRATE_PROC/mounts"; }
card_in() { card_out; echo "/dev/sda1 /mnt/sdcard exfat rw,noatime 0 0" >> "$PIRATE_PROC/mounts"; }

cp /etc/config/pirate-radio "$T/pirate-radio.default"
card_out
config_load pirate-radio
pirate_storage_load
check "no card -> nocard" [ "$(pirate_storage_state)" = nocard ]
card_in
check "card in -> ok" [ "$(pirate_storage_state)" = ok ]
STORE_MIN_FREE_MB=999999999
check "card full -> full" [ "$(pirate_storage_state)" = full ]

echo "# mock radios"
M="$T/mock"
mkdir -p "$M"
mock() {
	{
		echo '#!/bin/sh'
		echo "echo \"\$(basename \"\$0\") \$*\" >> $T/calls.log"
		echo 'trap "exit 0" TERM INT'
		cat
	} > "$M/$1"
	chmod +x "$M/$1"
}
# Its messages on stderr as the real one's; MOCK_SWEEP_FAIL (a file) makes it fail.
mock hackrf_sweep <<-'EOF'
	[ -e "${MOCK_SWEEP_FAIL:-/nonexistent}" ] && { echo "hackrf_open() failed: Resource busy (-1000)" >&2; exit 1; }
	echo "call hackrf_sample_rate_set(20.000 MHz)" >&2
	case " $* " in *" -1 "*) echo "2026-10-24, 12:00:00, 1000000, 6000000, 1000000.00, 20, -60.1, -61.2"; echo "Total sweeps: 1 in 0.80275 seconds (1.25 sweeps/second)" >&2; exit 0 ;; esac
	while :; do echo "2026-10-24, 12:00:00, 1000000, 6000000, 1000000.00, 20, -60.1"; echo "1 total sweeps completed, 1.00 sweeps/second" >&2; sleep 1; done
EOF
mock rtl_power <<-'EOF'
	case " $* " in *" -1 "*) echo "2026-10-24, 12:00:00, 24000000, 26000000, 250000, 4, -30.1"; exit 0 ;; esac
	while :; do echo "2026-10-24, 12:00:00, 24000000, 26000000, 250000, 4, -30.1"; sleep 1; done
EOF
mock hackrf_transfer <<-'EOF'
	f=; n=
	while [ $# -gt 0 ]; do case "$1" in -r) f=$2; shift ;; -n) n=$2; shift ;; esac; shift; done
	if [ -n "$n" ]; then head -c 4096 /dev/zero > "$f"; exit 0; fi
	while :; do head -c 4096 /dev/zero >> "$f"; sleep 1; done
EOF
mock rtl_sdr <<-'EOF'
	for f; do :; done
	while :; do head -c 4096 /dev/zero >> "$f"; sleep 1; done
EOF
mock rtl_433 <<-'EOF'
	f=
	for a; do case "$a" in json:*) f=${a#json:} ;; esac; done
	while :; do echo '{"time":"2026-10-24T12:00:00Z","model":"Mock-Sensor","id":1}' >> "$f"; sleep 1; done
EOF
# ISM on the HackRF uses the SoapySDR-enabled rtl_433-soapy binary.
mock rtl_433-soapy <<-'EOF'
	f=
	for a; do case "$a" in json:*) f=${a#json:} ;; esac; done
	while :; do echo '{"time":"2026-10-24T12:00:00Z","model":"Mock-Sensor","id":1}' >> "$f"; sleep 1; done
EOF
mock rtl_ais <<-'EOF'
	while :; do echo '!AIVDM,1,1,,A,13u?etPv2;0n:dDPwUM1U1Cb069D,0*23' >&2; sleep 1; done
EOF
mock dump1090 <<-'EOF'
	while :; do echo '{ "now" : 1, "aircraft" : [ { "hex" : "abc123" } ] }' > /var/run/dump1090/aircraft.json; sleep 1; done
EOF
# ADS-B on the HackRF: readsb-soapy writes the same aircraft.json dump1090 does.
mock readsb-soapy <<-'EOF'
	while :; do echo '{ "now" : 1, "aircraft" : [ { "hex" : "def456" } ] }' > /var/run/dump1090/aircraft.json; sleep 1; done
EOF
# AIS on the HackRF: AIS-catcher prints NMEA on stdout (the job logs it).
mock AIS-catcher <<-'EOF'
	while :; do echo '!AIVDM,1,1,,B,13u?etPv2;0n:dDPwUM1U1Cb069D,0*24'; sleep 1; done
EOF
mock uhttpd <<-'EOF'
	while :; do sleep 1; done
EOF
mock SoapySDRServer <<-'EOF'
	while :; do sleep 1; done
EOF
mock pirate-websdr <<-'EOF'
	while :; do sleep 1; done
EOF
export PATH="$M:$PATH"

# set_job <section> <option=value>...
set_job() {
	local s="$1"
	shift
	for kv; do uci set "pirate-radio.$s.$kv"; done
	uci commit pirate-radio
}
# run_job <section> <seconds>: run the runner, stop it, return its output.
# SIGPIPE is ignored, as procd leaves it for the jobs it starts.
run_job() {
	sh -c 'trap "" PIPE; exec /usr/libexec/pirate-radio-job "$1"' _ "$1" > "$T/$1.out" 2>&1 &
	local pid=$!
	sleep "$2"
	kill -TERM "$pid"
	local i=0
	while kill -0 "$pid" 2>/dev/null && [ $i -lt 20 ]; do sleep 1; i=$((i + 1)); done
	if kill -0 "$pid" 2>/dev/null; then
		nok "$1: runner did not stop within 20 s of TERM"
		kill -KILL "$pid"
	else
		ok "$1: runner stops on TERM"
	fi
}
no_strays() {
	sleep 2
	! ps w | grep -v grep | grep -q "$M/"
}
DATA=/mnt/sdcard/pirate-radio
TODAY=$(date +%Y-%m-%d)
# Runtime state (/var/run/pirate-radio on the device).
export PIRATE_STATE="$T/state"
card_in

echo "# job: iq (hackrf, 12 s segments)"
set_job iq segment=12
run_job iq 30
check "iq: hackrf_transfer arguments" has "$T/calls.log" "hackrf_transfer -r $DATA/iq/$TODAY/iq-hackrf-433920000Hz-2000000sps-.*.sigmf-data -f 433920000 -s 2000000 -l 16 -g 20 -a 0"
n=$(ls "$DATA/iq/$TODAY/"*.sigmf-data 2>/dev/null | wc -l)
check "iq: at least 2 segments ($n)" [ "$n" -ge 2 ]
meta=$(ls "$DATA/iq/$TODAY/"*.sigmf-meta | head -n 1)
check "iq: SigMF datatype ci8" [ "$(jsonfilter -i "$meta" -e '@.global["core:datatype"]')" = ci8 ]
check "iq: SigMF frequency" [ "$(jsonfilter -i "$meta" -e '@.captures[0]["core:frequency"]')" = 433920000 ]
check "iq: SigMF sample rate" [ "$(jsonfilter -i "$meta" -e '@.global["core:sample_rate"]')" = 2000000 ]
check "iq: every recording has metadata" [ "$(ls "$DATA/iq/$TODAY/"*.sigmf-meta | wc -l)" = "$n" ]
check "iq: no stray receivers" no_strays

echo "# job: iq (rtlsdr)"
: > "$T/calls.log"
set_job iq radio=rtlsdr rate=2.4M gain=30
run_job iq 5
check "iq: rtl_sdr arguments" has "$T/calls.log" "rtl_sdr -d 0 -f 433920000 -s 2400000 -g 30 $DATA/iq/$TODAY/iq-rtlsdr-"
meta=$(ls -t "$DATA/iq/$TODAY/"iq-rtlsdr-*.sigmf-meta | head -n 1)
check "iq: SigMF datatype cu8 for RTL-SDR" [ "$(jsonfilter -i "$meta" -e '@.global["core:datatype"]')" = cu8 ]

echo "# job: survey (hackrf, one sweep every 5 s)"
: > "$T/calls.log"
H0=$(date +%Y%m%d-%H)
set_job survey interval=5
run_job survey 17
check "survey: hackrf_sweep arguments" has "$T/calls.log" "hackrf_sweep -f 1:6000 -w 1000000 -l 16 -g 20 -a 0 -P estimate -1"
n=$(grep -c hackrf_sweep "$T/calls.log")
check "survey: 3 or 4 sweeps in 17 s ($n)" sh -c "[ $n -ge 3 ] && [ $n -le 4 ]"
# (The hour's CSV: the next hour's too, should the job have run into it)
H1=$(date +%Y%m%d-%H)
rows=$(cat "$DATA/survey/$TODAY/sweep-hackrf-${H0}00.csv" 2> /dev/null
	[ "$H1" = "$H0" ] || cat "$DATA/survey/$TODAY/sweep-hackrf-${H1}00.csv" 2> /dev/null)
check "survey: sweeps appended to the hour's CSV" [ "$(printf '%s\n' "$rows" | grep -c '^2026')" -ge 3 ]
check "survey: a working sweep's messages stay out of the log" sh -c "! grep -q -e 'call hackrf' -e 'Total sweeps' '$T/survey.out'"
export MOCK_SWEEP_FAIL="$T/sweep-fail"
: > "$MOCK_SWEEP_FAIL"
run_job survey 13
rm -f "$MOCK_SWEEP_FAIL"
check "survey: a failed sweep is logged" has "$T/survey.out" "survey: sweep failed (exit 1):"
check "survey: with its messages" has "$T/survey.out" "hackrf_open() failed: Resource busy"
check "survey: its message file is cleaned up" [ ! -e "$PIRATE_STATE/survey.sweep-err" ]
check "survey: no write errors from the watchdog it cut short" sh -c "! grep -q 'Broken pipe' '$T/survey.out'"
set_job survey interval=0
run_job survey 4
check "survey without pause: start-up messages logged" has "$T/survey.out" "call hackrf_sample_rate_set"
check "survey without pause: progress lines are not" sh -c "! grep -q 'total sweeps completed' '$T/survey.out'"
check "survey without pause: no stray receivers" no_strays
set_job survey interval=60

echo "# job: rtlsurvey (continuous, files rotated every 12 s and compressed)"
: > "$T/calls.log"
set_job rtlsurvey interval=0 rotate=12
run_job rtlsurvey 32
check "rtlsurvey: rtl_power arguments" has "$T/calls.log" "rtl_power -d 0 -f 24M:1766M:250k -i 10 -"
check "rtlsurvey: a closed segment was compressed" sh -c "ls $DATA/rtlsurvey/$TODAY/*.csv.gz >/dev/null 2>&1"
gz=$(ls "$DATA/rtlsurvey/$TODAY/"*.csv.gz 2>/dev/null | head -n 1)
check "rtlsurvey: compressed CSV is intact" sh -c "gzip -dc '$gz' | grep -q '^2026'"
check "rtlsurvey: no stray receivers" no_strays

echo "# job: ism (two frequencies)"
: > "$T/calls.log"
uci add_list pirate-radio.ism.frequency=868M
uci commit pirate-radio
run_job ism 6
check "ism: rtl_433 arguments" has "$T/calls.log" "rtl_433 -d 0 -M time:iso:utc -M level -M protocol -F json:$DATA/ism/$TODAY/ism-$(date +%Y%m%d).json -F http:0.0.0.0:8433 -f 433.92M -f 868M -H 600"
check "ism: events logged" [ "$(grep -c Mock-Sensor "$DATA/ism/$TODAY/ism-$(date +%Y%m%d).json")" -ge 3 ]

echo "# job: ism without a card, then the card goes in"
: > "$T/calls.log"
card_out
/usr/libexec/pirate-radio-job ism > "$T/ism2.out" 2>&1 &
pid=$!
sleep 5
check "ism: runs without a card (to /dev/null)" has "$T/calls.log" "json:/dev/null"
before=$(grep -c Mock-Sensor "$DATA/ism/$TODAY/ism-$(date +%Y%m%d).json")
card_in
sleep 38
after=$(grep -c Mock-Sensor "$DATA/ism/$TODAY/ism-$(date +%Y%m%d).json")
check "ism: logs to the card once it is in ($before -> $after)" [ "$after" -gt "$before" ]
check "ism: says so" has "$T/ism2.out" "microSD card ready"
kill -TERM "$pid"
wait "$pid" 2>/dev/null

echo "# job: ais"
: > "$T/calls.log"
run_job ais 5
check "ais: rtl_ais arguments" has "$T/calls.log" "rtl_ais -d 0 -T -P 10110 -n"
check "ais: NMEA logged" has "$DATA/ais/$TODAY/ais-$(date +%Y%m%d).nmea" "^!AIVDM"

echo "# job: adsb (snapshot every 3 s)"
: > "$T/calls.log"
set_job adsb log_every=3 lat=51.5 lon=-0.1
run_job adsb 11
check "adsb: dump1090 arguments" has "$T/calls.log" "dump1090 --quiet --net --device-index 0 --write-json /var/run/dump1090 --lat 51.5 --lon -0.1"
n=$(grep -c abc123 "$DATA/adsb/$TODAY/aircraft-$(date +%Y%m%d).json" 2>/dev/null)
check "adsb: aircraft snapshots on the card ($n)" [ "${n:-0}" -ge 2 ]
check "adsb: map server runs with the job" has "$T/calls.log" "uhttpd -f -h /usr/share/dump1090 .*-p 0.0.0.0:8080"
check "adsb: no stray receivers (map server stopped too)" no_strays

echo "# decoders on the HackRF (SoapySDR)"
# ISM on the HackRF: rtl_433 tuned through SoapySDR at 2.4 Msps.
: > "$T/calls.log"
set_job ism radio=hackrf
run_job ism 6
check "ism/hackrf: rtl_433-soapy arguments" has "$T/calls.log" "rtl_433-soapy -d driver=hackrf -s 2400000 -M time:iso:utc -M level -M protocol -F json:$DATA/ism/$TODAY/ism-$(date +%Y%m%d).json -F http:0.0.0.0:8433 -f 433.92M -f 868M -H 600"
check "ism/hackrf: events logged" [ "$(grep -c Mock-Sensor "$DATA/ism/$TODAY/ism-$(date +%Y%m%d).json")" -ge 3 ]
set_job ism radio=rtlsdr

# AIS on the HackRF: AIS-catcher, the device pinned by the HackRF's serial.
: > "$T/calls.log"
set_job ais radio=hackrf
run_job ais 5
check "ais/hackrf: AIS-catcher arguments" has "$T/calls.log" "AIS-catcher -d 0000000000000000a06063c8234e925f -s 2304000 -gf lna 16 vga 20 preamp off -S 10110 -o 1"
check "ais/hackrf: NMEA logged" has "$DATA/ais/$TODAY/ais-$(date +%Y%m%d).nmea" "^!AIVDM"
set_job ais radio=rtlsdr

# ADS-B on the HackRF: readsb through SoapySDR, same map (aircraft.json).
: > "$T/calls.log"
set_job adsb radio=hackrf log_every=3 lat=51.5 lon=-0.1
run_job adsb 11
check "adsb/hackrf: readsb-soapy arguments" has "$T/calls.log" "readsb-soapy --device-type soapysdr --soapy-device driver=hackrf --net --net-bo-port 30005 --net-sbs-port 30003 --write-json /var/run/dump1090 --write-json-every 1 --quiet --lat 51.5 --lon -0.1"
check "adsb/hackrf: aircraft snapshots on the card" sh -c "grep -q def456 '$DATA/adsb/$TODAY/aircraft-$(date +%Y%m%d).json'"
check "adsb/hackrf: map server runs with the job" has "$T/calls.log" "uhttpd -f -h /usr/share/dump1090 .*-p 0.0.0.0:8080"
check "adsb/hackrf: no stray receivers" no_strays
set_job adsb radio=rtlsdr log_every=60

echo "# job: soapy server"
: > "$T/calls.log"
run_job soapy 3
check "soapy: SoapySDRServer --bind" has "$T/calls.log" "SoapySDRServer --bind$"

echo "# job: the web UI's receiver"
: > "$T/calls.log"
run_job websdr 3
check "websdr: pirate-websdr on port 8073 (and wss on 8074 with pirate-cert's certificate), told which radio Mayhem Mobile is set to and where to say which radio it holds" has "$T/calls.log" "pirate-websdr --port 8073 --tls-port 8074 --cert-dir /etc/pirate-cert --usb-radio-file /etc/pirate-mayhem/radio --state-file $PIRATE_STATE/websdr$"

echo "# configuration errors"
uci set pirate-radio.bogus=job
uci set pirate-radio.bogus.type=nonsense
uci commit pirate-radio
run_job bogus 3
check "unknown type is reported" has "$T/bogus.out" "unknown type 'nonsense'"
set_job iq frequency=abc
run_job iq 3
check "bad frequency is reported" has "$T/iq.out" "set a frequency"

echo "# Wi-Fi spectral sweep (fake debugfs)"
export PIRATE_DEBUGFS="$T/dbg"
mkdir -p "$T/dbg/ieee80211/phy0/ath9k" "$T/dbg/ieee80211/phy1/ath10k" "$T/spec"
for d in phy0/ath9k phy1/ath10k; do
	: > "$T/dbg/ieee80211/$d/spectral_scan_ctl"
	printf 'FFTDATA' > "$T/dbg/ieee80211/$d/spectral_scan0"
done
mock iw <<-'EOF'
	exit 0
EOF
mock ip <<-'EOF'
	exit 0
EOF
: > "$T/calls.log"
pirate_spectral_sweep "$T/spec" "2g 5g" 2> "$T/spec.err"
check "spectral: finds both radios" [ "$(pirate_spectral_dirs | wc -l)" = 2 ]
check "spectral: 2.4 GHz samples saved" sh -c "cat $T/spec/2g-*.bin | grep -q FFTDATA"
check "spectral: 5 GHz samples saved" sh -c "cat $T/spec/5g-*.bin | grep -q FFTDATA"
check "spectral: scan disabled afterwards" [ "$(cat "$T/dbg/ieee80211/phy0/ath9k/spectral_scan_ctl")" = disable ]
check "spectral: temporary interface added and removed" sh -c "grep -q 'iw phy phy0 interface add sdrphy0 type managed' $T/calls.log && grep -q 'iw dev sdrphy0 del' $T/calls.log"
rm -f "$T/spec/"*
pirate_spectral_sweep "$T/spec" "5g" 2>/dev/null
check "spectral: band filter" sh -c "! ls $T/spec/2g-* >/dev/null 2>&1 && ls $T/spec/5g-* >/dev/null 2>&1"

echo "# init script (procd calls stubbed)"
cp "$T/pirate-radio.default" /etc/config/pirate-radio
cat > "$T/init-harness.sh" <<-'EOF'
	. /lib/functions.sh
	procd_open_instance() { printf 'instance %s:' "$1"; }
	procd_set_param() { [ "$1" = command ] && shift && printf ' %s' "$*"; }
	procd_close_instance() { echo; }
	logger() { shift 2; echo "log: $*"; }
	. /etc/init.d/pirate-radio
	start_service
EOF
PIRATE_DEBUGFS="$T/nodbg" sh "$T/init-harness.sh" > "$T/init.out" 2>&1
check "init: default jobs soapy, websdr, adsb, survey" sh -c "grep -c '^instance' $T/init.out | grep -qx 4 && grep -q 'instance soapy: /usr/libexec/pirate-radio-job soapy' $T/init.out && grep -q 'instance websdr: /usr/libexec/pirate-radio-job websdr' $T/init.out && grep -q 'instance adsb:' $T/init.out && grep -q 'instance survey:' $T/init.out"
uci set pirate-radio.ism.enabled=1
uci set pirate-radio.wifi.enabled=1
uci commit pirate-radio
PIRATE_DEBUGFS="$T/nodbg" sh "$T/init-harness.sh" > "$T/init.out" 2>&1
check "init: second job on the RTL-SDR is refused" sh -c "grep -q \"job 'ism' not started: its rtlsdr is taken\" $T/init.out && ! grep -q 'instance ism' $T/init.out"
check "init: wifi job skipped without spectral scan" grep -q "job 'wifi' not started: this firmware has no Wi-Fi spectral scan" "$T/init.out"
sh "$T/init-harness.sh" > "$T/init.out" 2>&1
check "init: wifi job starts with spectral scan" grep -q "instance wifi:" "$T/init.out"

echo "# plug and play: jobs run only while their radio is on USB"
cp "$T/pirate-radio.default" /etc/config/pirate-radio
check "pnp: supported radio kinds, others ignored" sh -c '. /usr/share/pirate-radio/lib.sh; [ "$(pirate_radio_kind 0bda 2838) $(pirate_radio_kind 1d50 6089) x$(pirate_radio_kind 148f 5370)" = "rtlsdr hackrf x" ]'
rm -f "$T/state/active"
PIRATE_DEBUGFS="$T/nodbg" sh "$T/init-harness.sh" > "$T/init.out" 2>&1
check "pnp: start marks the service active (for the hotplug hook)" [ -e "$T/state/active" ]
mv "$T/sys/bus/usb/devices/1-2" "$T/hackrf-unplugged"
PIRATE_DEBUGFS="$T/nodbg" sh "$T/init-harness.sh" > "$T/init.out" 2>&1
check "pnp: HackRF job waits while the HackRF is unplugged" sh -c "grep -q \"job 'survey' waits: no hackrf on USB\" $T/init.out && ! grep -q 'instance survey' $T/init.out"
check "pnp: RTL-SDR, SoapySDR and web receiver jobs still start" sh -c "grep -q 'instance adsb:' $T/init.out && grep -q 'instance soapy:' $T/init.out && grep -q 'instance websdr:' $T/init.out"
mv "$T/sys/bus/usb/devices/1-1" "$T/rtlsdr-unplugged"
PIRATE_DEBUGFS="$T/nodbg" sh "$T/init-harness.sh" > "$T/init.out" 2>&1
check "pnp: no radios, no jobs (SoapySDR server and web receiver included)" sh -c "! grep -q '^instance' $T/init.out && grep -q \"job 'soapy' waits: no SDR on USB\" $T/init.out && grep -q \"job 'websdr' waits: no SDR on USB\" $T/init.out"
mock ubus <<-'EOF'
	echo '{"pirate-radio":{"instances":{}}}'
EOF
pirate-radio status > "$T/status-pnp.out" 2>&1
check "pnp: status shows enabled jobs without their radio as waiting" sh -c "grep -q 'adsb .*adsb .*rtlsdr .*waiting' $T/status-pnp.out && grep -q 'soapy .*soapy_server .*- .*waiting' $T/status-pnp.out && grep -q 'websdr .*websdr .*- .*waiting' $T/status-pnp.out && grep -q 'ism .*ism .*rtlsdr .*off' $T/status-pnp.out"

# The USB hotplug hook (hotplug-call sources it; here it runs under sh).
HP=/etc/hotplug.d/usb/20-pirate-radio
cat > "$T/fake-init" <<-'EOF'
	#!/bin/sh
	echo "$*" >> "$PIRATE_TEST_CALLS"
EOF
chmod +x "$T/fake-init"
hp() { : > "$T/hp.log"; env PIRATE_INIT="$T/fake-init" PIRATE_TEST_CALLS="$T/hp.log" "$@" sh "$HP" > /dev/null 2>&1; cat "$T/hp.log"; }
: > "$T/state/active"
check "pnp hotplug: RTL-SDR plugged in reloads pirate-radio" [ "$(hp ACTION=add DEVTYPE=usb_device PRODUCT=bda/2838/100)" = reload ]
check "pnp hotplug: HackRF removed reloads pirate-radio" [ "$(hp ACTION=remove DEVTYPE=usb_device PRODUCT=1d50/6089/101 DEVPATH=/devices/gone/1-2)" = reload ]
check "pnp hotplug: other USB devices are ignored" [ -z "$(hp ACTION=add DEVTYPE=usb_device PRODUCT=148f/5370/101)" ]
check "pnp hotplug: interface events are ignored" [ -z "$(hp ACTION=add DEVTYPE=usb_interface PRODUCT=bda/2838/100)" ]
rm -f "$T/state/active"
check "pnp hotplug: nothing until the service has started" [ -z "$(hp ACTION=add DEVTYPE=usb_device PRODUCT=bda/2838/100)" ]
mv "$T/hackrf-unplugged" "$T/sys/bus/usb/devices/1-2"
mv "$T/rtlsdr-unplugged" "$T/sys/bus/usb/devices/1-1"

echo "# command line and status page"
cp "$T/pirate-radio.default" /etc/config/pirate-radio
mock ubus <<-'EOF'
	echo '{"pirate-radio":{"instances":{"soapy":{"running":true},"adsb":{"running":true}}}}'
EOF
pirate-radio status > "$T/status.out" 2>&1
check "status: radios" sh -c "grep -q 'rtlsdr  0bda:2838' $T/status.out && grep -q 'hackrf  1d50:6089' $T/status.out"
check "status: card" grep -q "mounted, .* MiB free, data in /mnt/sdcard/pirate-radio" "$T/status.out"
check "status: running job" grep -q "adsb .*adsb .*rtlsdr .*running" "$T/status.out"
check "status: stopped job" grep -q "survey .*sweep .*hackrf .*stopped" "$T/status.out"
check "status: disabled job" grep -q "ism .*ism .*rtlsdr .*off" "$T/status.out"
pirate-radio record hackrf 433.92M 2M 1 > "$T/record.out" 2>&1
check "record: writes a SigMF pair" sh -c "ls $DATA/recordings/$TODAY/iq-hackrf-433920000Hz-2000000sps-*.sigmf-data >/dev/null 2>&1 && ls $DATA/recordings/$TODAY/iq-hackrf-433920000Hz-2000000sps-*.sigmf-meta >/dev/null 2>&1"
check "record: hackrf_transfer sample count" grep -q -- "-n 2000000" "$T/calls.log"
check "record: rejects a bad radio" sh -c "! pirate-radio record airspy 100M 2M 1 2>/dev/null"
card_out
check "record: refuses without a card" sh -c "pirate-radio record hackrf 100M 2M 1 2>&1 | grep -q 'missing or full'"
card_in
HTTP_HOST='x"><script>alert(1)</script>' /www/cgi-bin/pirate-radio > "$T/cgi.out" 2>&1
check "cgi: hostile Host header is not echoed" sh -c "! grep -q '<script>' $T/cgi.out && grep -q 'http://192.168.1.1:8080/' $T/cgi.out"
HTTP_HOST="$(printf 'evil<b>\n10.0.0.5')" /www/cgi-bin/pirate-radio > "$T/cgi.out" 2>&1
check "cgi: multi-line Host header is not echoed" sh -c "! grep -q 'evil' $T/cgi.out"
HTTP_HOST='[fd00::1]:80' /www/cgi-bin/pirate-radio > "$T/cgi.out" 2>&1
check "cgi: IPv6 host" grep -q 'http://\[fd00::1\]:8080/' "$T/cgi.out"
HTTP_HOST='10.0.0.5:80' /www/cgi-bin/pirate-radio > "$T/cgi.out" 2>&1
check "cgi: links use the browser's host" grep -q 'remote=tcp://10.0.0.5:55132' "$T/cgi.out"
check "cgi: status is HTML-escaped" grep -q 'Jobs:' "$T/cgi.out"

echo "# SDR backend (pirate-radio-ui, was pirate-sdr)"
cp "$T/pirate-radio.default" /etc/config/pirate-radio
P=/usr/libexec/rpcd/pirate.sdr
check "sdr: ACL is valid JSON" jsonfilter -i /usr/share/rpcd/acl.d/pirate-sdr.json -e '@' -q
check "luci: plugin offers use, free and devices" [ "$("$P" list | jsonfilter -e '@.use.radio') $("$P" list | jsonfilter -e '@.free.radio') $("$P" list | jsonfilter -t '@.devices')" = "str str object" ]

# use_job <name>: the rpcd call, with the init script's reload stubbed
use_job() { echo "{\"job\":\"$1\"}" | PIRATE_INIT=true "$P" call use > "$T/use.out"; }
use_field() { jsonfilter -i "$T/use.out" -e "@.$1"; }
use_job ism
check "luci use: hands the RTL-SDR to ism, stopping adsb" [ "$(use_field switched) $(use_field 'stopped[0]')" = "true adsb" ]
check "luci use: config switched, HackRF job untouched" [ "$(uci get pirate-radio.ism.enabled)$(uci get pirate-radio.adsb.enabled)$(uci get pirate-radio.survey.enabled)" = 101 ]
use_job ism
check "luci use: nothing changes when the job holds the radio" [ "$(use_field switched)" = false ]
use_job 'x; reboot'
check "luci use: rejects a bad job name" [ "$(use_field error)" = "invalid job name" ]
use_job nosuch
check "luci use: rejects an unknown job" [ "$(use_field error)" = "no job 'nosuch' in /etc/config/pirate-radio" ]

# use with a radio: point a decoder at the HackRF and hand it over (the
# Receivers page's "Decode ... on the HackRF" features).
use_radio() { echo "{\"job\":\"$1\",\"radio\":\"$2\"}" | PIRATE_INIT=true "$P" call use > "$T/use.out"; }
cp "$T/pirate-radio.default" /etc/config/pirate-radio
use_radio adsb hackrf
check "luci use+radio: adsb pointed at the hackrf and enabled" [ "$(uci get pirate-radio.adsb.radio)$(uci get pirate-radio.adsb.enabled)" = "hackrf1" ]
check "luci use+radio: reports the hackrf" [ "$(use_field radio)" = hackrf ]
use_radio adsb bogus
check "luci use+radio: rejects a bad radio" [ "$(use_field error)" = "radio must be rtlsdr or hackrf" ]

# A browser listening to a radio (the Listen page) is asked for it back when a
# job is given that radio: pirate-websdr names the radio it holds in its state
# file, and lets go on SIGUSR1.
mock killall <<-'EOF'
	exit 0
EOF
mkdir -p "$PIRATE_STATE"
cp "$T/pirate-radio.default" /etc/config/pirate-radio
echo hackrf > "$PIRATE_STATE/websdr"
: > "$T/calls.log"
use_radio adsb hackrf
check "luci use: asks the browser's receiver for the radio it holds" has "$T/calls.log" "killall -USR1 pirate-websdr"
cp "$T/pirate-radio.default" /etc/config/pirate-radio
echo rtlsdr > "$PIRATE_STATE/websdr"
: > "$T/calls.log"
use_radio adsb hackrf
check "luci use: leaves the receiver be when it holds the other radio" sh -c "! grep -q killall $T/calls.log"
rm -f "$PIRATE_STATE/websdr"
# The receiver's stream itself, switched on from the Listen page: it holds no
# radio, so nothing is stopped for it
cp "$T/pirate-radio.default" /etc/config/pirate-radio
uci set pirate-radio.websdr.enabled=0
uci commit pirate-radio
use_job websdr
check "luci use: switches the web receiver's stream on, stopping nothing" [ "$(uci get pirate-radio.websdr.enabled) $(use_field switched) $(use_field 'stopped[0]')$(uci get pirate-radio.adsb.enabled)" = "1 true 1" ]

# free a radio for the always-on SoapySDR server (the "Live SDR" feature).
free_radio() { echo "{\"radio\":\"$1\"}" | PIRATE_INIT=true "$P" call free > "$T/use.out"; }
cp "$T/pirate-radio.default" /etc/config/pirate-radio
uci set pirate-radio.iq.enabled=1
uci commit pirate-radio
free_radio hackrf
check "luci free: switches off the hackrf jobs (survey, iq)" [ "$(uci get pirate-radio.survey.enabled)$(uci get pirate-radio.iq.enabled)" = 00 ]
check "luci free: leaves the SoapySDR server and the web receiver on" [ "$(uci get pirate-radio.soapy.enabled)$(uci get pirate-radio.websdr.enabled)" = 11 ]
check "luci free: names what it stopped" [ -n "$(use_field 'stopped[0]')" ]
free_radio bogus
check "luci free: rejects a bad radio" [ "$(use_field error)" = "radio must be rtlsdr or hackrf" ]
cp "$T/pirate-radio.default" /etc/config/pirate-radio

# Two days of rtl_433 JSON lines, with a broken line and a cut-off one.
I="$T/ism"
mkdir -p "$I/2026-10-23" "$I/2026-10-24"
cat > "$I/2026-10-23/ism-20261023.json" <<-'EOF'
	{"time":"2026-10-23T22:00:00Z","model":"Acurite-Tower","id":1234,"channel":"A","battery_ok":1,"humidity":50,"freq":433.92}
EOF
cat > "$I/2026-10-24/ism-20261024.json" <<-'EOF'
	{"time":"2026-10-24T12:00:00Z","model":"Acurite-Tower","id":1234,"channel":"A","battery_ok":1,"humidity":47,"freq":433.91}
	not json
	{"time":"2026-10-24T12:01:00Z","model":"Schrader","type":"TPMS","id":"1A2B3C4D","pressure_kPa":227,"freq":315.02}
	{"time":"2026-10-24T12:02:00Z","model":"Acurite-Tower","id":1234,"cha
EOF
PIRATE_ISM_DIR="$I" /usr/libexec/pirate-radio-devices > "$T/devices.out" 2>&1
dev() { jsonfilter -i "$T/devices.out" -e "@.$1"; }
check "luci devices: one row per device, broken lines skipped" [ "$(dev decoded) $(dev 'devices[*].model' | xargs)" = "3 Acurite-Tower Schrader" ]
check "luci devices: merged across days, latest readings" [ "$(dev 'devices[0].count') $(dev 'devices[0].readings.humidity') $(dev 'devices[0].first')" = "2 47 2026-10-23T22:00:00Z" ]
check "luci devices: the ISM job's bands" [ "$(dev 'frequencies[0]') $(dev hop_interval)" = "433.92M 600" ]

echo "# network recon (pirate-radio-ui, was pirate-recon)"
RP=/usr/libexec/rpcd/pirate.recon
check "recon: ACL is valid JSON" jsonfilter -i /usr/share/rpcd/acl.d/pirate-recon.json -e '@' -q
check "recon: plugin offers uplink, discover, hosts, ports" sh -c '"'"$RP"'" list | jsonfilter -e "@.ports.target" | grep -qx str && "'"$RP"'" list | jsonfilter -e "@.uplink" >/dev/null'
# A valid target with no nmap present still yields valid JSON and no ports.
pirate-recon ports 203.0.113.1 > "$T/ports.out" 2>&1
check "recon: port scan output is valid JSON" jsonfilter -i "$T/ports.out" -e '@.target' -q
check "recon: port scan target echoed" [ "$(jsonfilter -i "$T/ports.out" -e '@.target')" = 203.0.113.1 ]
check "recon: rejects a shell-injection target" sh -c 'pirate-recon ports "x; reboot" | jsonfilter -e "@.error" | grep -q "give one host"'
check "recon: rejects an empty target" sh -c 'pirate-recon ports "" | jsonfilter -e "@.error" >/dev/null'
check "recon: hosts with no scan is valid JSON" sh -c 'PIRATE_RECON_STORE=/nonexistent pirate-recon hosts | jsonfilter -e "@.hosts" >/dev/null'
check "recon: unknown command fails" sh -c '! pirate-recon wat 2>/dev/null'

echo "# Wi-Fi survey (pirate-survey-merge database)"
M=/usr/libexec/pirate-survey-merge
SV="$T/survey"
rm -rf "$SV"
check "recon: plugin offers the survey methods" sh -c '"'"$RP"'" list | jsonfilter -e "@.survey_scan" >/dev/null && "'"$RP"'" list | jsonfilter -e "@.survey_clear" >/dev/null'
# First scan: two access points, one hidden.
printf '%s\n%s\n' \
	'{"bssid":"aa:bb:cc:dd:ee:ff","ssid":"Home","freq":2412,"channel":1,"signal":-60,"security":"WPA2"}' \
	'{"bssid":"11:22:33:44:55:66","ssid":"","freq":5180,"channel":36,"signal":-70,"security":"WPA3"}' |
	PIRATE_SURVEY_STORE="$SV" PIRATE_SURVEY_TIME=2026-10-24T12:00:00Z PIRATE_SURVEY_PHY=phy1 "$M" scan > "$T/sv1.out"
check "survey: first scan saved both" sh -c '[ "$(jsonfilter -i '"$T"'/sv1.out -e "@.found") $(jsonfilter -i '"$T"'/sv1.out -e "@.total") $(jsonfilter -i '"$T"'/sv1.out -e "@.saved")" = "2 2 true" ]'
check "survey: no GPS -> null position" sh -c '[ "$(jsonfilter -i '"$T"'/sv1.out -e "@.gps")" = "" ]'
# Second scan: Home again, stronger, plus a broken line that must be skipped.
printf '%s\n%s\n%s\n' \
	'{"bssid":"aa:bb:cc:dd:ee:ff","ssid":"Home","freq":2412,"channel":1,"signal":-45,"security":"WPA2"}' \
	'not json' \
	'{"bssid":"99:99:99:99:99:99","ssid":"Cafe","freq":2437,"channel":6,"signal":-80,"security":"Open"}' |
	PIRATE_SURVEY_STORE="$SV" PIRATE_SURVEY_TIME=2026-10-24T12:05:00Z PIRATE_SURVEY_PHY=phy1 "$M" scan > "$T/sv2.out"
check "survey: broken line skipped, new AP added" sh -c '[ "$(jsonfilter -i '"$T"'/sv2.out -e "@.found") $(jsonfilter -i '"$T"'/sv2.out -e "@.total")" = "2 3" ]'
PIRATE_SURVEY_STORE="$SV" "$M" networks > "$T/svn.out"
check "survey: three networks logged, newest first" sh -c '[ "$(jsonfilter -i '"$T"'/svn.out -e "@.total") $(jsonfilter -i '"$T"'/svn.out -e "@.networks[0].bssid")" = "3 aa:bb:cc:dd:ee:ff" ]'
check "survey: Home merged (count 2, strongest -45, first kept)" sh -c '[ "$(jsonfilter -i '"$T"'/svn.out -e "@.networks[0].count") $(jsonfilter -i '"$T"'/svn.out -e "@.networks[0].best_signal") $(jsonfilter -i '"$T"'/svn.out -e "@.networks[0].first")" = "2 -45 2026-10-24T12:00:00Z" ]'
check "survey: wardrive log has a line per sighting" sh -c '[ "$(wc -l < "$(ls '"$SV"'/survey-*.ndjson)")" = 4 ]'
check "survey: clear empties the database" sh -c 'PIRATE_SURVEY_STORE="'"$SV"'" "'"$M"'" clear >/dev/null; [ "$(PIRATE_SURVEY_STORE="'"$SV"'" "'"$M"'" networks | jsonfilter -e "@.total")" = 0 ]'
check "survey: unknown command fails" sh -c '! "'"$M"'" wat 2>/dev/null'

echo "# Wi-Fi survey GPS (pirate-survey gps, gpspipe mocked)"
GM="$T/gpsmock"; mkdir -p "$GM"
# gpspipe is not installed in the test image, so a plain call reports that.
check "gps: reports not installed when gpspipe is missing" sh -c '[ "$(pirate-survey gps | jsonfilter -e "@.installed")" = false ]'
# gpsd not reachable: gpspipe prints nothing.
printf '#!/bin/sh\nexit 0\n' > "$GM/gpspipe"; chmod +x "$GM/gpspipe"
check "gps: gpsd down -> running false" sh -c "[ \"\$(PATH=$GM:\$PATH pirate-survey gps | jsonfilter -e '@.running')\" = false ]"
# gpsd up, no fix: VERSION/DEVICES/WATCH only.
printf '#!/bin/sh\nprintf "%%s\\n" %s %s %s\n' \
	"'{\"class\":\"VERSION\"}'" "'{\"class\":\"DEVICES\",\"devices\":[]}'" "'{\"class\":\"WATCH\"}'" > "$GM/gpspipe"
chmod +x "$GM/gpspipe"
check "gps: running, no fix" sh -c "[ \"\$(PATH=$GM:\$PATH pirate-survey gps | jsonfilter -e '@.running') \$(PATH=$GM:\$PATH pirate-survey gps | jsonfilter -e '@.fix')\" = 'true none' ]"
# gpsd up, 3D fix with satellites and a position.
{
	echo '#!/bin/sh'
	echo 'cat <<EOF'
	echo '{"class":"VERSION"}'
	echo '{"class":"DEVICES","devices":[{"class":"DEVICE","path":"/dev/ttyACM0"}]}'
	echo '{"class":"SKY","nSat":11,"uSat":7}'
	echo '{"class":"TPV","device":"/dev/ttyACM0","mode":3,"lat":37.421998,"lon":-122.084000,"alt":12.3}'
	echo 'EOF'
} > "$GM/gpspipe"
chmod +x "$GM/gpspipe"
PATH="$GM:$PATH" pirate-survey gps > "$T/gps.out"
check "gps: 3D fix with device and satellites" sh -c "[ \"\$(jsonfilter -i $T/gps.out -e '@.fix') \$(jsonfilter -i $T/gps.out -e '@.device') \$(jsonfilter -i $T/gps.out -e '@.sats_used')\" = '3D /dev/ttyACM0 7' ]"
check "gps: 3D fix reports the position" sh -c "[ \"\$(jsonfilter -i $T/gps.out -e '@.lat') \$(jsonfilter -i $T/gps.out -e '@.lon')\" = '37.421998 -122.084000' ]"
# A scan sighting with a GPS position tags the network.
printf '%s\n' '{"bssid":"de:ad:be:ef:00:01","ssid":"Mobile","freq":2412,"channel":1,"signal":-55,"security":"WPA2"}' |
	PIRATE_SURVEY_STORE="$T/gpssurv" PIRATE_SURVEY_TIME=2026-10-24T13:00:00Z PIRATE_SURVEY_LAT=37.42 PIRATE_SURVEY_LON=-122.08 "$M" scan > "$T/gpsm.out"
check "gps: a located sighting tags the network" sh -c "[ \"\$(jsonfilter -i $T/gpsm.out -e '@.gps.lat') \$(jsonfilter -i $T/gpsm.out -e '@.networks[0].lat')\" = '37.420 37.420' ]"
# Or a MeshCore radio's GPS (pirate-meshcore's position), while gpsd has no fix
echo '{ "state": "ready", "available": true, "enabled": true, "live": true, "lat": 37.421926, "lon": -122.084103, "source": "LilyGo T-Echo" }' > "$T/mcpos.json"
echo '{ "state": "ready", "available": true, "enabled": true, "live": false }' > "$T/mcstale.json"
check "gps: gpsd's fix first" sh -c "[ \"\$(PATH=$GM:\$PATH PIRATE_MESHCORE_POSITION=$T/mcpos.json pirate-survey gps | jsonfilter -e '@.fix' -e '@.source' | tr '\n' ' ')\" = '3D ' ]"
printf '#!/bin/sh\nprintf "%%s\\n" %s %s %s\n' \
	"'{\"class\":\"VERSION\"}'" "'{\"class\":\"DEVICES\",\"devices\":[]}'" "'{\"class\":\"WATCH\"}'" > "$GM/gpspipe"
PATH="$GM:$PATH" PIRATE_MESHCORE_POSITION="$T/mcpos.json" pirate-survey gps > "$T/mcg.out"
check "gps: gpsd without a fix: the MeshCore radio's" [ "$(jsonfilter -i "$T/mcg.out" -e '@.source' -e '@.fix' -e '@.device' | tr '\n' '|')" = "meshcore|2D|LilyGo T-Echo's GPS|" ]
check "gps: its position" sh -c "jsonfilter -i $T/mcg.out -e '@.lat' -e '@.lon' | tr '\n' ' ' | grep -qx '37.421926 -122.084103 '"
check "gps: no gpsd at all: the MeshCore radio's" [ "$(PIRATE_MESHCORE_POSITION="$T/mcpos.json" pirate-survey gps | jsonfilter -e '@.source')" = meshcore ]
check "gps: a position not moving isn't a fix" [ "$(PIRATE_MESHCORE_POSITION="$T/mcstale.json" pirate-survey gps | jsonfilter -e '@.installed' -e '@.source' | tr '\n' ' ')" = "false " ]

echo "# threat detection (rogue analysis + deauth parser)"
TR="$T/threats"; mkdir -p "$TR"
cat > "$TR/networks.json" <<'JSON'
{
 "aa:aa:aa:aa:aa:01":{"bssid":"aa:aa:aa:aa:aa:01","ssid":"HomeNet","security":"WPA2","best_signal":-50,"channel":6,"count":3,"first":"x","last":"y"},
 "bb:bb:bb:bb:bb:02":{"bssid":"bb:bb:bb:bb:bb:02","ssid":"HomeNet","security":"Open","best_signal":-40,"channel":6,"count":1,"first":"x","last":"y"},
 "cc:cc:cc:cc:cc:03":{"bssid":"cc:cc:cc:cc:cc:03","ssid":"MyNet","security":"Open","best_signal":-60,"channel":1,"count":1,"first":"x","last":"y"},
 "dd:dd:dd:dd:dd:04":{"bssid":"dd:dd:dd:dd:dd:04","ssid":"Cafe","security":"Open","best_signal":-70,"channel":11,"count":1,"first":"x","last":"y"}
}
JSON
printf '%s\n' MyNet | PIRATE_SURVEY_STORE="$TR" PIRATE_SURVEY_TIME=2026-10-24T18:00:00Z "$M" threats > "$TR/out.json"
check "threats: evil-twin and impersonation both flagged" sh -c "[ \"\$(jsonfilter -i $TR/out.json -e '@.threats[*].type' | sort | tr '\n' ' ')\" = 'evil_twin impersonation ' ]"
check "threats: the flagged SSIDs are HomeNet and MyNet" sh -c "[ \"\$(jsonfilter -i $TR/out.json -e '@.threats[*].ssid' | sort | tr '\n' ' ')\" = 'HomeNet MyNet ' ]"
check "threats: a legitimate open network is not flagged" sh -c "! jsonfilter -i $TR/out.json -e '@.threats[*].ssid' | grep -qx Cafe"
check "threats: reports the protected SSID" sh -c "[ \"\$(jsonfilter -i $TR/out.json -e '@.protected[0]')\" = MyNet ]"
# Deauth parser: sample tcpdump -e frames on stdin (no monitor radio needed).
printf '%s\n' 'a SA:de:ad:be:ef:00:01 DeAuthentication x' 'a SA:de:ad:be:ef:00:01 DeAuthentication x' 'a SA:ca:fe:00:00:00:02 Disassociation x' |
	pirate-threats deauth-report 15 6 mon0 > "$TR/d.json"
check "threats: deauth parser counts frames by type" sh -c "[ \"\$(jsonfilter -i $TR/d.json -e '@.total') \$(jsonfilter -i $TR/d.json -e '@.deauth') \$(jsonfilter -i $TR/d.json -e '@.disassoc')\" = '3 2 1' ]"
check "threats: deauth parser aggregates the top source" sh -c "[ \"\$(jsonfilter -i $TR/d.json -e '@.sources[0].mac') \$(jsonfilter -i $TR/d.json -e '@.sources[0].count')\" = 'de:ad:be:ef:00:01 2' ]"
check "threats: a deauth flood raises the alert" sh -c 'for i in $(seq 12); do echo "x SA:ba:ad:00:00:00:0f DeAuthentication y"; done | pirate-threats deauth-report 20 6 mon0 | jsonfilter -e "@.alert" | grep -qx true'
check "threats: quiet air does not alert" sh -c 'printf "" | pirate-threats deauth-report 15 6 mon0 | jsonfilter -e "@.alert" | grep -qx false'
check "threats: deauth rejects a bad window" sh -c 'pirate-threats deauth abc | jsonfilter -e "@.error" >/dev/null'

echo "# recon dashboard (pirate-dashboard)"
pirate-dashboard > "$T/dash.json" 2>/dev/null
check "dashboard: output is valid JSON" jsonfilter -i "$T/dash.json" -e '@.uplink' -q
check "dashboard: has all the sections" sh -c "[ \"\$(jsonfilter -i $T/dash.json -e '@.uplink' -e '@.hosts' -e '@.survey' -e '@.threats' -e '@.gps' -e '@.radios' | wc -l)\" -ge 6 ]"
# Radios parse from iwinfo: the real Mode, not the trailing "HT Mode:".
DM="$T/dashmock"; mkdir -p "$DM"
{
	echo '#!/bin/sh'
	echo 'cat <<EOX'
	echo 'mon0      ESSID: unknown'
	echo '          Mode: Monitor  Channel: 10 (2.457 GHz)  HT Mode: null'
	echo 'wlan0     ESSID: "Pirate Radio"'
	echo '          Mode: Master  Channel: 36 (5.180 GHz)  HT Mode: VHT80'
	echo 'EOX'
} > "$DM/iwinfo"
chmod +x "$DM/iwinfo"
PATH="$DM:$PATH" pirate-dashboard > "$T/dash2.json" 2>/dev/null
check "dashboard: radios take the Mode, not the HT Mode" sh -c "[ \"\$(jsonfilter -i $T/dash2.json -e '@.radios[*].mode' | tr '\n' ' ')\" = 'Monitor Master ' ]"
check "dashboard: radios keep the SSID and channel" sh -c "[ \"\$(jsonfilter -i $T/dash2.json -e '@.radios[1].ssid') \$(jsonfilter -i $T/dash2.json -e '@.radios[0].channel')\" = 'Pirate Radio 10' ]"

echo "# recon scan profiles (pirate-recon scan, nmap mocked)"
check "scan: valid JSON without nmap" sh -c 'pirate-recon scan quick 203.0.113.1 | jsonfilter -e "@.profile" -q'
check "scan: rejects a shell-injection target" sh -c 'pirate-recon scan quick "x; reboot" | jsonfilter -e "@.error" | grep -q "give a host"'
check "scan: rejects an unknown profile" sh -c 'pirate-recon scan bogus 203.0.113.1 | jsonfilter -e "@.error" | grep -q "unknown profile"'
check "scan: rpcd plugin offers scan" sh -c '"'"$RP"'" list | jsonfilter -e "@.scan.profile" | grep -qx str'
# A mock nmap emitting grepable output, so the parser can be checked.
NM="$T/nmapmock"; mkdir -p "$NM"
cat > "$NM/nmap" <<'NMAP'
#!/bin/sh
out=; prev=
for a in "$@"; do [ "$prev" = "-oN" ] && out=$a; prev=$a; done
gen() {
	case " $* " in
	*" -sn "*) printf 'Host: 192.168.1.10 ()\tStatus: Up\nHost: 192.168.1.23 ()\tStatus: Up\n' ;;
	*" -sV "*) printf 'Host: 192.168.1.10 ()\tPorts: 22/open/tcp//ssh//OpenSSH 9.6/\tIgnored State: closed (99)\n' ;;
	*) printf 'Host: 192.168.1.10 ()\tPorts: 22/open/tcp//ssh//, 80/open/tcp//http//\tIgnored State: closed (98)\n' ;;
	esac
}
[ -n "$out" ] && gen "$@" > "$out"
gen "$@"
NMAP
chmod +x "$NM/nmap"
PATH="$NM:$PATH" pirate-recon scan quick 192.168.1.10 > "$T/scanq.out"
check "scan: parses hosts and ports" sh -c "[ \"\$(jsonfilter -i $T/scanq.out -e '@.hosts[0].ip') \$(jsonfilter -i $T/scanq.out -e '@.hosts[0].ports[*].service' | tr '\n' ' ')\" = '192.168.1.10 ssh http ' ]"
check "scan: service profile removed (nmap -sV OOMs on 128 MB)" sh -c 'pirate-recon scan service 192.168.1.10 | jsonfilter -e "@.error" | grep -q "unknown profile"'
PATH="$NM:$PATH" pirate-recon scan ping 192.168.1.0/24 > "$T/scanp.out"
check "scan: ping sweep lists hosts up" sh -c "[ \"\$(jsonfilter -i $T/scanp.out -e '@.hosts[*].ip' | tr '\n' ' ')\" = '192.168.1.10 192.168.1.23 ' ]"
RS="$T/reconstore"; mkdir -p "$RS"
PATH="$NM:$PATH" PIRATE_RECON_STORE="$RS" pirate-recon scan quick 192.168.1.10 >/dev/null
check "scan: saves a readable copy and a JSON log" sh -c "ls '$RS'/scan-quick-*.txt >/dev/null 2>&1 && [ -s '$RS/scans.ndjson' ]"

echo "# pirate-radio-ui: router basics (pirate-router)"
RR=/usr/libexec/rpcd/pirate.router
check "router: ACL is valid JSON" jsonfilter -i /usr/share/rpcd/acl.d/pirate-router.json -e '@' -q
check "router: rpcd plugin offers status, clients, adblock" sh -c '"'"$RR"'" list | jsonfilter -e "@.status" >/dev/null && "'"$RR"'" list | jsonfilter -e "@.clients" >/dev/null && "'"$RR"'" list | jsonfilter -e "@.adblock" >/dev/null'
check "router: status has a positive memory total" sh -c '[ "$(pirate-router status | jsonfilter -e "@.memory.total")" -gt 0 ]'
check "router: status online is a boolean" sh -c 'pirate-router status | jsonfilter -e "@.online" | grep -qxE "true|false"'
# (Its address on its own network, as netifd has its LAN: the sidebar shows it)
cat > "$T/ubus-lan" <<-'EOF'
	#!/bin/sh
	[ "$*" = "call network.interface.lan status" ] && echo '{"up":true,"ipv4-address":[{"address":"10.69.4.20","mask":24}]}'
EOF
chmod +x "$T/ubus-lan"
check "router: status has the LAN's address" [ "$(PIRATE_UBUS="$T/ubus-lan" pirate-router status | jsonfilter -e '@.lan_ip')" = 10.69.4.20 ]
printf '%s\n' '1700000000 b8:27:eb:aa:bb:cc 192.168.1.10 raspberrypi *' '1700000000 3c:22:fb:12:34:56 192.168.1.23 * *' > "$T/leases"
PIRATE_LEASES="$T/leases" pirate-router clients > "$T/clients.out"
check "router: clients parsed from the leases (unknown host -> -)" sh -c "[ \"\$(jsonfilter -i $T/clients.out -e '@.clients[0].host') \$(jsonfilter -i $T/clients.out -e '@.clients[0].ip') \$(jsonfilter -i $T/clients.out -e '@.clients[1].host')\" = 'raspberrypi 192.168.1.10 -' ]"
check "router: no leases file -> empty list" sh -c "[ \"\$(PIRATE_LEASES=/nonexistent pirate-router clients | jsonfilter -e '@.clients[*].ip' | wc -l)\" = 0 ]"
check "router: adblock reports installed false when absent" sh -c 'pirate-router adblock | jsonfilter -e "@.installed" | grep -qx false'
check "router: unknown command yields an error" sh -c 'pirate-router wat | jsonfilter -e "@.error" >/dev/null'
check "router: rpcd offers set_password, wifi_status/scan/join" sh -c '"'"$RR"'" list | jsonfilter -e "@.set_password.password" | grep -qx str && "'"$RR"'" list | jsonfilter -e "@.wifi_join.ssid" | grep -qx str'
check "router: wifi_status is valid JSON" sh -c 'pirate-router wifi_status | jsonfilter -e "@" >/dev/null'
check "router: wifi_scan is valid JSON" sh -c 'pirate-router wifi_scan | jsonfilter -e "@" >/dev/null'
check "router: wifi_join rejects a missing SSID" sh -c 'pirate-router wifi_join "" psk2 </dev/null | jsonfilter -e "@.error" | grep -q "no SSID"'
check "router: wifi_join needs a password for a secured network" sh -c 'echo "" | pirate-router wifi_join MyNet psk2 | jsonfilter -e "@.error" | grep -q "needs a password"'
check "router: set_password rejects an empty password" sh -c 'echo "" | pirate-router set_password | jsonfilter -e "@.error" | grep -q "empty"'
check "router: set_password rejects a short password" sh -c 'printf abc | pirate-router set_password | jsonfilter -e "@.error" | grep -q "at least 5"'
# Its ports and radios, a GL-AR750S's: swconfig, iw and sysfs faked
HM="$T/hwmock"; HS="$T/hwsys"
mkdir -p "$HM" "$HS/class/ieee80211/phy0" "$HS/class/ieee80211/phy1" "$HS/drivers/ath10k_pci" "$HS/drivers/ath9k" \
	"$HS/devices/pci0000:00/0000:00:00.0" "$HS/devices/platform/ahb/18100000.wmac" \
	"$HS/devices/usb2/2-1/2-1.1/host1" "$HS/bus/usb/devices/1-1" "$HS/bus/usb/devices/1-1:1.0" "$HS/block/sdb"
ln -s "$HS/drivers/ath10k_pci" "$HS/devices/pci0000:00/0000:00:00.0/driver"
ln -s "$HS/drivers/ath9k" "$HS/devices/platform/ahb/18100000.wmac/driver"
ln -s "$HS/devices/pci0000:00/0000:00:00.0" "$HS/class/ieee80211/phy0/device"
ln -s "$HS/devices/platform/ahb/18100000.wmac" "$HS/class/ieee80211/phy1/device"
ln -s "$HS/devices/usb2/2-1/2-1.1/host1" "$HS/block/sdb/device"
echo 62333952 > "$HS/block/sdb/size"
printf '0483\n' > "$HS/bus/usb/devices/1-1/idVendor"
printf '5740\n' > "$HS/bus/usb/devices/1-1/idProduct"
printf 'Flipper Devices Inc.\n' > "$HS/bus/usb/devices/1-1/manufacturer"
printf 'Rolet\n' > "$HS/bus/usb/devices/1-1/product"
printf '02\n' > "$HS/bus/usb/devices/1-1/bDeviceClass"
cat > "$HM/swconfig" <<-'EOF'
	#!/bin/sh
	printf '\tlink: port:0 link:up speed:1000baseT full-duplex\n\tlink: port:1 link:down\n'
	printf '\tlink: port:2 link:up speed:1000baseT full-duplex txflow rxflow auto\n\tlink: port:3 link:up speed:100baseT half-duplex\n'
EOF
cat > "$HM/iw" <<-'EOF'
	#!/bin/sh
	[ "$1" = dev ] || exit 0
	printf 'phy#1\n\tInterface mon0\n\t\ttype monitor\n\t\tchannel 10 (2457 MHz), width: 20 MHz\n'
	printf 'phy#0\n\tInterface phy0-sta0\n\t\tssid NoInternetHere-5\n\t\ttype managed\n\t\tchannel 36 (5180 MHz)\n'
	printf '\tInterface phy0-ap0\n\t\tssid Pirate Radio\n\t\ttype AP\n\t\tchannel 36 (5180 MHz)\n\tInterface phy0-ap1\n\t\ttype AP\n'
EOF
chmod 755 "$HM/swconfig" "$HM/iw"
PATH="$HM:$PATH" PIRATE_SWCONFIG="$HM/swconfig" PIRATE_SYSFS="$HS" pirate-router ports > "$T/ports.json"
pj() { jsonfilter -i "$T/ports.json" -e "$1"; }
check "router: ports: the WAN jack, unplugged" [ "$(pj '@.ethernet[0].name') $(pj '@.ethernet[0].iface') $(pj '@.ethernet[0].link')" = "WAN eth0.2 false" ]
check "router: ports: LAN 1, 1000 Mb/s full duplex" [ "$(pj '@.ethernet[1].name') $(pj '@.ethernet[1].iface') $(pj '@.ethernet[1].link') $(pj '@.ethernet[1].speed') $(pj '@.ethernet[1].full_duplex')" = "LAN 1 eth0.1 true 1000 true" ]
check "router: ports: LAN 2, 100 half" [ "$(pj '@.ethernet[2].name') $(pj '@.ethernet[2].speed') $(pj '@.ethernet[2].full_duplex')" = "LAN 2 100 false" ]
check "router: ports: the 5 GHz radio, a QCA9887" [ "$(pj '@.radios[0].phy') $(pj '@.radios[0].band') $(pj '@.radios[0].chip') $(pj '@.radios[0].driver') $(pj '@.radios[0].usb')" = "phy0 5 GHz QCA9887 ath10k_pci false" ]
check "router: ports: its uplink and access points" [ "$(pj '@.radios[0].interfaces[*].name' | tr '\n' ' ')" = "phy0-sta0 phy0-ap0 phy0-ap1 " ]
check "router: ports: their types, channels and networks" [ "$(pj '@.radios[0].interfaces[0].type') $(pj '@.radios[0].interfaces[0].channel') $(pj '@.radios[0].interfaces[1].ssid')" = "managed 36 Pirate Radio" ]
check "router: ports: an interface with no channel" [ "$(pj '@.radios[0].interfaces[2].type'):$(pj '@.radios[0].interfaces[2].channel')" = "AP:" ]
check "router: ports: the monitor, on the 2.4 GHz radio (QCA9563)" [ "$(pj '@.radios[1].band') $(pj '@.radios[1].chip') $(pj '@.radios[1].interfaces[0].name') $(pj '@.radios[1].interfaces[0].type') $(pj '@.radios[1].interfaces[0].channel')" = "2.4 GHz QCA9563 mon0 monitor 10" ]
check "router: ports: what is on the USB port" [ "$(pj '@.usb[*].id') / $(pj '@.usb[0].name')" = "0483:5740 / Flipper Devices Inc. Rolet" ]
check "router: ports: a card in the microSD slot" [ "$(pj '@.card.present') $(pj '@.card.device')" = "true sdb" ]
echo 0 > "$HS/block/sdb/size"
check "router: ports: an empty slot" [ "$(PATH="$HM:$PATH" PIRATE_SWCONFIG="$HM/swconfig" PIRATE_SYSFS="$HS" pirate-router ports | jsonfilter -e '@.card.present')" = false ]
check "router: rpcd offers ports" sh -c '"'"$RR"'" list | jsonfilter -e "@.ports" >/dev/null'
# The USB port's power: as a full source build has it (the line that powers
# the port exported by name, usb_power) and as OpenWrt's own kernel does
# (nothing to write), with the port as the kernel has it, faked. pirate-usb
# and logger mocked; the waits are a mock's too, which takes no time, notes
# how long was asked for and whether the port had its power, and lets a
# test have something happen meanwhile.
UP="$HS/bus/usb/devices/usb1/1-0:1.0/usb1-port1"; UG="$HS/class/gpio/usb_power"
mkdir -p "$UP"
export USB_T="$T/usbport" USB_GPIO="$UG/value"
mkdir -p "$USB_T"
cat > "$HM/pirate-usb" <<-'EOF'
	#!/bin/sh
	case "$1" in
	status) echo '{ "drives": [ { "name": "KINGSTON", "card": false }, { "name": "microSD", "card": true }, { "name": "My_Disk", "card": false } ] }' ;;
	eject)
		echo "eject $2" >> "$USB_T/calls"
		if [ -e "$USB_T/busy" ]; then
			echo "{ \"error\": \"$2 is in use; close the files open on it and try again\" }"
		else
			echo '{ "ok": true }'
		fi
		;;
	esac
EOF
cat > "$HM/logger" <<-'EOF'
	#!/bin/sh
	shift 2
	echo "$*" >> "$USB_T/log"
EOF
cat > "$HM/usb-sleep" <<-'EOF'
	#!/bin/sh
	echo "$1 $(cat "$USB_GPIO" 2>/dev/null)" >> "$USB_T/slept"
	[ -f "$USB_T/meanwhile" ] && . "$USB_T/meanwhile"
	exit 0
EOF
chmod 755 "$HM/pirate-usb" "$HM/logger" "$HM/usb-sleep"
rp() { PATH="$HM:$PATH" PIRATE_SWCONFIG="$HM/swconfig" PIRATE_SYSFS="$HS" PIRATE_USB="$HM/pirate-usb" PIRATE_SLEEP="$HM/usb-sleep" "$@"; }
up() { rp pirate-router ports | jsonfilter -e "@.usb_port.$1"; }
usb_fresh() { rm -f "$USB_T/calls" "$USB_T/log" "$USB_T/slept" "$USB_T/meanwhile" "$USB_T/busy" "$USB_T/out"; }
# usb_there: a device on the port that answered; usb_gone: pulled out;
# usb_mute: one that did not answer (the kernel gave up on it)
usb_there() { echo configured > "$UP/state"; ln -s "$HS/bus/usb/devices/1-1" "$UP/device"; }
usb_gone() { rm -rf "$UP/device"; echo "not attached" > "$UP/state"; }
usb_mute() { rm -rf "$UP/device"; echo default > "$UP/state"; }
check "router: usb port: nothing to switch on OpenWrt's own kernel" [ "$(up switch) $(up unanswered) [$(up power)]" = "false false []" ]
usb_there
check "router: usb port: a device that answered" [ "$(up unanswered)" = false ]
usb_gone
check "router: usb port: pulled out" [ "$(up unanswered)" = false ]
usb_mute; usb_fresh
check "router: usb port: one that did not answer" [ "$(up unanswered)" = true ]
check "router: usb port: looked at again a second later" [ "$(cat "$USB_T/slept")" = "1 " ]
# One that is being set up as the page asks has answered by the second look
usb_fresh
printf 'echo configured > "%s/state"\nln -s "%s" "%s/device"\n' "$UP" "$HS/bus/usb/devices/1-1" "$UP" > "$USB_T/meanwhile"
check "router: usb port: one being set up is not taken for one that did not answer" [ "$(up unanswered)" = false ]
usb_mute; usb_fresh
check "router: usb port: off and on: not where there is no switch" [ "$(rp pirate-router usb_power_cycle | jsonfilter -e '@.error')" = "this firmware cannot switch the USB port's power" ]
mkdir -p "$UG"; echo 1 > "$UG/value"
check "router: usb port: a full build's switch, on" [ "$(up switch) $(up power)" = "true true" ]
echo 0 > "$UG/value"
check "router: usb port: its power off" [ "$(up switch) $(up power)" = "true false" ]
echo 1 > "$UG/value"; usb_fresh
check "router: usb port: off and on" [ "$(rp pirate-router usb_power_cycle | jsonfilter -e '@.ok')" = true ]
check "router: usb port: off and on: the drives on it ejected first, not the card" [ "$(tr '\n' ' ' < "$USB_T/calls")" = "eject KINGSTON eject My_Disk " ]
check "router: usb port: off and on: three seconds without power" [ "$(cat "$USB_T/slept")" = "3 0" ]
check "router: usb port: off and on: on again, and logged" sh -c "[ \"\$(cat '$UG/value')\" = 1 ] && grep -qx 'USB port: switched off and on' '$USB_T/log'"
usb_fresh; : > "$USB_T/busy"
rp pirate-router usb_power_cycle > "$USB_T/out"
check "router: usb port: a drive in use: said, and the port left on" sh -c "[ \"\$(jsonfilter -i '$USB_T/out' -e '@.error')\" = 'KINGSTON is in use; close the files open on it and try again' ] && [ ! -e '$USB_T/slept' ] && [ \"\$(cat '$UG/value')\" = 1 ]"
usb_fresh
check "router: usb port: a line that cannot be written: said" [ "$(PIRATE_USB_POWER="$USB_T" rp pirate-router usb_power_cycle 2>/dev/null | jsonfilter -e '@.error')" = "the USB port's power could not be switched" ]
# At boot (pirate-router usb_recover, from the pirate-usbport init script)
usb_fresh
PIRATE_USB_POWER="$USB_T/none" rp pirate-router usb_recover
check "router: usb port: at boot: left alone where there is no switch" sh -c "[ ! -e '$USB_T/slept' ] && [ ! -e '$USB_T/log' ]"
usb_there; usb_fresh
rp pirate-router usb_recover
check "router: usb port: at boot: a device that answered is left alone" sh -c "[ ! -e '$USB_T/slept' ] && [ ! -e '$USB_T/log' ] && [ \"\$(cat '$UG/value')\" = 1 ]"
usb_gone; usb_fresh
rp pirate-router usb_recover
check "router: usb port: at boot: an empty port is left alone" sh -c "[ ! -e '$USB_T/slept' ] && [ ! -e '$USB_T/log' ]"
usb_mute; usb_fresh
rp pirate-router usb_recover
check "router: usb port: at boot: one silent for five seconds is switched off and on" [ "$(sed -n '1,7p' "$USB_T/slept" | tr '\n' ',')" = "1 1,1 1,1 1,1 1,1 1,3 0,10 1," ]
check "router: usb port: at boot: twice at most" [ "$(grep -c '^3 0$' "$USB_T/slept") $(wc -l < "$USB_T/slept" | tr -d ' ')" = "2 15" ]
check "router: usb port: at boot: one that still does not answer: said, and the port on" sh -c "[ \"\$(grep -c 'has not answered: switching the port off and on' '$USB_T/log')\" = 2 ] && [ \"\$(tail -n 1 '$USB_T/log')\" = 'USB port: what is plugged in still does not answer' ] && [ \"\$(cat '$UG/value')\" = 1 ]"
# It comes back while the port is off and on the first time
usb_fresh
printf '[ "$(cat "$USB_GPIO")" = 0 ] && { echo configured > "%s/state"; ln -s "%s" "%s/device"; }\n' "$UP" "$HS/bus/usb/devices/1-1" "$UP" > "$USB_T/meanwhile"
rp pirate-router usb_recover
check "router: usb port: at boot: one that answers after the first time is left alone then" sh -c "[ \"\$(grep -c '^3 0\$' '$USB_T/slept')\" = 1 ] && [ \"\$(tail -n 1 '$USB_T/log')\" = 'USB port: it answers now' ]"
check "router: usb port: at boot: the init script runs the check" sh -c 'sh -n /etc/init.d/pirate-usbport && grep -q "command /usr/sbin/pirate-router usb_recover" /etc/init.d/pirate-usbport'
usb_mute; usb_fresh
check "router: rpcd offers usb_power_cycle" sh -c '"'"$RR"'" list | jsonfilter -e "@.usb_power_cycle" >/dev/null'
check "router: rpcd: usb_power_cycle switches the port off and on" [ "$(rp "$RR" call usb_power_cycle < /dev/null | jsonfilter -e '@.ok') $(cat "$USB_T/slept")" = "true 3 0" ]
# Each call the page makes, let through by rpcd's ACL (one it leaves out is refused, on the router only)
check "router: the ACL lets through every call the page makes" sh -c '
	a=$(jsonfilter -i /usr/share/rpcd/acl.d/pirate-router.json -e "@[\"pirate-router\"].read.ubus[\"pirate.router\"][*]" -e "@[\"pirate-router\"].write.ubus[\"pirate.router\"][*]")
	for m in $(grep -o "call(\"pirate.router\", \"[a-z_]*\"" /www/app.js | sed "s/.*\"\([a-z_]*\)\"\$/\1/" | sort -u); do
		echo "$a" | grep -qx "$m" || { echo "not in the ACL: $m"; exit 1; }
	done'
# The root password: changed only with the current one proved (a sign-in's
# session, fresh), unless there is none yet. ubus and passwd mocked.
PM="$T/pwmock"; mkdir -p "$PM"
cat > "$PM/ubus" <<-'EOF'
	#!/bin/sh
	# ubus call session list|destroy '{ "ubus_rpc_session": "<sid>" }'
	sid=$(echo "$4" | sed -n 's/.*"\([0-9a-f]\{32\}\)".*/\1/p')
	echo "$3 $sid" >> "$PW_T/ubus.log"
	[ "$3" = destroy ] && exit 0
	case "$sid" in
	aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa) echo '{ "timeout": 60, "expires": 52, "data": { "username": "root" } }' ;;
	bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb) echo '{ "timeout": 3600, "expires": 2000, "data": { "username": "root" } }' ;;
	cccccccccccccccccccccccccccccccc) echo '{ "timeout": 60, "expires": 60, "data": { } }' ;;
	*) exit 4 ;;
	esac
EOF
cat > "$PM/passwd" <<-'EOF'
	#!/bin/sh
	echo "passwd $*: $(head -n 1)" >> "$PW_T/passwd.log"
EOF
cat > "$PM/router" <<-'EOF'
	#!/bin/sh
	cat > "$PW_T/router.in"
	echo '{ "ok": true }'
EOF
chmod 755 "$PM/ubus" "$PM/passwd" "$PM/router"
echo 'root:$5$salt$hash:20000:0:99999:7:::' > "$PM/shadow"
: > "$PM/passwd.log"; : > "$PM/ubus.log"
export PW_T="$PM"
PA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
PD=dddddddddddddddddddddddddddddddd
spw() { printf '%s\n%s\n%s\n' "$1" "$2" "$3" | PATH="$PM:$PATH" PIRATE_UBUS="$PM/ubus" PIRATE_SHADOW="$PM/shadow" pirate-router set_password | jsonfilter -e '@.error' -e '@.ok'; }
PWE="enter the current password to change it"
check "router: set_password: the current password needed" [ "$(spw newpass1 '' "$PD")" = "$PWE" ]
check "router: set_password: not a session" [ "$(spw newpass1 0123abc "$PD")" = "$PWE" ]
check "router: set_password: a session no one has" [ "$(spw newpass1 eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee "$PD")" = "$PWE" ]
check "router: set_password: an old sign-in isn't proof" [ "$(spw newpass1 bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb "$PD")" = "$PWE" ]
check "router: set_password: nor a session no one signed in to" [ "$(spw newpass1 cccccccccccccccccccccccccccccccc "$PD")" = "$PWE" ]
check "router: set_password: nor the caller's own" [ "$(spw newpass1 "$PA" "$PA")" = "$PWE" ]
check "router: set_password: nothing set without proof" [ ! -s "$PM/passwd.log" ]
check "router: set_password: a fresh sign-in is proof" [ "$(spw newpass1 "$PA" "$PD")" = true ]
check "router: set_password: the new password set" grep -qx 'passwd root: newpass1' "$PM/passwd.log"
check "router: set_password: the proof spent" grep -qx "destroy $PA" "$PM/ubus.log"
echo 'root:::0:0:99999:7:::' > "$PM/shadow"; : > "$PM/passwd.log"
check "router: set_password: the first one needs no proof" [ "$(spw firstpass '' "$PD")" = true ]
check "router: set_password: and is set" grep -qx 'passwd root: firstpass' "$PM/passwd.log"
echo "{\"password\":\"newpass1\",\"proof\":\"$PA\",\"ubus_rpc_session\":\"$PD\"}" | PIRATE_ROUTER="$PM/router" "$RR" call set_password > /dev/null
check "router: rpcd: the password, proof and caller's session on stdin" [ "$(tr '\n' ' ' < "$PM/router.in")" = "newpass1 $PA $PD " ]

echo "# pirate-radio-ui: access (pirate-access: SSH, sign-ins, the terminal)"
RA=/usr/libexec/rpcd/pirate.access
AC="$T/access"; AB="$AC/bin"; AP="$AC/proc"
mkdir -p "$AB" "$AP" "$AC/hostkeys"
export ACC_T="$AC"
check "access: ACL is valid JSON" jsonfilter -i /usr/share/rpcd/acl.d/pirate-access.json -e '@' -q
check "access: rpcd plugin offers SSH, sessions and the terminal" sh -c '"'"$RA"'" list | jsonfilter -e "@.ssh_set.port" | grep -qx 22 && "'"$RA"'" list | jsonfilter -e "@.ssh_key_add.key" | grep -qx str && "'"$RA"'" list | jsonfilter -e "@.session_end.pid" | grep -qx 0 && "'"$RA"'" list | jsonfilter -e "@.term_set.enabled" | grep -qx true'
# Two sessions to end (real processes, faked in /proc as dropbear's and
# ttyd's), and one that is neither
sleep 300 & S1=$!
sleep 300 & S2=$!
sleep 300 & S3=$!
mkst() { mkdir -p "$AP/$1"; printf 'Name:\t%s\nPPid:\t%s\n' "$2" "$3" > "$AP/$1/status"; echo "$1 ($2) S $3 $1 $1 0 -1 4194560 0 0 0 0 0 0 0 0 20 0 1 0 $4 1376256 0" > "$AP/$1/stat"; }
echo '1000.00 900.00' > "$AP/uptime"
mkst 6042 dropbear 1937 50000
mkst "$S1" dropbear 1937 60000
mkst "$S2" ash 4242 90000
mkst "$S3" sh 1 90000
cat > "$AB/pidof" <<-'EOF'
	#!/bin/sh
	case "$1" in ttyd) echo 4242 ;; dropbear) echo 1937 ;; *) exit 1 ;; esac
EOF
FP1=SHA256:y0Er8ulxKFhLeqneIJqQBkQkSCl3Vv1GF3dmxrjXSMU
FP2=SHA256:sNIAzx6YYwB8XVn4c9avCjnUWWgXtXTT3ki7q9gzo/s
K1='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIP2XEHhUfV+Qf66vWJqdL1rd8ynDPC02Bv7PwREszCg2 test@pc'
K2='ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCsQfpo/GPfYcfLoYTjZ+pYziNo5416yHhiJAIx2T8nVzyHBtnJuHBkhyyNP4CnhjW7Q8bqwgmGT1T5sQs+YFm9r1Qall+AShLUGzquFpwiA6BFhVbGzMNAS4crwioqd1qwp5uZWXoEL6/H1djCMf4A1yih1ayC7kQ2LNi671ClNxpXTB3ATPz0xCM5gh00FxjFrbIu2gXXOAvPNGW1Bz8UD2EfW9/lis4CG520CCrg2PzwG1Z7Sm0PkXNmGioTjNlo1qrRha1qX08bNncZqeknqG41ZF+Adr3Ss3qmoGVBqLzu2C/xSXY2zt38vvfzQs7YRkfPhQ5/qyZuFkcTQLzQ6tVChanM1nBI6XMvQgqqTkbAR2kGBimEj08rQlqkocUW58/4rSHswPwzRmVwcMMJPgXHdq8HFqiNf0bZlbiin1nCkgYKYbufVxtnyXVHOuLhQW1WcZ3kZgPHYOxZauVU9fxLm3yPI6NCl0qcJUVLKUf0HH5YidUDBcVyKgRY3Ik= laptop key'
cat > "$AC/log" <<-EOF
	Thu Nov  5 16:49:22 2026 [1793926162.203] authpriv.info dropbear[6042]: Child connection from 10.69.4.181:57699
	Thu Nov  5 16:49:22 2026 [1793926162.467] authpriv.notice dropbear[6042]: Pubkey auth succeeded for 'root' with ssh-ed25519 key $FP1 from 10.69.4.181:57699
	Thu Nov  5 16:50:01 2026 [1793926201.000] authpriv.warn dropbear[6050]: Bad password attempt for 'root' from 10.69.4.99:40000
	Thu Nov  5 16:50:05 2026 [1793926205.000] authpriv.notice dropbear[6051]: Password auth succeeded for 'root' from 10.69.4.99:40002
	Thu Nov  5 16:50:30 2026 [1793926230.000] authpriv.info dropbear[6051]: Exit (root) from <10.69.4.99:40002>: Disconnect received
	Thu Nov  5 16:51:00 2026 [1793926260.000] daemon.notice ttyd[4242]: [2026/11/05 16:51:00:0000] N: WS   /ws - 10.69.4.181, clients: 1
	Thu Nov  5 16:51:00 2026 [1793926260.100] daemon.notice ttyd[4242]: [2026/11/05 16:51:00:1000] N: started process, pid: $S2
	Thu Nov  5 16:52:00 2026 [1793926320.000] auth.info login[$S2]: root login on 'pts/0'
	Thu Nov  5 16:53:00 2026 [1793926380.000] auth.warn login[7002]: invalid password for 'root' on 'pts/1'
EOF
cat > "$AB/logread" <<-'EOF'
	#!/bin/sh
	cat "$ACC_T/log"
EOF
cat > "$AB/netstat" <<-'EOF'
	#!/bin/sh
	echo 'Proto Recv-Q Send-Q Local Address           Foreign Address         State       PID/Program name'
	echo 'tcp        0      0 10.69.4.20:22           10.69.4.181:57699       ESTABLISHED 6042/dropbear'
	echo 'tcp        0      0 10.69.4.20:80           10.69.4.181:57700       ESTABLISHED 1500/uhttpd'
	echo 'tcp        0      0 10.69.4.20:7681         10.69.4.181:57800       ESTABLISHED 4242/ttyd'
	echo 'tcp        0      0 10.69.4.20:22           10.69.4.99:40010        TIME_WAIT   -'
EOF
cat > "$AB/init" <<-'EOF'
	#!/bin/sh
	echo "$(basename "$0") $1" >> "$ACC_T/init.log"
	[ "$1" = enabled ] && [ -e "$ACC_T/enabled" ] && exit 0
	[ "$1" = enabled ] && exit 1
	[ "$1" = enable ] && : > "$ACC_T/enabled"
	[ "$1" = disable ] && rm -f "$ACC_T/enabled"
	exit 0
EOF
printf '#!/bin/sh\nexit 0\n' > "$AB/ttyd"
cp "$AB/init" "$AB/dropbear-init"
chmod 755 "$AB/pidof" "$AB/logread" "$AB/netstat" "$AB/init" "$AB/dropbear-init" "$AB/ttyd"
: > "$AC/init.log"
pa() { PATH="$AB:$PATH" PIRATE_KEYS="$AC/keys" PIRATE_HOSTKEYS="$AC/hostkeys" PIRATE_PROC="$AP" \
	PIRATE_LOGREAD="$AB/logread" PIRATE_NETSTAT="$AB/netstat" PIRATE_DROPBEAR_INIT="$AB/dropbear-init" \
	PIRATE_TTYD_INIT="$AB/init" PIRATE_TTYD="$AB/ttyd" pirate-access "$@"; }
pae() { pa "$@" | jsonfilter -e '@.error'; }
uci -q set 'dropbear.@dropbear[0].Port=22'; uci -q set 'dropbear.@dropbear[0].PasswordAuth=on'
uci -q set 'dropbear.@dropbear[0].RootPasswordAuth=on'; uci -q commit dropbear
check "access: no keys yet" [ "$(pa ssh_status | jsonfilter -e '@.keys[*].type' | wc -l)" = 0 ]
check "access: add a key" [ "$(echo "$K1" | pa ssh_key_add | jsonfilter -e '@.fingerprint')" = "$FP1" ]
check "access: and an RSA one (fingerprints as ssh-keygen's)" [ "$(echo "$K2" | pa ssh_key_add | jsonfilter -e '@.fingerprint')" = "$FP2" ]
check "access: a key once only" [ "$(echo "$K1" | pae ssh_key_add)" = "that key is here already" ]
check "access: not a key" [ "$(echo 'hello there' | pae ssh_key_add)" = "key: paste a public key's line, such as ssh-ed25519 AAAA… you@computer" ]
check "access: not a whole key" [ "$(echo 'ssh-ed25519 AAAAC3NzaC1lZDI1 x' | pae ssh_key_add)" = "key: that isn't a whole public key" ]
check "access: no options before a key" [ "$(echo "command=\"ls\" $K1" | pae ssh_key_add)" = "key: paste a public key's line, such as ssh-ed25519 AAAA… you@computer" ]
check "access: the keys file, as dropbear reads it" [ "$(cat "$AC/keys")" = "$(printf '%s\n%s' "$K1" "$K2")" ]
pa ssh_status > "$AC/status.json"
aj() { jsonfilter -i "$AC/status.json" -e "$1"; }
check "access: status: port, passwords, running" [ "$(aj '@.port') $(aj '@.passwords') $(aj '@.running')" = "22 true true" ]
check "access: status: the keys, their names and fingerprints" [ "$(aj '@.keys[*].comment' | tr '\n' '|')$(aj '@.keys[*].fingerprint' | tr '\n' '|')" = "test@pc|laptop key|$FP1|$FP2|" ]
check "access: status: an SSH session, its key and age" [ "$(aj '@.sessions[0].kind') $(aj '@.sessions[0].pid') $(aj '@.sessions[0].from') $(aj '@.sessions[0].how') $(aj '@.sessions[0].key') $(aj '@.sessions[0].age')" = "ssh 6042 10.69.4.181 key $FP1 500" ]
check "access: status: a terminal, from its address in ttyd's log" [ "$(aj '@.sessions[1].kind') $(aj '@.sessions[1].pid') $(aj '@.sessions[1].from') $(aj '@.sessions[1].how') $(aj '@.sessions[1].age')" = "terminal $S2 10.69.4.181 password 100" ]
check "access: status: those two only" [ "$(aj '@.sessions[*].pid' | wc -l)" = 2 ]
check "access: status: sign-ins, newest first" [ "$(aj '@.recent[*].event' | tr '\n' ' ')" = "refused in out in refused in " ]
check "access: status: the terminal's" [ "$(aj '@.recent[0].how') $(aj '@.recent[1].how')" = "terminal terminal" ]
check "access: status: SSH's, by key and by password" [ "$(aj '@.recent[5].how') $(aj '@.recent[5].key') $(aj '@.recent[5].from') $(aj '@.recent[3].how') $(aj '@.recent[3].from') $(aj '@.recent[4].how') $(aj '@.recent[2].from')" = "key $FP1 10.69.4.181 password 10.69.4.99 password 10.69.4.99" ]
check "access: status: when" [ "$(aj '@.recent[0].time') $(aj '@.recent[5].time')" = "1793926380 1793926162" ]
dropbearkey -t ed25519 -f "$AC/hostkeys/dropbear_ed25519_host_key" > /dev/null 2>&1
check "access: status: the router's own key, as dropbearkey has it" [ "$(pa ssh_status | jsonfilter -e '@.host_keys[0].fingerprint')" = "$(dropbearkey -y -f "$AC/hostkeys/dropbear_ed25519_host_key" | sed -n 's/^Fingerprint: //p')" ]
check "access: ssh_set: a port is a number" [ "$(pae ssh_set abc on)" = "port: a number, 1 to 65535" ]
check "access: ssh_set: 1 to 65535" [ "$(pae ssh_set 70000 on)" = "port: a number, 1 to 65535" ]
check "access: ssh_set: not another service's port" [ "$(pae ssh_set 80 on)" = "port: 80 is another service's here" ]
check "access: ssh_set: passwords on or off" [ "$(pae ssh_set 22 maybe)" = "passwords: on or off" ]
check "access: ssh_set: passwords off" [ "$(pa ssh_set 2222 off | jsonfilter -e '@.ok' -e '@.port' -e '@.passwords' | tr '\n' ' ')" = "true 2222 false " ]
check "access: ssh_set: in dropbear's settings" [ "$(uci -q get 'dropbear.@dropbear[0].Port') $(uci -q get 'dropbear.@dropbear[0].PasswordAuth') $(uci -q get 'dropbear.@dropbear[0].RootPasswordAuth')" = "2222 off off" ]
sleep 2
check "access: ssh_set: dropbear restarted" grep -qx 'dropbear-init restart' "$AC/init.log"
check "access: remove a key" [ "$(pa ssh_key_remove "$FP2" | jsonfilter -e '@.ok')" = true ]
check "access: not the last, with passwords off" [ "$(pae ssh_key_remove "$FP1")" = "that's the last key, and SSH takes no passwords: turn passwords on first" ]
check "access: no such key" [ "$(pae ssh_key_remove SHA256:nope)" = "no such key" ]
check "access: the other key left" [ "$(cat "$AC/keys")" = "$K1" ]
pa ssh_set 22 on > /dev/null
check "access: the last, with passwords on" [ "$(pa ssh_key_remove "$FP1" | jsonfilter -e '@.ok')" = true ]
check "access: passwords off needs a key" [ "$(pae ssh_set 22 off)" = "add a key first: with passwords off and no key, nobody could sign in over SSH" ]
check "access: end an SSH session" [ "$(pa session_end "$S1" | jsonfilter -e '@.ok')" = true ]
check "access: end a terminal" [ "$(pa session_end "$S2" | jsonfilter -e '@.ok')" = true ]
sleep 1
check "access: both ended" sh -c "! kill -0 $S1 2>/dev/null && ! kill -0 $S2 2>/dev/null"
check "access: not another process" [ "$(pae session_end "$S3")" = "that isn't an SSH or terminal session" ]
check "access: nor the one that listens" [ "$(pae session_end 1)" = "that isn't an SSH or terminal session" ]
check "access: a PID is a number" [ "$(pae session_end 12x)" = "pid: a session's, as the list shows it" ]
check "access: that other process kept" kill -0 "$S3"
kill "$S3" 2>/dev/null
check "access: no ttyd, no terminal" [ "$(PIRATE_TTYD=/nonexistent pirate-access term_status | jsonfilter -e '@.installed')" = false ]
check "access: no ttyd, nothing to turn on" [ "$(PIRATE_TTYD=/nonexistent pirate-access term_set on | jsonfilter -e '@.error')" = "the terminal (ttyd) isn't installed" ]
rm -f /etc/config/ttyd
pa term_set on > "$AC/term.json"
check "access: terminal on" [ "$(jsonfilter -i "$AC/term.json" -e '@.installed' -e '@.enabled' -e '@.port' | tr '\n' ' ')" = "true true 7681 " ]
check "access: terminal: on the LAN, root's password asked" [ "$(uci -q get 'ttyd.@ttyd[0].interface') $(uci -q get 'ttyd.@ttyd[0].command') $(uci -q get 'ttyd.@ttyd[0].enable')" = "@lan /bin/login root 1" ]
check "access: terminal: its own pages only, two at a time, no IPv6" [ "$(uci -q get 'ttyd.@ttyd[0].check_origin') $(uci -q get 'ttyd.@ttyd[0].max_clients') $(uci -q get 'ttyd.@ttyd[0].ipv6') $(uci -q get 'ttyd.@ttyd[0].url_arg')" = "1 2 0 0" ]
check "access: terminal: dark, as the UI is" sh -c "uci -q get 'ttyd.@ttyd[0].client_option' | grep -q 'theme={\"background\":\"#0e1012\"'"
check "access: terminal: started, and at boot" sh -c "grep -qx 'init enable' '$AC/init.log' && grep -qx 'init restart' '$AC/init.log'"
check "access: terminal: set up twice, one section" [ "$(pa term_setup; uci -q show ttyd | grep -c '=ttyd$')" = 1 ]
check "access: terminal off" [ "$(pa term_set off | jsonfilter -e '@.enabled')" = false ]
check "access: terminal off: stopped, and not at boot" sh -c "grep -qx 'init stop' '$AC/init.log' && grep -qx 'init disable' '$AC/init.log' && [ \"\$(uci -q get 'ttyd.@ttyd[0].enable')\" = 0 ]"
rm -f /etc/config/ttyd

echo "# pirate-radio-ui: capture workbench (pirate-capture)"
RC=/usr/libexec/rpcd/pirate.capture
check "capture: ACL is valid JSON" jsonfilter -i /usr/share/rpcd/acl.d/pirate-capture.json -e '@' -q
check "capture: rpcd plugin offers start and status" sh -c '"'"$RC"'" list | jsonfilter -e "@.start.iface" | grep -qx str && "'"$RC"'" list | jsonfilter -e "@.status" >/dev/null'
check "capture: interfaces is valid JSON" sh -c 'pirate-capture interfaces | jsonfilter -e "@" >/dev/null'
check "capture: idle status" sh -c 'pirate-capture status | jsonfilter -e "@.running" | grep -qx false'
check "capture: list is valid JSON" sh -c 'pirate-capture list | jsonfilter -e "@" >/dev/null'
check "capture: start rejects an unknown interface" sh -c 'pirate-capture start nosuchif0 "" "" | jsonfilter -e "@.error" | grep -q "no such interface"'
check "capture: start rejects a filter with metacharacters" sh -c 'pirate-capture start lo "; reboot" "" | jsonfilter -e "@.error" | grep -q "disallowed"'

echo "# pirate-radio-ui: passive handshake capture (pirate-handshake)"
RH=/usr/libexec/rpcd/pirate.handshake
check "handshake: ACL is valid JSON" jsonfilter -i /usr/share/rpcd/acl.d/pirate-handshake.json -e '@' -q
check "handshake: rpcd plugin offers start and radios" sh -c '"'"$RH"'" list | jsonfilter -e "@.start.channel" | grep -qx str && "'"$RH"'" list | jsonfilter -e "@.radios" >/dev/null'
check "handshake: radios is valid JSON" sh -c 'pirate-handshake radios | jsonfilter -e "@" >/dev/null'
check "handshake: idle status" sh -c 'pirate-handshake status | jsonfilter -e "@.running" | grep -qx false'
check "handshake: start rejects a non-numeric channel" sh -c 'pirate-handshake start phy0 abc "" | jsonfilter -e "@.error" | grep -q "channel must be a number"'
check "handshake: start rejects a channel out of range" sh -c 'pirate-handshake start phy0 999 "" | jsonfilter -e "@.error" | grep -q "out of range"'
check "handshake: start rejects an unknown radio" sh -c 'pirate-handshake start nosuchphy 6 "" | jsonfilter -e "@.error" | grep -q "no such radio"'

echo "# pirate-radio-ui: firmware flasher (pirate-firmware)"
RF=/usr/libexec/rpcd/pirate.firmware
IMGF="$T/fw.img"
# A mock sysupgrade so no real flash is ever attempted: -T fails only when
# MOCK_SYSUP_FAIL is set, -b writes a dummy backup, apply is a no-op.
FWM="$T/fwmock"; mkdir -p "$FWM"
cat > "$FWM/sysupgrade" <<'EOF'
#!/bin/sh
prev=; bkp=
for a; do [ "$prev" = "-b" ] && bkp=$a; prev=$a; done
if [ -n "$bkp" ]; then echo backup-data > "$bkp"; exit 0; fi
case " $* " in *" -T "*) [ -n "$MOCK_SYSUP_FAIL" ] && exit 1; exit 0 ;; esac
exit 0
EOF
chmod +x "$FWM/sysupgrade"
export PIRATE_FIRMWARE_IMG="$IMGF"
export PIRATE_SYSUPGRADE="$FWM/sysupgrade"
export PIRATE_FIRMWARE_BACKUPS="$T"
rm -f "$IMGF" "$IMGF.ok"
check "firmware: ACL is valid JSON" jsonfilter -i /usr/share/rpcd/acl.d/pirate-firmware.json -e '@' -q
check "firmware: rpcd plugin offers status, verify, apply, fetch" sh -c '"'"$RF"'" list | jsonfilter -e "@.status" >/dev/null && "'"$RF"'" list | jsonfilter -e "@.verify" >/dev/null && "'"$RF"'" list | jsonfilter -e "@.apply.mode" | grep -qx str && "'"$RF"'" list | jsonfilter -e "@.fetch.url" | grep -qx str'
check "firmware: status with nothing staged" sh -c 'pirate-firmware status | jsonfilter -e "@.staged" | grep -qx false'
check "firmware: verify with no image errors" sh -c 'pirate-firmware verify | jsonfilter -e "@.error" | grep -q "no image staged"'
check "firmware: apply with no image refuses" sh -c 'pirate-firmware apply keep | jsonfilter -e "@.error" | grep -q "no image staged"'
check "firmware: fetch rejects a non-http URL" sh -c 'pirate-firmware fetch ftp://x/y | jsonfilter -e "@.error" | grep -q "http"'
head -c 4096 /dev/zero > "$IMGF"
check "firmware: verify accepts a good image" sh -c 'pirate-firmware verify | jsonfilter -e "@.ok" | grep -qx true'
check "firmware: status shows staged and verified" sh -c 'pirate-firmware status | jsonfilter -e "@.verified" | grep -qx true'
check "firmware: apply reports flashing for a verified image" sh -c 'pirate-firmware apply keep | jsonfilter -e "@.message" | grep -q "flashing now"'
check "firmware: verify rejects a bad image" sh -c 'MOCK_SYSUP_FAIL=1 pirate-firmware verify | jsonfilter -e "@.ok" | grep -qx false'
check "firmware: apply refuses an unverifiable image" sh -c 'MOCK_SYSUP_FAIL=1 pirate-firmware apply keep | jsonfilter -e "@.error" | grep -q "not flashing"'
check "firmware: backup writes an archive and reports its size" sh -c '[ "$(pirate-firmware backup | jsonfilter -e "@.size")" -gt 0 ]'
check "firmware: clear discards the staged image" sh -c 'pirate-firmware clear >/dev/null; pirate-firmware status | jsonfilter -e "@.staged" | grep -qx false'
# The CGIs ask rpcd whether the page's session may make their call: here a
# stand-in, which lets the session aaaa… (and none other)
cat > "$T/ubus-session" <<-'EOF'
	#!/bin/sh
	case "$*" in
	*'"ubus_rpc_session":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"'*) echo '{ "access": true }' ;;
	*) echo '{ "access": false }' ;;
	esac
EOF
chmod +x "$T/ubus-session"
export CGI_UBUS="$T/ubus-session" CGI_OK="pirate_sid=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
rm -f "$PIRATE_FIRMWARE_IMG"
check "upload CGI: a page not signed in is refused, and nothing staged" sh -c 'printf hello | CONTENT_LENGTH=5 PIRATE_UBUS=$CGI_UBUS sh /www/cgi-bin/pirate-upload | tail -1 | jsonfilter -e "@.error" | grep -q "^sign in first" && [ ! -e "$PIRATE_FIRMWARE_IMG" ]'
check "upload CGI: a session rpcd does not let is refused" sh -c 'printf hello | CONTENT_LENGTH=5 PIRATE_UBUS=$CGI_UBUS HTTP_COOKIE="pirate_sid=00000000000000000000000000000000" sh /www/cgi-bin/pirate-upload | tail -1 | jsonfilter -e "@.error" | grep -q "^sign in first"'
check "upload CGI: what is not a session id gets nowhere" sh -c 'printf hello | CONTENT_LENGTH=5 PIRATE_UBUS=$CGI_UBUS HTTP_COOKIE="pirate_sid=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"x\":\"" sh /www/cgi-bin/pirate-upload | tail -1 | jsonfilter -e "@.error" | grep -q "^sign in first"'
check "upload CGI: stages the posted body" sh -c 'printf hello | CONTENT_LENGTH=5 PIRATE_UBUS=$CGI_UBUS HTTP_COOKIE="other=1; $CGI_OK" sh /www/cgi-bin/pirate-upload | tail -1 | jsonfilter -e "@.ok" | grep -qx true && [ -s "$PIRATE_FIRMWARE_IMG" ]'
check "upload CGI: rejects an empty body" sh -c 'CONTENT_LENGTH=0 PIRATE_UBUS=$CGI_UBUS HTTP_COOKIE=$CGI_OK sh /www/cgi-bin/pirate-upload </dev/null | tail -1 | jsonfilter -e "@.error" | grep -q "no data"'
check "upload CGI: rejects an oversize body" sh -c 'CONTENT_LENGTH=100 PIRATE_UPLOAD_MAX=10 PIRATE_UBUS=$CGI_UBUS HTTP_COOKIE=$CGI_OK sh /www/cgi-bin/pirate-upload </dev/null | tail -1 | jsonfilter -e "@.error" | grep -q "too large"'
# A file pulled off the phone, for a signed-in page only
export PIRATE_PHONE_STAGE="$T/phone-stage"
mkdir -p "$PIRATE_PHONE_STAGE"
printf 'a photo' > "$PIRATE_PHONE_STAGE/IMG_0001.jpg"
check "phone download: a page not signed in is refused" sh -c 'QUERY_STRING=f=IMG_0001.jpg PIRATE_UBUS=$CGI_UBUS sh /www/cgi-bin/pirate-phone-dl | grep -q "^Status: 403" && ! QUERY_STRING=f=IMG_0001.jpg PIRATE_UBUS=$CGI_UBUS sh /www/cgi-bin/pirate-phone-dl | grep -q "a photo"'
check "phone download: a signed-in page gets the file" sh -c 'QUERY_STRING=f=IMG_0001.jpg PIRATE_UBUS=$CGI_UBUS HTTP_COOKIE=$CGI_OK sh /www/cgi-bin/pirate-phone-dl | tail -1 | grep -qx "a photo"'
check "phone download: signed in, still nothing but the staged file" sh -c 'QUERY_STRING=f=../../etc/passwd PIRATE_UBUS=$CGI_UBUS HTTP_COOKIE=$CGI_OK sh /www/cgi-bin/pirate-phone-dl | grep -q "^Status: 404"'

echo "# pirate-radio-ui: GPS plug and play (pirate-gps)"
[ -f /etc/config/gpsd ] || : > /etc/config/gpsd
uci -q batch <<-'EOF'
	set gpsd.core=gpsd
	delete gpsd.core.devices
	add_list gpsd.core.devices=/dev/ttyACM0
	add_list gpsd.core.devices=/dev/ttyUSB0
	commit gpsd
EOF
GD="$T/gpsdev"; mkdir -p "$GD/dev"
cat > "$T/fake-gpsd" <<-'EOF'
	#!/bin/sh
	echo "$*" >> "$PIRATE_TEST_CALLS"
EOF
chmod +x "$T/fake-gpsd"
gsync() { : > "$T/gsync.log"; env PIRATE_GPSD_INIT="$T/fake-gpsd" PIRATE_DEV_ROOT="$GD" PIRATE_TEST_CALLS="$T/gsync.log" pirate-gps sync "$@" > /dev/null 2>&1; cat "$T/gsync.log"; }
check "gps pnp: no GPS plugged in -> gpsd stopped" [ "$(gsync)" = stop ]
: > "$GD/dev/ttyACM0"
check "gps pnp: GPS plugged in -> gpsd started" [ "$(gsync)" = start ]
check "gps pnp: the device being removed counts as gone" [ "$(gsync /dev/ttyACM0)" = stop ]
check "gps pnp: present reports a plugged-in GPS" env PIRATE_DEV_ROOT="$GD" pirate-gps present
# The tty hotplug hook (hotplug-call sources it; here it runs under sh).
GH=/etc/hotplug.d/tty/20-pirate-gps
ghp() { : > "$T/gsync.log"; env PIRATE_GPS_ACTIVE="$T/gps.active" PIRATE_GPSD_INIT="$T/fake-gpsd" PIRATE_DEV_ROOT="$GD" PIRATE_TEST_CALLS="$T/gsync.log" "$@" sh "$GH" > /dev/null 2>&1; cat "$T/gsync.log"; }
: > "$T/gps.active"
check "gps hotplug: GPS plugged in starts gpsd" [ "$(ghp ACTION=add DEVNAME=ttyACM0)" = start ]
check "gps hotplug: GPS removed stops gpsd" [ "$(ghp ACTION=remove DEVNAME=ttyACM0)" = stop ]
check "gps hotplug: other serial devices are ignored" [ -z "$(ghp ACTION=add DEVNAME=ttyS1)" ]
# A PortaPack on Mayhem firmware: its USB console takes /dev/ttyACM0.
mkusb 1-3 1d50 6018 "" "PortaPack Mayhem"
mkdir -p "$T/sys/bus/usb/devices/1-3/1-3:1.0" "$T/sys/class/tty/ttyACM0"
ln -s "$T/sys/bus/usb/devices/1-3/1-3:1.0" "$T/sys/class/tty/ttyACM0/device"
check "gps pnp: a PortaPack's console is not a GPS" [ "$(gsync)" = stop ]
check "gps hotplug: a PortaPack plugged in leaves gpsd stopped" [ "$(ghp ACTION=add DEVNAME=ttyACM0)" = stop ]
: > "$GD/dev/ttyUSB0"
check "gps pnp: a GPS beside a PortaPack starts gpsd" [ "$(gsync)" = start ]
rm -f "$GD/dev/ttyUSB0"
# An ESP32 board on the chip's own USB takes /dev/ttyACM0 as well (an
# ESP32-C5's, as the XIAO's is); then the PortaPack again
mkusb 1-7 303a 1001 "38:44:BE:A3:FD:F0" "USB JTAG/serial debug unit"
mkdir -p "$T/sys/bus/usb/devices/1-7/1-7:1.0"
rm -f "$T/sys/class/tty/ttyACM0/device"
ln -s "$T/sys/bus/usb/devices/1-7/1-7:1.0" "$T/sys/class/tty/ttyACM0/device"
check "gps pnp: an ESP32 board is not a GPS" [ "$(gsync)" = stop ]
check "gps hotplug: an ESP32 board plugged in leaves gpsd stopped" [ "$(ghp ACTION=add DEVNAME=ttyACM0)" = stop ]
# An M5StickC Plus: its FTDI, which says "M5stack", takes /dev/ttyUSB0 (its
# port inside the USB interface, as the kernel puts a USB-to-serial chip's);
# an FTDI that says anything else may be a GPS's
mkusb 1-8 0403 6001 495261468D M5stack
mkdir -p "$T/sys/bus/usb/devices/1-8/1-8:1.0/ttyUSB0" "$T/sys/class/tty/ttyUSB0"
ln -s "$T/sys/bus/usb/devices/1-8/1-8:1.0/ttyUSB0" "$T/sys/class/tty/ttyUSB0/device"
: > "$GD/dev/ttyUSB0"
check "gps pnp: an M5StickC Plus is not a GPS" [ "$(gsync)" = stop ]
echo "FT232R USB UART" > "$T/sys/bus/usb/devices/1-8/product"
check "gps pnp: another FTDI may be a GPS's" [ "$(gsync)" = start ]
rm -f "$GD/dev/ttyUSB0" "$T/sys/class/tty/ttyUSB0/device"
rm -rf "$T/sys/bus/usb/devices/1-8" "$T/sys/class/tty/ttyUSB0"
rm -f "$T/sys/class/tty/ttyACM0/device"
rm -rf "$T/sys/bus/usb/devices/1-7"
ln -s "$T/sys/bus/usb/devices/1-3/1-3:1.0" "$T/sys/class/tty/ttyACM0/device"
check "status: notes a PortaPack in Mayhem mode" sh -c 'pirate-radio status | grep -q "^  note: PortaPack (1d50:6018) is in Mayhem mode"'
check "status: a PortaPack in Mayhem mode is not a radio" sh -c '. /usr/share/pirate-radio/lib.sh; ! pirate_usb_radios | grep -q 1d50:6018'
rm -f "$T/gps.active"
check "gps hotplug: nothing while pirate-gps is stopped" [ -z "$(ghp ACTION=add DEVNAME=ttyACM0)" ]

echo "# DreamPi (dreampi; tests/fakemodem plays the modem and the Dreamcast)"
DP="$T/dp"
mkdir -p "$DP/bin" "$DP/run"
# (DP too: the mocks below read their canned replies from it)
export DP DREAMPI_RUN="$DP/run" DP_CALLS="$DP/calls"
# A Conexant USB modem (Dell NW147) on ttyACM1, a u-blox GPS on ttyACM2
mkusb 1-4 0572 1340 "" "USB Modem"
mkusb 1-5 1546 01a7 "" "u-blox 7 - GPS/GNSS Receiver"
for p in 1-4:ttyACM1 1-5:ttyACM2; do
	mkdir -p "$T/sys/bus/usb/devices/${p%:*}/${p%:*}:1.0" "$T/sys/class/tty/${p#*:}"
	ln -s "$T/sys/bus/usb/devices/${p%:*}/${p%:*}:1.0" "$T/sys/class/tty/${p#*:}/device"
done
for m in nft pppd dcnet uclient-fetch init firewall dnsmasq-init; do
	cat > "$DP/bin/$m" <<-'EOF'
		#!/bin/sh
		# A mock: records how it was called (nft: its rules, from stdin)
		m=${0##*/}
		case "$m $1" in
		"init enabled") exit 0 ;;
		"nft -f") cat >> "$DP_CALLS.nft" ;;
		esac
		echo "$m $*" >> "$DP_CALLS"
	EOF
	chmod +x "$DP/bin/$m"
done
dpenv() { env PATH="$DP/bin:$PATH" DREAMPI_INIT="$DP/bin/init" DREAMPI_FIREWALL="$DP/bin/firewall" DREAMPI_DNSMASQ_INIT="$DP/bin/dnsmasq-init" "$@"; }
DPMODEM="/dev/ttyACM1 0572:1340 Conexant USB modem (Dell NW147, Lenovo RD02-D400, TRENDnet TFM-561U)"
check "dreampi: daemon and DCNet client run" sh -c 'dreampi -h 2>&1 | grep -q "usage: dreampi" && dcnet -x 2>&1 | grep -q Usage'
check "dreampi: finds the modem, not the GPS or the PortaPack" [ "$(. /usr/share/dreampi/lib.sh; dreampi_modems)" = "$DPMODEM" ]
uci add_list gpsd.core.devices=/dev/ttyACM1
: > "$GD/dev/ttyACM1"
check "gps pnp: a DreamPi modem is not a GPS" [ "$(gsync)" = stop ]
rm -f "$GD/dev/ttyACM1"
uci revert gpsd

# DreamPi's NAT fixes; the list is someone else's, so lines that aren't
# "<from> <to> [port [tcp|udp]]" never reach nft
printf '%s\n' '# a comment' '172.17.18.2 146.185.135.179 9500' '172.16.0.21 146.185.135.179 9500 udp' \
	'63.251.242.131 146.185.135.179' '1.2.3.4 5.6.7.8 80 tcp; flush ruleset' '1.2.3.4 5.6.7.8 80 icmp' \
	'1.2.3.4 5.6.7.8 99999' '01.2.3.4 5.6.7.8 80' '1.2.3 5.6.7.8 80' '1.2.3.4 $(reboot) 80' > "$DP/run/dnat.txt"
dpenv /usr/libexec/dreampi/nat apply
check "nat: a TCP rule" has "$DP_CALLS.nft" 'iifname "dc0" ip daddr 172.17.18.2 tcp dport 9500 dnat to 146.185.135.179:9500$'
check "nat: a UDP rule" has "$DP_CALLS.nft" 'iifname "dc0" ip daddr 172.16.0.21 udp dport 9500 dnat to 146.185.135.179:9500$'
check "nat: an every-port rule" has "$DP_CALLS.nft" 'iifname "dc0" ip daddr 63.251.242.131 meta l4proto tcp dnat to 146.185.135.179$'
check "nat: malformed lines skipped" [ "$(grep -c ' dnat to ' "$DP_CALLS.nft")" = 3 ]
check "nat: TTL 64 and the PowerSmash SYN fix" sh -c "grep -q 'iifname \"dc0\" ip ttl set 64' '$DP_CALLS.nft' && grep -q 'tcp sport 3200-3205 add @syn_seen' '$DP_CALLS.nft'"
rm -f "$DP/run/dnat.txt" "$DP_CALLS.nft"
dpenv /usr/libexec/dreampi/nat apply
check "nat: the shipped list when none was fetched" [ "$(grep -c ' dnat to ' "$DP_CALLS.nft")" = "$(grep -c '^[0-9]' /usr/share/dreampi/dnat.txt)" ]

# The call script (pppd, the DCNet client and Dreamcast Now mocked)
uci set dreampi.main.dcnow=0
uci commit dreampi
: > "$DP_CALLS"
dpenv DREAMPI_TTY=/dev/ttyACM1 DREAMPI_BAUD=57600 /usr/libexec/dreampi/call ppp 5551234
check "call: pppd as DreamPi runs it" has "$DP_CALLS" "^pppd /dev/ttyACM1 57600 192.168.169.1:192.168.169.2 nodetach auth ms-dns 192.168.169.1 ktune noccp noipv6 ifname dc0$"
dpenv DREAMPI_TTY=/dev/ttyACM1 DREAMPI_BAUD=57600 /usr/libexec/dreampi/call dcnet 5551234
check "call: DCNet on its first port" has "$DP_CALLS" "^dcnet -t /dev/ttyACM1 -b 57600 -p 7654$"
dpenv DREAMPI_TTY=/dev/ttyACM1 DREAMPI_BAUD=57600 /usr/libexec/dreampi/call dcnet 005360010013
check "call: DCNet's second-port numbers" has "$DP_CALLS" "^dcnet -t /dev/ttyACM1 -b 57600 -p 7656$"

# Dreamcast Now: id = sha256 of the MAC address in capitals; the name last
# looked up (appspot excluded), and a shared name only once per call
mkdir -p "$T/sys/class/net/br-lan"
echo 94:83:c4:90:c2:d4 > "$T/sys/class/net/br-lan/address"
: > "$DP_CALLS"
env PATH="$DP/bin:$PATH" DREAMPI_DCNOW_INTERVAL=1 /usr/libexec/dreampi/dcnow report &
dcn=$!
sleep 2
q() { echo "Nov  2 16:39:24 dnsmasq[1]: query[A] $1 from 192.168.169.2" >> "$DP/run/dns.log"; }
q master.quake3arena.com
sleep 2
q dcnow-2016.appspot.com
sleep 2
q gameloft.example.net
sleep 3
kill "$dcn"
wait "$dcn" 2> /dev/null
sha() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
check "dcnow: posts under the MAC's hash" has "$DP_CALLS" "https://dcnow-2016.appspot.com/api/update/$(sha 94:83:C4:90:C2:D4)/"
check "dcnow: an empty update before any lookup" has "$DP_CALLS" "--post-data= "
check "dcnow: the game server's hash" has "$DP_CALLS" "--post-data=dns_query=$(sha master.quake3arena.com) "
check "dcnow: appspot lookups are not reported" sh -c "! grep -q '$(sha dcnow-2016.appspot.com)' '$DP_CALLS'"
check "dcnow: a shared name once" [ "$(grep -c "$(sha gameloft.example.net)" "$DP_CALLS")" = 1 ]

# The name on the list: the site's configure form, over plain HTTP (nc
# mocked as dreamcast.online: the form for a GET; for a POST, the form with
# the name sent, kept unless site-ignore says not (the real site's answer for
# a name another Dreamcast has), or a 403 when told to refuse)
cat > "$DP/bin/nc" <<-'EOF'
	#!/bin/sh
	req=$(cat)
	echo "$req" >> "$DP_CALLS.nc"
	case "$req" in
	GET*) name=$(cat "$DP/site-name") ;;
	POST*)
		[ -e "$DP/site-refuse" ] && { printf 'HTTP/1.0 403 Forbidden\r\n\r\n'; exit 0; }
		name=$(cat "$DP/site-name-next")
		[ -e "$DP/site-ignore" ] || echo "$name" > "$DP/site-name"
		;;
	esac
	printf 'HTTP/1.0 200 OK\r\nContent-Type: text/html\r\nset-cookie: csrftoken=COOKIE123; expires=x; Path=/\r\n\r\n'
	printf '<form method="POST" action="/now/configure/x/">\n<input type="hidden" name="csrfmiddlewaretoken" value="TOKEN456">\n'
	printf '<input type="text" name="username" value="%s" maxlength="500" required id="id_username">\n</form>\n' "$name"
EOF
chmod +x "$DP/bin/nc"
echo Unnamed_2bec1b > "$DP/site-name"
echo "Pirate Radio &amp; Co" > "$DP/site-name-next"
dcn_fails() { ! dpenv /usr/libexec/dreampi/dcnow name "$1" > /dev/null 2>&1; }
check "dcnow: the id is the MAC's hash" [ "$(dpenv /usr/libexec/dreampi/dcnow id)" = "$(sha 94:83:C4:90:C2:D4)" ]
check "dcnow: reads the name it's listed under" [ "$(dpenv /usr/libexec/dreampi/dcnow name)" = Unnamed_2bec1b ]
: > "$DP_CALLS.nc"
check "dcnow: sets a new name" [ "$(dpenv /usr/libexec/dreampi/dcnow name 'Pirate Radio & Co')" = "Pirate Radio & Co" ]
check "dcnow: with the form's cookie and token, the name encoded" sh -c "grep -q '^Cookie: csrftoken=COOKIE123' '$DP_CALLS.nc' && grep -q '^csrfmiddlewaretoken=TOKEN456&username=%50%69%72%61%74%65%20%52%61%64%69%6F%20%26%20%43%6F&email_hash=$' '$DP_CALLS.nc'"
echo "Taken Name" > "$DP/site-name-next"
: > "$DP/site-ignore"
check "dcnow: a name the site shows back but doesn't keep is an error" dcn_fails "Taken Name"
rm -f "$DP/site-ignore"
: > "$DP/site-refuse"
check "dcnow: a refused name is an error" dcn_fails "Pirate Radio"
rm -f "$DP/site-refuse"
echo Unnamed_2bec1b > "$DP/site-name"

# Reporting as a DreamPi: its MAC address, hashed as DreamPi does, or its id
uci set dreampi.main.dcnow_id=B8:27:EB:12:34:56
check "dcnow: as a DreamPi, by its MAC address" [ "$(dpenv /usr/libexec/dreampi/dcnow id)" = "$(sha B8:27:EB:12:34:56)" ]
uci set dreampi.main.dcnow_id="$(sha x)"
check "dcnow: as a DreamPi, by its id" [ "$(dpenv /usr/libexec/dreampi/dcnow id)" = "$(sha x)" ]
uci delete dreampi.main.dcnow_id

# DreamPi's configuration helper on port 1998, for the site's configure page
uci set dreampi.main.dcnow=1
uci commit dreampi
check "dcnow: config reports the id and the setting" [ "$(dpenv /usr/libexec/dreampi/dcnow config)" = "{\"mac_address\": \"$(sha 94:83:C4:90:C2:D4)\", \"is_enabled\": true}" ]
dcnow-config -p 18998 > "$DP/helper.log" 2>&1 &
dch=$!
sleep 1
# (requests piped straight in: $(...) would drop the blank line that ends
# the headers)
hreq() { /bin/busybox nc 127.0.0.1 18998 | tr -d '\r' > "$DP/helper.out"; }
printf 'GET / HTTP/1.0\r\nHost: dreampi.local:1998\r\nOrigin: http://dreamcast.online\r\n\r\n' | hreq
check "helper: a GET gets the id, open to the site" sh -c "grep -qx 'Access-Control-Allow-Origin: \\*' '$DP/helper.out' && grep -q '\"mac_address\": \"$(sha 94:83:C4:90:C2:D4)\"' '$DP/helper.out'"
printf 'OPTIONS / HTTP/1.0\r\nOrigin: http://dreamcast.online\r\nAccess-Control-Request-Method: GET\r\nAccess-Control-Request-Private-Network: true\r\n\r\n' | hreq
check "helper: the private-network preflight is allowed" sh -c "head -n 1 '$DP/helper.out' | grep -q ' 204 ' && grep -qx 'Access-Control-Allow-Private-Network: true' '$DP/helper.out'"
printf 'POST /toggle/ HTTP/1.0\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 32\r\n\r\ndisable=Disable+Dreamcast+Now%%21' | hreq
check "helper: the site's Disable button turns reporting off" sh -c "grep -q '\"is_enabled\": false' '$DP/helper.out' && [ \"\$(uci get dreampi.main.dcnow)\" = 0 ]"
printf 'POST /toggle/ HTTP/1.0\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 30\r\n\r\nenable=Enable+Dreamcast+Now%%21' | hreq
check "helper: and Enable on" sh -c "grep -q '\"is_enabled\": true' '$DP/helper.out' && [ \"\$(uci get dreampi.main.dcnow)\" = 1 ]"
kill "$dch"
uci set dreampi.main.dcnow=0
uci commit dreampi

# The init script (procd calls stubbed)
cat > "$DP/init-harness.sh" <<-'EOF'
	. /lib/functions.sh
	procd_open_instance() { printf 'instance %s:' "$1"; }
	procd_set_param() { [ "$1" = command ] && shift && printf ' %s' "$*"; }
	procd_append_param() { [ "$1" = command ] && shift && printf ' %s' "$*"; }
	procd_close_instance() { echo; }
	. /etc/init.d/dreampi
	start_service
	wait
EOF
: > /dev/ttyACM1
dpinit() { dpenv DREAMPI_PAP_SECRETS="$DP/pap-secrets" sh "$DP/init-harness.sh" > "$DP/init.out" 2>&1; }
dpinit
dpinit
check "init: the modem daemon on the modem" has "$DP/init.out" "^instance modem: /usr/sbin/dreampi -t /dev/ttyACM1 -b 57600 -s ppp -c /usr/libexec/dreampi/call -S $DP/run/state$"
check "init: the Dreamcast's DNS server" has "$DP/init.out" "^instance dns: /usr/sbin/dnsmasq -k -C $DP/run/dnsmasq.conf$"
check "init: DNS on the link, through DreamPi's servers" sh -c "grep -qx 'listen-address=192.168.169.1' '$DP/run/dnsmasq.conf' && grep -qx 'server=46.101.91.123' '$DP/run/dnsmasq.conf' && grep -qx 'server=209.50.50.129' '$DP/run/dnsmasq.conf'"
check "init: PAP takes any login, added once" [ "$(grep -c '^\*[[:space:]]\*[[:space:]]""[[:space:]]\*$' "$DP/pap-secrets")" = 1 ]
uci set dreampi.main.dial_tone=0
uci set dreampi.main.service=dcnet
uci commit dreampi
dpinit
check "init: service and dial tone settings" has "$DP/init.out" "^instance modem: .* -s dcnet .* -n$"
uci set dreampi.main.enabled=0
uci commit dreampi
dpinit
check "init: nothing runs when turned off" sh -c "! grep -q instance '$DP/init.out'"
uci set dreampi.main.enabled=1
uci set dreampi.main.dial_tone=1
uci set dreampi.main.service=ppp
uci commit dreampi
dpinit
check "init: the Dreamcast Now helper with the modem" has "$DP/init.out" "^instance config: /usr/sbin/dcnow-config$"

# dreampi.local, where the site's configure page looks, is this router
[ -f /etc/config/network ] || : > /etc/config/network
uci set network.lan=interface
uci set network.lan.ipaddr=10.69.4.20/24
uci commit network
uci -q delete dhcp.dreampi_local
uci commit dhcp
: > "$DP_CALLS"
dpinit
check "init: dreampi.local is this router" sh -c "[ \"\$(uci get dhcp.dreampi_local.name) \$(uci get dhcp.dreampi_local.ip)\" = 'dreampi.local 10.69.4.20' ] && grep -qx 'dnsmasq-init reload' '$DP_CALLS'"
: > "$DP_CALLS"
dpinit
check "init: dnsmasq left alone when that's unchanged" sh -c "! grep -q dnsmasq-init '$DP_CALLS'"

# DMZ: a firewall redirect of everything from the internet to the Dreamcast,
# the firewall reloaded only when that changes
[ -f /etc/config/firewall ] || : > /etc/config/firewall
check "init: no DMZ by default" sh -c "! uci -q get firewall.dreamcast_dmz"
uci set dreampi.main.dmz=1
uci commit dreampi
: > "$DP_CALLS"
dpinit
check "init: DMZ to the Dreamcast" sh -c "[ \"\$(uci get firewall.dreamcast_dmz.dest_ip) \$(uci get firewall.dreamcast_dmz.proto) \$(uci get firewall.dreamcast_dmz.src)\" = '192.168.169.2 all wan' ] && grep -qx 'firewall reload' '$DP_CALLS'"
: > "$DP_CALLS"
dpinit
check "init: the firewall left alone when the DMZ is unchanged" sh -c "! grep -q firewall '$DP_CALLS'"

# The modem pulled out: everything DreamPi runs or set up stops, and comes
# back when it's plugged in again
rm -f /dev/ttyACM1
: > "$DP_CALLS"
dpinit
check "unplugged: nothing runs" sh -c "! grep -q '^instance' '$DP/init.out'"
check "unplugged: no DMZ, no dreampi.local" sh -c "! uci -q get firewall.dreamcast_dmz && ! uci -q get dhcp.dreampi_local && grep -qx 'firewall reload' '$DP_CALLS' && grep -qx 'dnsmasq-init reload' '$DP_CALLS'"
check "unplugged: the packet fixes are cleared" grep -q '^nft delete table ip dreampi' "$DP_CALLS"
: > /dev/ttyACM1
dpinit
check "plugged in again: all back" sh -c "[ \"\$(grep -c '^instance' '$DP/init.out')\" = 3 ] && uci -q get firewall.dreamcast_dmz > /dev/null && uci -q get dhcp.dreampi_local > /dev/null"
uci set dreampi.main.enabled=0
uci commit dreampi
dpinit
check "init: no DMZ when turned off" sh -c "! uci -q get firewall.dreamcast_dmz && ! grep -q '^instance' '$DP/init.out'"
uci set dreampi.main.enabled=1
uci set dreampi.main.dmz=0
uci commit dreampi
rm -f /dev/ttyACM1

# The hotplug hook: a modem plugged in, any serial device gone
dphp() { : > "$DP_CALLS"; dpenv "$@" sh /etc/hotplug.d/tty/30-dreampi > /dev/null 2>&1; cat "$DP_CALLS"; }
check "hotplug: a modem plugged in starts answering" [ "$(dphp ACTION=add DEVNAME=ttyACM1)" = "init reload" ]
check "hotplug: a GPS plugged in is not a modem" [ -z "$(dphp ACTION=add DEVNAME=ttyACM2)" ]
check "hotplug: a serial device removed: check again" [ "$(dphp ACTION=remove DEVNAME=ttyACM1)" = "init reload" ]
check "hotplug: other devices ignored" [ -z "$(dphp ACTION=add DEVNAME=ttyS0)" ]

# The UI backend
RD=/usr/libexec/rpcd/pirate.dreampi
check "ui: ACL is valid JSON" jsonfilter -i /usr/share/rpcd/acl.d/pirate-dreampi.json -e '@' -q
check "ui: rpcd plugin offers status, log, set" sh -c '"'"$RD"'" list | jsonfilter -e "@.status" >/dev/null && "'"$RD"'" list | jsonfilter -e "@.log" >/dev/null && "'"$RD"'" list | jsonfilter -e "@.set.service" | grep -qx str'
dpenv pirate-dreampi status > "$DP/status.json"
check "ui: status lists the modem" [ "$(jsonfilter -i "$DP/status.json" -e '@.modems[0].id') $(jsonfilter -i "$DP/status.json" -e '@.modems[0].device')" = "0572:1340 /dev/ttyACM1" ]
check "ui: modem plugged in, daemon not running -> starting" [ "$(jsonfilter -i "$DP/status.json" -e '@.state')" = starting ]
check "ui: set rejects an unknown service" sh -c 'pirate-dreampi set "" bogus "" "" | jsonfilter -e "@.error" | grep -q "ppp or dcnet"'
: > "$DP_CALLS"
dpenv pirate-dreampi set 0 dcnet "" 1 > "$DP/status.json"
check "ui: set saves and reloads" sh -c "[ \"\$(uci get dreampi.main.service) \$(uci get dreampi.main.enabled)\" = 'dcnet 0' ] && grep -qx 'init reload' '$DP_CALLS'"
check "ui: turned off -> off" [ "$(jsonfilter -i "$DP/status.json" -e '@.state')" = off ]
dpenv pirate-dreampi set "" "" "" "" 1 > "$DP/status.json"
check "ui: DMZ saved" sh -c "[ \"\$(uci get dreampi.main.dmz)\" = 1 ] && [ \"\$(jsonfilter -i '$DP/status.json' -e '@.dmz')\" = true ]"
check "ui: rpcd plugin takes DMZ" sh -c '"'"$RD"'" list | jsonfilter -e "@.set.dmz" | grep -qx true'
uci set dreampi.main.enabled=1
uci set dreampi.main.service=ppp
uci set dreampi.main.dmz=0
uci commit dreampi
check "ui: log is valid JSON" sh -c 'pirate-dreampi log | jsonfilter -e "@.lines" >/dev/null'
check "ui: rpcd plugin offers the Dreamcast Now name" sh -c '"'"$RD"'" list | jsonfilter -e "@.dcnow_name.name" | grep -qx str && "'"$RD"'" list | jsonfilter -e "@.dcnow" >/dev/null'
check "ui: listed under the site's default name until one is set" [ "$(dpenv pirate-dreampi status | jsonfilter -e '@.dcnow_name')" = "Unnamed_$(sha 94:83:C4:90:C2:D4 | cut -c1-6)" ]
check "ui: a name with a trailing space is refused" sh -c 'pirate-dreampi dcnow_name "Pirate " | jsonfilter -e "@.error" | grep -q "trailing"'
check "ui: a name over 40 characters is refused" sh -c 'pirate-dreampi dcnow_name "$(printf "%041d" 0)" | jsonfilter -e "@.error" | grep -q "40"'
echo "Pirate Radio" > "$DP/site-name-next"
check "ui: sets the name on the site, and keeps it" sh -c "[ \"\$(env PATH='$DP/bin:$PATH' pirate-dreampi dcnow_name 'Pirate Radio' | jsonfilter -e '@.name')\" = 'Pirate Radio' ] && [ \"\$(uci get dreampi.main.dcnow_name)\" = 'Pirate Radio' ]"
check "ui: status shows the name set" [ "$(dpenv pirate-dreampi status | jsonfilter -e '@.dcnow_name')" = "Pirate Radio" ]
echo Someone > "$DP/site-name"
check "ui: the site's own name for this router" [ "$(dpenv pirate-dreampi dcnow | jsonfilter -e '@.name')" = Someone ]
check "ui: a DreamPi identity that isn't a MAC address or id is refused" sh -c 'pirate-dreampi dcnow_id nonsense | jsonfilter -e "@.error" | grep -q "MAC address"'
dpenv pirate-dreampi dcnow_id b8-27-eb-12-34-56 > "$DP/dcnow.json"
check "ui: report as a DreamPi, by its MAC address, under its name" sh -c "[ \"\$(uci get dreampi.main.dcnow_id)\" = B8:27:EB:12:34:56 ] && [ \"\$(jsonfilter -i '$DP/dcnow.json' -e '@.id')\" = '$(sha B8:27:EB:12:34:56)' ] && [ \"\$(env PATH='$DP/bin:$PATH' pirate-dreampi status | jsonfilter -e '@.dcnow_name')\" = Someone ]"
dpenv pirate-dreampi dcnow_id "" > /dev/null
check "ui: and back to this router's own id" sh -c "! uci -q get dreampi.main.dcnow_id && [ \"\$(env PATH='$DP/bin:$PATH' pirate-dreampi status | jsonfilter -e '@.dcnow_id')\" = '$(sha 94:83:C4:90:C2:D4)' ]"
uci -q delete dreampi.main.dcnow_name
uci commit dreampi

# The modem daemon against the fake modem: *69 then a number goes to DCNet,
# a Netlink number is ignored, a plain number to PPP; each call ends with
# "+++" and ATH0, and listening starts over
cat > "$DP/call" <<-'EOF'
	#!/bin/sh
	echo "call $1 $2 $DREAMPI_TTY $DREAMPI_BAUD" >> "$DP_CALLS"
	sleep 1
EOF
chmod +x "$DP/call"
: > "$DP_CALLS"
failed_before=$FAIL
fakemodem -l "$DP/modem" -n "*69,5551234,0,5550000" -c 2 > "$DP/fakemodem.log" 2>&1 &
fm=$!
sleep 1
dreampi -t "$DP/modem" -c "$DP/call" -S "$DP/run/state" -w 1 > "$DP/dreampi.log" 2>&1 &
dpd=$!
i=0
while [ $i -lt 150 ] && [ "$(grep -c '^call' "$DP_CALLS")" -lt 2 ]; do sleep 1; i=$((i + 1)); done
i=0
while [ $i -lt 30 ] && ! grep -q "^state=listening" "$DP/run/state" 2>/dev/null; do sleep 1; i=$((i + 1)); done
check "dreampi: voice mode as DreamPi sets it up" sh -c "grep -q '^cmd AT+FCLASS=8' '$DP/fakemodem.log' && grep -q '^cmd AT+VLS=1' '$DP/fakemodem.log' && grep -q '^cmd AT+VSM=1,8000' '$DP/fakemodem.log' && grep -q '^cmd AT+VTX' '$DP/fakemodem.log'"
check "dreampi: a dial tone with no stray DLE" grep -qE '^tone [1-9][0-9]+ dle 0$' "$DP/fakemodem.log"
check "dreampi: *69 then a number -> DCNet" has "$DP_CALLS" "^call dcnet 5551234 $DP/modem 57600$"
check "dreampi: a Netlink number is ignored" has "$DP/dreampi.log" "heard 0: Netlink"
check "dreampi: a plain number -> PPP" has "$DP_CALLS" "^call ppp 5550000 $DP/modem 57600$"
check "dreampi: after a call, +++ and ATH0" sh -c "[ \"\$(grep -c '^escape' '$DP/fakemodem.log')\" = 2 ]"
check "dreampi: listening again after the calls" grep -q "^state=listening" "$DP/run/state"
kill "$dpd"
wait "$dpd"
check "dreampi: stopped cleanly, state file gone" [ ! -e "$DP/run/state" ]
kill "$fm"
# What the modem and the daemon said, when something above failed
if [ "$FAIL" != "$failed_before" ]; then
	sed 's/^/  dreampi: /' "$DP/dreampi.log"
	tail -n 40 "$DP/fakemodem.log" | sed 's/^/  fakemodem: /'
fi

echo "# the rename from slate-sdr (an upgrade that kept its settings)"
cp /etc/config/pirate-radio "$T/pirate-radio.now"
printf "config storage 'storage'\n\toption mountpoint '/mnt/sdcard'\n\toption dir 'slate-sdr'\n\nconfig job 'ism'\n\toption type 'ism'\n\toption enabled '1'\n" > /etc/config/slate-sdr
for c in fstab uhttpd; do [ -f "/etc/config/$c" ] || : > "/etc/config/$c"; done
uci -q batch <<-'EOF'
	set fstab.slatesdr=mount
	set fstab.slatesdr.target='/mnt/sdcard'
	set fstab.slatesdr.label='SLATESDR'
	set uhttpd.slatesdr=uhttpd
	add_list uhttpd.slatesdr.listen_http='0.0.0.0:8081'
	commit fstab
	commit uhttpd
EOF
sh /etc/uci-defaults/10-pirate-radio-migrate
check "rename: the old settings become pirate-radio's" sh -c '[ ! -e /etc/config/slate-sdr ] && [ "$(uci get pirate-radio.ism.enabled)" = 1 ]'
check "upgrade: settings from before get the web receiver's job, switched on" [ "$(uci get pirate-radio.websdr.type)$(uci get pirate-radio.websdr.enabled)" = websdr1 ]
uci set pirate-radio.websdr.enabled=0
uci commit pirate-radio
sh /etc/uci-defaults/10-pirate-radio-migrate
check "upgrade: a web receiver switched off since stays off" [ "$(uci get pirate-radio.websdr.enabled)" = 0 ]
check "rename: the card folder setting follows" [ "$(uci get pirate-radio.storage.dir)" = pirate-radio ]
check "rename: a card labelled SLATESDR still mounts" sh -c '[ "$(uci get fstab.sdcard_slatesdr.label)" = SLATESDR ] && ! uci -q get fstab.slatesdr'
# Nothing on the card may run: its mounts get noexec, nosuid and nodev, once, keeping the other options
check "noexec: a fresh install mounts the card with noexec, nosuid and nodev" grep -q "set fstab.pirateradio.options='rw,noatime,noexec,nosuid,nodev'" /etc/uci-defaults/90-pirate-radio
check "noexec: the old card's mount (no options set) gets them" [ "$(uci get fstab.sdcard_slatesdr.options)" = rw,noexec,nosuid,nodev ]
uci set fstab.pirateradio=mount
uci set fstab.pirateradio.options='rw,noatime,sync'
uci commit fstab
sh /etc/uci-defaults/10-pirate-radio-migrate
check "noexec: a card mount from before gets them added, keeping what was set" [ "$(uci get fstab.pirateradio.options)" = rw,noatime,sync,noexec,nosuid,nodev ]
sh /etc/uci-defaults/10-pirate-radio-migrate
check "noexec: once: a second run changes nothing" [ "$(uci get fstab.pirateradio.options)" = rw,noatime,sync,noexec,nosuid,nodev ]
uci set fstab.pirateradio.options='nodev,rw,noexec,nosuid'
uci commit fstab
sh /etc/uci-defaults/10-pirate-radio-migrate
check "noexec: a config that has them already is left alone, in its order" [ "$(uci get fstab.pirateradio.options)" = nodev,rw,noexec,nosuid ]
uci set fstab.pirateradio.options='rw,noatime,noexec'
uci commit fstab
sh /etc/uci-defaults/10-pirate-radio-migrate
check "noexec: one with some of them gets the rest" [ "$(uci get fstab.pirateradio.options)" = rw,noatime,noexec,nosuid,nodev ]
uci -q delete fstab.pirateradio
uci commit fstab
check "rename: the card's file server keeps its settings" sh -c '[ "$(uci get uhttpd.pirateradio.listen_http)" = 0.0.0.0:8081 ] && ! uci -q get uhttpd.slatesdr'
cp "$T/pirate-radio.now" /etc/config/pirate-radio
uci -q delete fstab.sdcard_slatesdr
uci -q delete uhttpd.pirateradio
uci commit fstab
uci commit uhttpd
# A card written before the rename: its slate-sdr/ folder moves over
mkdir -p "$T/card/slate-sdr/ism"
echo old > "$T/card/slate-sdr/ism/old.json"
uci set pirate-radio.storage.mountpoint="$T/card"
uci commit pirate-radio
echo "/dev/sdb1 $T/card exfat rw 0 0" >> "$PIRATE_PROC/mounts"
sh -c '. /lib/functions.sh; . /usr/share/pirate-radio/lib.sh; config_load pirate-radio; pirate_storage_load'
check "rename: a card's slate-sdr folder becomes pirate-radio" sh -c "[ -f '$T/card/pirate-radio/ism/old.json' ] && [ ! -e '$T/card/slate-sdr' ]"
cp "$T/pirate-radio.now" /etc/config/pirate-radio
card_in

echo "# pirateradio.local: the hostname, and the router's DNS"
[ -f /etc/config/system ] || printf "config system\n\toption hostname 'OpenWrt'\n" > /etc/config/system
uci set system.@system[0].hostname=OpenWrt
uci commit system
sh /etc/uci-defaults/95-pirate-radio-ui > /dev/null 2>&1
check "local: a fresh install is named PirateRadio" [ "$(uci get system.@system[0].hostname)" = PirateRadio ]
uci set system.@system[0].hostname=Galleon
uci commit system
sh /etc/uci-defaults/95-pirate-radio-ui > /dev/null 2>&1
check "local: a name already given is kept" [ "$(uci get system.@system[0].hostname)" = Galleon ]
uci set system.@system[0].hostname=PirateRadio
uci commit system
: > "$DP_CALLS"
lhp() { env PIRATE_DNSMASQ_INIT="$DP/bin/dnsmasq-init" "$@" sh /etc/hotplug.d/iface/30-pirate-local; }
lhp ACTION=ifup INTERFACE=lan
check "local: pirateradio.local on the router's DNS" sh -c "[ \"\$(uci get dhcp.pirate_local.name) \$(uci get dhcp.pirate_local.ip)\" = 'pirateradio.local 10.69.4.20' ] && grep -qx 'dnsmasq-init reload' '$DP_CALLS'"
: > "$DP_CALLS"
lhp ACTION=ifup INTERFACE=lan
lhp ACTION=ifup INTERFACE=wan
check "local: dnsmasq left alone when nothing changed, other interfaces ignored" [ ! -s "$DP_CALLS" ]

echo "# pirate-radio-ui: USB drives plug and play (pirate-usb)"
U="$T/usb"
UM="$U/bin"
mkdir -p "$UM" "$U/blk" "$U/dev" "$U/mnt" "$U/run"
: > "$U/mounts"
export USB_T="$U"
# Mocks: block info (canned per device), mount and umount (a fake
# /proc/mounts), df, logger, the ksmbd and wsdd2 init scripts, ksmbd.adduser,
# and the pirate-usb init script (a reload scans, gives what is mounted
# noexec, nosuid and nodev, and shares, as its start_service does).
cat > "$UM/block" <<-'EOF'
	#!/bin/sh
	[ "$1" = info ] && [ -f "$USB_T/blk/${2#/dev/}" ] && cat "$USB_T/blk/${2#/dev/}"
	exit 0
EOF
cat > "$UM/mount" <<-'EOF'
	#!/bin/sh
	# mount -t <fs> -o <options> <device> <folder>; mount -o bind <folder> <folder>;
	# mount -o remount,<flags> <folder> (the flags added to what is mounted there)
	echo "mount $*" >> "$USB_T/calls"
	case "$1 $2" in
	"-o remount,"*)
		awk -v d="$3" -v f="${2#remount,}" '$2 == d { $4 = $4 "," f; m = 1 } { print } END { exit !m }' \
			"$PIRATE_MOUNTS" > "$PIRATE_MOUNTS.new" || { rm -f "$PIRATE_MOUNTS.new"; exit 32; }
		mv "$PIRATE_MOUNTS.new" "$PIRATE_MOUNTS"
		exit 0
		;;
	esac
	if [ "$1 $2" = "-o bind" ]; then
		l=$(awk -v s="$3" '$2 == s { print $1, $3, $4; exit }' "$PIRATE_MOUNTS")
		[ -n "$l" ] || exit 32
		set -- $l "$4"
		echo "$1 $4 $2 $3 0 0" >> "$PIRATE_MOUNTS"
		exit 0
	fi
	case "$4" in rw,*) [ -e "$USB_T/rofail.${5#/dev/}" ] && exit 32 ;; esac
	echo "$5 $6 $2 $4 0 0" >> "$PIRATE_MOUNTS"
EOF
cat > "$UM/umount" <<-'EOF'
	#!/bin/sh
	echo "umount $*" >> "$USB_T/calls"
	lazy=
	[ "$1" = -l ] && { lazy=1; shift; }
	[ -z "$lazy" ] && [ -e "$USB_T/busy" ] && exit 1
	grep -v " $1 " "$PIRATE_MOUNTS" > "$PIRATE_MOUNTS.new"
	mv "$PIRATE_MOUNTS.new" "$PIRATE_MOUNTS"
EOF
cat > "$UM/df" <<-'EOF'
	#!/bin/sh
	echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
	echo "/dev/x 1000 400 600 40% $2"
EOF
cat > "$UM/logger" <<-'EOF'
	#!/bin/sh
	echo "$*" >> "$USB_T/log"
EOF
cat > "$UM/ksmbd-init" <<-'EOF'
	#!/bin/sh
	n=${0##*/}
	case "$1" in
	running) [ -e "$USB_T/$n.on" ] ;;
	start | restart) echo "$n $1" >> "$USB_T/calls"; : > "$USB_T/$n.on" ;;
	stop) echo "$n $1" >> "$USB_T/calls"; rm -f "$USB_T/$n.on" ;;
	esac
EOF
cp "$UM/ksmbd-init" "$UM/wsdd2-init"
cat > "$UM/adduser" <<-'EOF'
	#!/bin/sh
	# ksmbd.adduser -P <db> -C <conf> [-d] <user>; the password, typed and
	# retyped, on stdin
	echo "adduser $*" >> "$USB_T/calls"
	db= del=
	while [ $# -gt 1 ]; do
		case "$1" in -P) db=$2; shift 2 ;; -C) shift 2 ;; -d) del=1; shift ;; *) shift ;; esac
	done
	if [ -n "$del" ]; then grep -v "^$1:" "$db" > "$db.new"; mv "$db.new" "$db"; exit 0; fi
	read -r a; read -r b
	[ "$a" = "$b" ] || exit 1
	echo "$a" > "$USB_T/pw-got"
	{ grep -v "^$1:" "$db" 2> /dev/null; echo "$1:hash"; } > "$db.new"
	mv "$db.new" "$db"
EOF
cat > "$UM/pirate-usb-init" <<-'EOF'
	#!/bin/sh
	echo "init $*" >> "$USB_T/calls"
	[ "$1" = reload ] && pirate-usb scan && pirate-usb noexec && pirate-usb share
	exit 0
EOF
chmod +x "$UM"/*
uenv() {
	env PATH="$UM:$PATH" PIRATE_USB_ROOT="$U/mnt/usb" PIRATE_USB_RUN="$U/run" PIRATE_SYSFS="$U/sys" \
		PIRATE_DEV_ROOT="$U" PIRATE_MOUNTS="$U/mounts" PIRATE_USB_INIT="$UM/pirate-usb-init" \
		PIRATE_KSMBD_INIT="$UM/ksmbd-init" PIRATE_WSDD2_INIT="$UM/wsdd2-init" PIRATE_KSMBD_ADDUSER="$UM/adduser" \
		PIRATE_KSMBD_SHARES="$U/run/config/ksmbd" PIRATE_KSMBD_PWDDB="$U/ksmbdpwd.db" PIRATE_CARD_MP="$U/sdcard" \
		PIRATE_MAYHEM_TOOL="$UM/mayhem-stub" "$@"
}
pu() { uenv pirate-usb "$@"; }
# Mayhem Mobile's verify, as pirate-usb asks for it when the sharing changes: what it was given and held
cat > "$UM/mayhem-stub" <<'EOF'
#!/bin/sh
echo "$*" >> "$USB_T/mayhem.log"
ls "/proc/$$/fd" 2> /dev/null | tr '\n' ' ' >> "$USB_T/mayhem.fds"
EOF
chmod 755 "$UM/mayhem-stub"
# mkdisk <disk> <usb|mmc> <vendor> <model>; mkpart <disk> <partition> <block info>
mkdisk() {
	local d="$U/sys/devices/platform/ahb/mmc0/block/$1"
	[ "$2" = usb ] && d="$U/sys/devices/platform/ahb/1b000000.usb/usb1/1-1/1-1:1.0/host1/block/$1"
	mkdir -p "$d/device" "$U/sys/class/block" "$U/sys/block"
	printf '%-8s\n' "$3" > "$d/device/vendor"
	printf '%-16s\n' "$4" > "$d/device/model"
	: > "$d/device/delete"
	ln -sfn "$d" "$U/sys/class/block/$1"
	ln -sfn "$d" "$U/sys/block/$1"
	: > "$U/dev/$1"
}
mkpart() {
	local d
	d="$(readlink -f "$U/sys/block/$1")/$2"
	mkdir -p "$d"
	echo "${2#"$1"}" > "$d/partition"
	ln -sfn "$d" "$U/sys/class/block/$2"
	: > "$U/dev/$2"
	echo "/dev/$2: $3" > "$U/blk/$2"
}
# The microSD card (fstab's, by its label) with swap on it; a flash drive; an
# NTFS disk with the flash drive's label; a disk that isn't on USB; a drive
# that only mounts read-only, with a name ksmbd keeps; a disk without
# partitions.
[ -f /etc/config/fstab ] || : > /etc/config/fstab
uci set fstab.pirateradio=mount
uci set fstab.pirateradio.label=PIRATERADIO
uci set fstab.pirateradio.target=/mnt/sdcard
uci commit fstab
mkdisk sda usb Generic "STORAGE DEVICE"
mkpart sda sda1 'UUID="9279-E51D" LABEL="PIRATERADIO" VERSION="1.0" TYPE="exfat"'
mkpart sda sda2 'VERSION="1" TYPE="swap"'
mkdisk sdb usb Kingston "DataTraveler 3.0"
mkpart sdb sdb1 'UUID="1234-ABCD" LABEL="My Stick!" VERSION="FAT32" TYPE="vfat"'
mkdisk sdc usb WD Elements
mkpart sdc sdc1 'UUID="01D9F00DCAFE" LABEL="My Stick" TYPE="ntfs"'
mkdisk sdd mmc Generic Internal
mkpart sdd sdd1 'UUID="b6c2" TYPE="ext4"'
mkdisk sde usb SanDisk Cruzer
mkpart sde sde1 'UUID="AAAA-BBBB" LABEL="GLOBAL" TYPE="exfat"'
: > "$U/rofail.sde1"
mkdisk sdf usb Seagate Expansion
echo '/dev/sdf: UUID="77d1" TYPE="ext4"' > "$U/blk/sdf"
mkdir -p "$U/mnt/usb/stale" "$U/mnt/usb/kept"
: > "$U/mnt/usb/kept/file"
pu scan
check "usb: a flash drive is mounted under its label, for anyone to write" grep -q "^/dev/sdb1 $U/mnt/usb/My_Stick vfat rw,noatime,noexec,nosuid,nodev,umask=0000,utf8,shortname=mixed,flush," "$U/mounts"
check "usb: the microSD card (fstab's) is left to block-mount" sh -c "! grep -q '^/dev/sda1 ' '$U/mounts'"
check "usb: swap isn't mounted" sh -c "! grep -q '^/dev/sda2 ' '$U/mounts'"
check "usb: a disk not on USB is left alone" sh -c "! grep -q '^/dev/sdd1 ' '$U/mounts'"
check "usb: NTFS mounts with ntfs3; the same label gets a name of its own" grep -q "^/dev/sdc1 $U/mnt/usb/My_Stick_sdc1 ntfs3 rw,noatime,noexec,nosuid,nodev," "$U/mounts"
check "usb: a drive that won't mount for writing mounts read-only; a name ksmbd keeps is changed" grep -q "^/dev/sde1 $U/mnt/usb/GLOBAL_sde1 exfat ro,noexec,nosuid,nodev," "$U/mounts"
check "usb: a disk without partitions is mounted under its device's name" grep -q "^/dev/sdf $U/mnt/usb/sdf ext4 rw,noatime,noexec,nosuid,nodev " "$U/mounts"
check "usb: a partitioned disk itself isn't mounted" sh -c "! grep -q '^/dev/sdb ' '$U/mounts'"
check "usb: empty folders left behind are cleared, others kept" sh -c "[ ! -e '$U/mnt/usb/stale' ] && [ -f '$U/mnt/usb/kept/file' ]"
check "usb: drives lists the four" [ "$(pu drives | wc -l)" = 4 ]
n=$(wc -l < "$U/mounts")
pu scan
check "usb: scanning again mounts nothing twice" [ "$(wc -l < "$U/mounts")" = "$n" ]
pu status > "$U/status.json"
ujs() { jsonfilter -i "$U/status.json" -e "$1"; }
check "usb status: the drive, its model and space" [ "$(ujs '@.drives[0].name') $(ujs '@.drives[0].fs') $(ujs '@.drives[0].model') $(ujs '@.drives[0].size') $(ujs '@.drives[0].free')" = "My_Stick vfat Kingston DataTraveler 3.0 1024000 614400" ]
check "usb status: the read-only drive says so" [ "$(ujs '@.drives[@.name="GLOBAL_sde1"].readonly') $(ujs '@.drives[0].readonly')" = "true false" ]
check "usb status: not sharing yet, no password" [ "$(ujs '@.installed') $(ujs '@.sharing') $(ujs '@.password') $(ujs '@.user')" = "true false false pirate" ]

: > "$U/calls"
pu share
sleep 1
check "usb share: ksmbd and wsdd2 started" sh -c "grep -qx 'ksmbd-init start' '$U/calls' && grep -qx 'wsdd2-init start' '$U/calls'"
check "usb share: one guest share per drive" sh -c "[ \$(grep -c '^config share' '$U/run/config/ksmbd') = 4 ] && [ \$(grep -c \"guest_ok 'yes'\" '$U/run/config/ksmbd') = 4 ] && grep -q \"path '$U/mnt/usb/My_Stick'\" '$U/run/config/ksmbd'"
check "usb share: the read-only drive is shared read-only" sh -c "grep -A5 \"name 'GLOBAL_sde1'\" '$U/run/config/ksmbd' | grep -q \"read_only 'yes'\""
: > "$U/calls"
pu share
check "usb share: nothing restarts when nothing changed" [ ! -s "$U/calls" ]
check "usb status: sharing" [ "$(pu status | jsonfilter -e '@.sharing')" = true ]

DR="$U/mnt/usb/My_Stick"
mkdir -p "$DR/Photos/2026"
: > "$DR/b.txt"
printf 12345 > "$DR/A.txt"
ln -s /etc "$DR/etc-link"
ln -s Photos "$DR/pics"
pu list My_Stick "" > "$U/list.json"
check "usb list: folders, then files, by name; links out of the drive left out" [ "$(jsonfilter -i "$U/list.json" -e '@.entries[*].name' | tr '\n' ' ')" = "Photos pics A.txt b.txt " ]
check "usb list: a file's size" [ "$(jsonfilter -i "$U/list.json" -e '@.entries[@.name="A.txt"].size')" = 5 ]
check "usb list: a folder on the drive" [ "$(pu list My_Stick Photos | jsonfilter -e '@.path') $(pu list My_Stick Photos | jsonfilter -e '@.entries[0].name')" = "Photos 2026" ]
check "usb list: .. is refused" [ "$(pu list My_Stick 'Photos/../..' | jsonfilter -e '@.error')" = "no such folder" ]
check "usb list: a link out of the drive is refused" [ "$(pu list My_Stick etc-link | jsonfilter -e '@.error')" = "no such folder" ]
check "usb list: only drives mounted here" [ "$(pu list .. | jsonfilter -e '@.error'), $(pu list nothere | jsonfilter -e '@.error')" = "no such drive, no such drive" ]

# The block hotplug hook (hotplug-call sources it; here it runs under sh)
UH=/etc/hotplug.d/block/05-pirate-usb
uhp() { : > "$U/calls"; uenv PIRATE_USB_ACTIVE="$U/active" "$@" sh "$UH" > /dev/null 2>&1; cat "$U/calls"; }
mkdisk sdg usb Lexar JumpDrive
mkpart sdg sdg1 'UUID="C0DE-0001" LABEL="PHOTOS" TYPE="vfat"'
rm -f "$U/active"
check "usb hotplug: nothing while pirate-usb is stopped" [ -z "$(uhp ACTION=add DEVNAME=sdg1)" ]
: > "$U/active"
check "usb hotplug: a disk with partitions plugged in: nothing to mount" [ -z "$(uhp ACTION=add DEVNAME=sdg)" ]
o=$(uhp ACTION=add DEVNAME=sdg1)
check "usb hotplug: its partition is mounted and shared" sh -c "echo '$o' | grep -q '^mount -t vfat .* /dev/sdg1 $U/mnt/usb/PHOTOS$' && echo '$o' | grep -qx 'init reload' && grep -q \"name 'PHOTOS'\" '$U/run/config/ksmbd'"
check "usb hotplug: other block devices are ignored" [ -z "$(uhp ACTION=add DEVNAME=mtdblock3)" ]
# Pulled out: the kernel's devices are gone by the time the hook runs
rm -rf "$U/sys/class/block/sdg1" "$U/sys/class/block/sdg" "$U/dev/sdg1" "$U/dev/sdg"
o=$(uhp ACTION=remove DEVNAME=sdg1)
check "usb hotplug: pulled out, it is detached at once and no longer shared" sh -c "echo '$o' | grep -qx 'umount -l $U/mnt/usb/PHOTOS' && echo '$o' | grep -qx 'init reload' && [ ! -e '$U/mnt/usb/PHOTOS' ] && ! grep -q \"name 'PHOTOS'\" '$U/run/config/ksmbd'"
check "usb hotplug: its disk going away: nothing to unmount, the shares checked again" [ "$(uhp ACTION=remove DEVNAME=sdg)" = "init reload" ]
# block-mount's hook (10-mount) unmounts what is pulled out too: run first,
# and if it got there first all the same, the drive still stops being shared
first=
for f in /etc/hotplug.d/block/*; do
	case "${f##*/}" in 00-*) ;; *) first=${f##*/}; break ;; esac
done
check "usb hotplug: it runs before block-mount's hook" [ "$first" = 05-pirate-usb ]
mkdisk sdg usb Lexar JumpDrive
mkpart sdg sdg1 'UUID="C0DE-0001" LABEL="PHOTOS" TYPE="vfat"'
uhp ACTION=add DEVNAME=sdg1 > /dev/null
check "usb hotplug: plugged in again, shared again" sh -c "grep -q '^/dev/sdg1 $U/mnt/usb/PHOTOS ' '$U/mounts' && grep -q \"name 'PHOTOS'\" '$U/run/config/ksmbd'"
grep -v " $U/mnt/usb/PHOTOS " "$U/mounts" > "$U/mounts.new" && mv "$U/mounts.new" "$U/mounts"
rmdir "$U/mnt/usb/PHOTOS"
rm -rf "$U/sys/class/block/sdg1" "$U/sys/class/block/sdg" "$U/dev/sdg1" "$U/dev/sdg"
o=$(uhp ACTION=remove DEVNAME=sdg1)
check "usb hotplug: pulled out and unmounted by something else first, it is no longer shared" sh -c "echo '$o' | grep -qx 'init reload' && ! echo '$o' | grep -q umount && ! grep -q \"name 'PHOTOS'\" '$U/run/config/ksmbd'"

: > "$U/busy"
pu eject My_Stick > "$U/eject.json"
check "usb eject: a drive in use stays mounted and shared" sh -c "jsonfilter -i '$U/eject.json' -e '@.error' | grep -q 'in use' && grep -q '^/dev/sdb1 ' '$U/mounts' && grep -q \"name 'My_Stick'\" '$U/run/config/ksmbd' && ! grep -qx sdb '$U/run/ejected'"
rm -f "$U/busy"
: > "$U/calls"
pu eject My_Stick > "$U/eject.json"
check "usb eject: unmounted, unshared and powered down" sh -c "[ \"\$(jsonfilter -i '$U/eject.json' -e '@.ok')\" = true ] && ! grep -q '^/dev/sdb1 ' '$U/mounts' && ! grep -q \"name 'My_Stick'\" '$U/run/config/ksmbd' && [ \"\$(cat '$U/sys/block/sdb/device/delete')\" = 1 ] && grep -qx 'init reload' '$U/calls'"
pu scan
check "usb eject: an ejected drive isn't mounted again until plugged in again" sh -c "! grep -q '^/dev/sdb1 ' '$U/mounts'"
pu add sdb1
check "usb eject: plugged in again, it is mounted again" sh -c "grep -q '^/dev/sdb1 $U/mnt/usb/My_Stick ' '$U/mounts' && ! grep -qx sdb '$U/run/ejected'"
pu share
o=$(pu remove sdc1; echo "rc=$?")
check "usb: remove unmounts a drive that was pulled out" sh -c "! grep -q '^/dev/sdc1 ' '$U/mounts' && [ ! -e '$U/mnt/usb/My_Stick_sdc1' ] && echo '$o' | grep -qx rc=0"
check "usb: remove of a drive not mounted here does nothing" sh -c "! env PATH='$UM:$PATH' PIRATE_USB_ROOT='$U/mnt/usb' PIRATE_MOUNTS='$U/mounts' pirate-usb remove sda1"

: > "$U/calls"
check "usb password: too short is refused" [ "$(printf abc | pu set_password | jsonfilter -e '@.error')" = "use at least 5 characters" ]
printf 'S3cret pass' | pu set_password > "$U/pw.json"
check "usb password: set through ksmbd.adduser's stdin, never its command line" sh -c "[ \"\$(cat '$U/pw-got')\" = 'S3cret pass' ] && ! grep -q S3cret '$U/calls'"
check "usb password: the shares want it now" sh -c "[ \"\$(jsonfilter -i '$U/pw.json' -e '@.password')\" = true ] && ! grep -q \"guest_ok 'yes'\" '$U/run/config/ksmbd' && grep -q \"users 'pirate'\" '$U/run/config/ksmbd'"
check "usb password: ksmbd restarted to take it" grep -qx 'ksmbd-init restart' "$U/calls"
: > "$U/calls"
printf 'N3w secret' | pu set_password > /dev/null
check "usb password: a new one restarts ksmbd too" grep -qx 'ksmbd-init restart' "$U/calls"
printf '' | pu set_password > "$U/pw.json"
check "usb password: removed, guests get in again" sh -c "[ \"\$(jsonfilter -i '$U/pw.json' -e '@.password')\" = false ] && grep -q 'adduser .*-d pirate' '$U/calls' && grep -q \"guest_ok 'yes'\" '$U/run/config/ksmbd'"

: > "$U/calls"
pu set 0 > "$U/set.json"
check "usb set: sharing off stops ksmbd and wsdd2" sh -c "[ \"\$(jsonfilter -i '$U/set.json' -e '@.enabled')\" = false ] && grep -qx 'ksmbd-init stop' '$U/calls' && grep -qx 'wsdd2-init stop' '$U/calls' && [ ! -e '$U/run/config/ksmbd' ]"
check "usb set: the drives stay mounted for the web UI" [ "$(pu drives | wc -l)" = 4 ]
check "usb set: rejects anything but on and off" [ "$(pu set maybe | jsonfilter -e '@.error')" = "enabled: true or false" ]
: > "$U/calls"
pu set 1 > /dev/null
check "usb set: sharing on starts ksmbd again" grep -qx 'ksmbd-init start' "$U/calls"

# The microSD card (block-mount's, at a mount point of its own): shared only
# when asked to, from a bind mount at $ROOT/microSD; never ejected
mkdir -p "$U/sdcard"
echo "/dev/sda1 $U/sdcard exfat rw,noatime 0 0" >> "$U/mounts"
pu scan
pu status > "$U/status.json"
check "usb card: not shared unless asked to" sh -c "! grep -q '^/dev/sda1 $U/mnt/usb/' '$U/mounts' && [ ! -e '$U/mnt/usb/microSD' ]"
check "usb card: the status says it is in, not shared" [ "$(ujs '@.card') $(ujs '@.card_in')" = "false true" ]
# Nothing on the card or a drive may run. block-mount mounted it without
# noexec, nosuid and nodev (as at the first boot after an upgrade, which adds
# them to fstab only after block-mount has mounted the card): noexec asks for
# them alone, once (busybox's remount keeps the other options: checked on the
# router); the drives have them already
: > "$U/calls"
pu noexec
check "usb noexec: the card, mounted without them, is mounted again with noexec, nosuid and nodev; the drives are left alone" [ "$(cat "$U/calls")" = "mount -o remount,noexec,nosuid,nodev $U/sdcard" ]
check "usb noexec: and says so" grep -q "$U/sdcard: mounted again with noexec, nosuid and nodev" "$U/log"
: > "$U/calls"
pu noexec
check "usb noexec: once: run again, it mounts nothing" [ ! -s "$U/calls" ]
# A drive with one of them missing (mounted by something else) gets them too
mkdir -p "$U/mnt/usb/Other"
echo "/dev/sdz1 $U/mnt/usb/Other ext4 rw,noexec,nodev 0 0" >> "$U/mounts"
: > "$U/calls"
pu noexec
check "usb noexec: a drive with one of them missing gets them" [ "$(cat "$U/calls")" = "mount -o remount,noexec,nosuid,nodev $U/mnt/usb/Other" ]
grep -v " $U/mnt/usb/Other " "$U/mounts" > "$U/mounts.new" && mv "$U/mounts.new" "$U/mounts"
rmdir "$U/mnt/usb/Other"
: > "$U/calls"
pu set '' 1 > "$U/status.json"
check "usb card: asked to, it is shared as microSD" sh -c "grep -qx 'mount -o bind $U/sdcard $U/mnt/usb/microSD' '$U/calls' && grep -q '^/dev/sda1 $U/mnt/usb/microSD exfat ' '$U/mounts' && grep -q \"name 'microSD'\" '$U/run/config/ksmbd'"
rm -f "$U/mayhem.log" "$U/mayhem.fds"
# shellcheck disable=SC3023
( exec 1000> "$U/fd1000"; exec 9> "$U/fd9"; pu set '' 1 > /dev/null )
sleep 1
check "usb card: changing the sharing asks Mayhem Mobile to look again (its copy is served only while nobody can write the card)" [ "$(cat "$U/mayhem.log" 2> /dev/null | head -n 1)" = verify ]
check "usb card: and that is run without procd's lock (fd 1000) or the script's (fd 9)" [ -s "$U/mayhem.fds" -a -z "$(grep -w -e 1000 -e 9 "$U/mayhem.fds")" ]
check "usb card: card_open: the card shared, and a password or not" [ "$(pu card_open)" = "$([ "$(ujs '@.password')" = true ] && echo 0 || echo 1)" ]
check "usb card: its share hides Mayhem Mobile's folder from browsing (not a protection: the app is checked against a list on the flash)" sh -c "grep -A12 \"name 'microSD'\" '$U/run/config/ksmbd' | grep -q \"veto_files '/mayhem-mobile/'\""
check "usb card: and only its share does" [ "$(grep -c veto_files "$U/run/config/ksmbd")" = 1 ]
check "usb card: the status marks it, and sharing stays on" [ "$(ujs '@.card') $(ujs '@.enabled') $(ujs '@.drives[@.name="microSD"].card') $(ujs '@.drives[@.name="microSD"].model') $(ujs '@.drives[@.name="My_Stick"].card')" = "true true true microSD card false" ]
check "usb card: it can't be ejected" [ "$(pu eject microSD | jsonfilter -e '@.error')" = "the microSD card can't be ejected here: turn off sharing it instead" ]
check "usb card: still shared after that, its reader left on" sh -c "grep -q '^/dev/sda1 $U/mnt/usb/microSD ' '$U/mounts' && [ ! -s '$U/sys/block/sda/device/delete' ]"
pu scan
check "usb card: scanning again shares it once" [ "$(grep -c "^/dev/sda1 $U/mnt/usb/" "$U/mounts")" = 1 ]
check "usb card: set rejects anything but on and off for it" [ "$(pu set '' maybe | jsonfilter -e '@.error')" = "card: true or false" ]
# Taken out: the drives' hook (05) runs before block-mount's, which has yet
# to unmount it from its own mount point
rm -f "$U/sys/class/block/sda1" "$U/dev/sda1"
o=$(uhp ACTION=remove DEVNAME=sda1)
check "usb card: taken out, it is unshared at once" sh -c "echo '$o' | grep -qx 'umount -l $U/mnt/usb/microSD' && echo '$o' | grep -qx 'init reload' && [ ! -e '$U/mnt/usb/microSD' ] && [ ! -e '$U/run/card' ] && ! grep -q \"name 'microSD'\" '$U/run/config/ksmbd'"
grep -v "^/dev/sda1 " "$U/mounts" > "$U/mounts.new" && mv "$U/mounts.new" "$U/mounts"
# Put back in: the drives' hook first (not one of its drives), then
# block-mount mounts it, then the card's hook (20) shares it again
mkpart sda sda1 'UUID="9279-E51D" LABEL="PIRATERADIO" VERSION="1.0" TYPE="exfat"'
check "usb card: put back in, the drives' hook leaves it to block-mount" [ -z "$(uhp ACTION=add DEVNAME=sda1)" ]
echo "/dev/sda1 $U/sdcard exfat rw,noatime 0 0" >> "$U/mounts"
uhc() { : > "$U/calls"; uenv PIRATE_USB_ACTIVE="$U/active" "$@" sh /etc/hotplug.d/block/20-pirate-usb-card > /dev/null 2>&1; cat "$U/calls"; }
o=$(uhc ACTION=add DEVNAME=sda1)
check "usb card: mounted again by block-mount, it is shared again" sh -c "echo '$o' | grep -qx 'init reload' && grep -q '^/dev/sda1 $U/mnt/usb/microSD ' '$U/mounts' && grep -q \"name 'microSD'\" '$U/run/config/ksmbd'"
check "usb card: its hook gave it noexec, nosuid and nodev first, so its share has them too" sh -c "echo '$o' | head -n 1 | grep -qx 'mount -o remount,noexec,nosuid,nodev $U/sdcard' && grep -q '^/dev/sda1 $U/mnt/usb/microSD exfat rw,noatime,noexec,nosuid,nodev ' '$U/mounts'"
check "usb card: its hook ignores drives, a card shared already, and removals" [ -z "$(uhc ACTION=add DEVNAME=sdb1)$(uhc ACTION=add DEVNAME=sda1)$(uhc ACTION=remove DEVNAME=sda1)" ]
: > "$U/calls"
pu set '' 0 > "$U/status.json"
check "usb card: turned off, it is unshared" sh -c "! grep -q '^/dev/sda1 $U/mnt/usb/' '$U/mounts' && [ ! -e '$U/mnt/usb/microSD' ] && [ ! -e '$U/run/card' ] && ! grep -q \"name 'microSD'\" '$U/run/config/ksmbd' && grep -q '^/dev/sda1 $U/sdcard ' '$U/mounts'"
check "usb card: turned off, the status says so" [ "$(ujs '@.card') $(ujs '@.card_in') $(ujs '@.drives[@.name="microSD"].name')" = "false true " ]
check "usb card: turned off, putting it in shares nothing" [ -z "$(uhc ACTION=add DEVNAME=sda1)" ]
# At boot: block-mount mounts the card (without the flags, before the first
# boot after an upgrade has put them in fstab) before pirate-usb has started
awk -v d="$U/sdcard" '$2 == d { $4 = "rw,noatime" } { print }' "$U/mounts" > "$U/mounts.new" && mv "$U/mounts.new" "$U/mounts"
o=$(uhc ACTION=add DEVNAME=sda1 PIRATE_USB_ACTIVE="$U/not-started")
check "usb card: before pirate-usb has started, its hook still gives it noexec, nosuid and nodev" [ "$o" = "mount -o remount,noexec,nosuid,nodev $U/sdcard" ]

check "usb rpcd: its methods" sh -c '/usr/libexec/rpcd/pirate.usb list | jsonfilter -e "@.set_password.password" | grep -qx str'
check "usb rpcd: list" [ "$(echo '{"name":"My_Stick","path":"Photos"}' | uenv /usr/libexec/rpcd/pirate.usb call list | jsonfilter -e '@.entries[0].name')" = 2026 ]
check "usb rpcd: the password goes through on stdin" [ "$(echo '{"password":"abc"}' | uenv /usr/libexec/rpcd/pirate.usb call set_password | jsonfilter -e '@.error')" = "use at least 5 characters" ]
echo '{"card":true}' | uenv /usr/libexec/rpcd/pirate.usb call set > "$U/set.json"
check "usb rpcd: set the card alone" sh -c "[ \"\$(jsonfilter -i '$U/set.json' -e '@.card') \$(jsonfilter -i '$U/set.json' -e '@.enabled')\" = 'true true' ] && grep -q '^/dev/sda1 $U/mnt/usb/microSD ' '$U/mounts'"

pu unmount_all
# (My_Stick's folder keeps the files put in it above: here it was never
# really a mount point)
check "usb: unmount_all unmounts every drive" sh -c "[ -z \"\$(env PIRATE_USB_ROOT='$U/mnt/usb' PIRATE_MOUNTS='$U/mounts' pirate-usb drives)\" ] && [ ! -e '$U/mnt/usb/sdf' ] && [ ! -e '$U/mnt/usb/GLOBAL_sde1' ]"
check "usb: unmount_all lets the card go too, from its share only" sh -c "[ ! -e '$U/mnt/usb/microSD' ] && [ ! -e '$U/run/card' ] && grep -q '^/dev/sda1 $U/sdcard ' '$U/mounts'"
check "usb: first boot, without ksmbd installed" sh /etc/uci-defaults/96-pirate-usb

echo "# Flipper Zero (pirate-flipper; tests/fakeflipper plays the Flipper)"
FZ="$T/flipper"
mkdir -p "$FZ"
check "flipper: ACL is valid JSON" sh -c 'jsonfilter -i /usr/share/rpcd/acl.d/pirate-flipper.json -e "@" > /dev/null'
# The tests call it through ubusd, with the real ubus CLI: the one on PATH
# here is the mock for pirate-radio's tests
FZ_UBUS=$(PATH=/usr/sbin:/usr/bin:/sbin:/bin command -v ubus)
check "flipper: ubusd and the ubus CLI are there" sh -c "command -v ubusd > /dev/null && [ -x '$FZ_UBUS' ]"
# A Flipper's CLI takes /dev/ttyACM0, as a GPS would: gpsd keeps off it
mkusb 1-4 0483 5740 "" "Flipper Zero"
mkdir -p "$T/sys/bus/usb/devices/1-4/1-4:1.0"
rm -f "$T/sys/class/tty/ttyACM0/device"
ln -s "$T/sys/bus/usb/devices/1-4/1-4:1.0" "$T/sys/class/tty/ttyACM0/device"
check "gps pnp: a Flipper Zero's CLI is not a GPS" [ "$(gsync)" = stop ]
ubusd -s "$FZ/ubus.sock" > "$FZ/ubusd.log" 2>&1 &
FZ_UBUSD=$!
fakeflipper -l "$FZ/tty" > "$FZ/fake.log" 2>&1 &
FZ_FAKE=$!
i=0
while [ ! -e "$FZ/tty" ] && [ $i -lt 20 ]; do sleep 1; i=$((i + 1)); done
pirate-flipper -d "$FZ/tty" -u "$FZ/ubus.sock" > "$FZ/daemon.log" 2>&1 &
FZ_DAEMON=$!
fz() { "$FZ_UBUS" -s "$FZ/ubus.sock" -t 30 call pirate.flipper "$@" 2> /dev/null; }
fzs() { fz status | jsonfilter -e "$1"; }
fze() { fz "$@" | jsonfilter -e '@.error'; }
# Wait (up to 30 s) for the state to be $1
fz_state() {
	i=0
	while [ $i -lt 30 ]; do
		[ "$(fzs '@.state')" = "$1" ] && return 0
		sleep 1
		i=$((i + 1))
	done
	return 1
}
# Read a file into memory: busy, then ready (or an error)
fz_read() {
	i=0
	while [ $i -lt 30 ]; do
		r=$(fz read "{\"path\":\"$1\"}")
		[ "$(echo "$r" | jsonfilter -e '@.busy')" = true ] || break
		sleep 1
		i=$((i + 1))
	done
	echo "$r"
}
# Base64 for 3 * $1 bytes of "A"
fz_b64() {
	s=
	i=0
	while [ $i -lt "$1" ]; do s="${s}QUFB"; i=$((i + 1)); done
	echo "$s"
}
# fz_ok <method> [json]: the call answers {"ok": true}
fz_ok() { [ "$(fz "$@" | jsonfilter -e '@.ok')" = true ]; }
check "flipper: connects and starts an RPC session" fz_state ready
check "flipper: start_rpc_session typed at its CLI" grep -q '^cli start_rpc_session$' "$FZ/fake.log"
check "flipper: status: name, model, firmware" [ "$(fzs '@.name') / $(fzs '@.model') / $(fzs '@.firmware') / $(fzs '@.branch')" = "Pirate / Flipper Zero / 1.3.4 / release" ]
check "flipper: status: battery" [ "$(fzs '@.battery') $(fzs '@.charging')" = "87 charging" ]
check "flipper: status: SD card, protobuf version" [ "$(fzs '@.sd') $(fzs '@.sd_total') $(fzs '@.sd_free') $(fzs '@.protobuf')" = "true 31914983424 30000000000 0.25" ]
fz info > "$FZ/info.json"
check "flipper: info: all of it, dots made underscores" [ "$(jsonfilter -i "$FZ/info.json" -e '@.info.firmware_commit') $(jsonfilter -i "$FZ/info.json" -e '@.info.radio_alive') $(jsonfilter -i "$FZ/info.json" -e '@.power.battery_voltage')" = "a1b2c3d4 true 4.05" ]
check "flipper: list /: its storages" [ "$(fz list '{"path":"/"}' | jsonfilter -e '@.files[*].name' | tr '\n' ' ')" = "int ext " ]
fz list '{"path":"/ext"}' > "$FZ/list.json"
fl() { jsonfilter -i "$FZ/list.json" -e "$1"; }
check "flipper: list /ext" [ "$(fl '@.files[*].name' | tr '\n' ' ')" = "subghz infrared notes.txt many " ]
check "flipper: list: folders, sizes" [ "$(fl '@.files[0].dir') $(fl '@.files[2].dir') $(fl '@.files[2].size') $(fl '@.path')" = "true false 14 /ext" ]
check "flipper: list: a folder over two messages" [ "$(fz list '{"path":"/ext/many"}' | jsonfilter -e '@.files[*].name' | wc -l)" = 10 ]
check "flipper: list: no such folder" [ "$(fze list '{"path":"/ext/nope"}')" = "no such file or folder" ]
check "flipper: paths: whole ones only" [ "$(fze list '{"path":"ext"}')" = "path: give a full path, such as /ext/subghz" ]
check "flipper: paths: no .." [ "$(fze list '{"path":"/ext/../int"}')" = "path: no . or .. parts" ]
check "flipper: paths: no / at the end" [ "$(fze delete '{"path":"/ext/many/"}')" = "path: no / at the end" ]
check "flipper: mkdir" fz_ok mkdir '{"path":"/ext/new"}'
check "flipper: mkdir: there already" [ "$(fze mkdir '{"path":"/ext/new"}')" = "already exists" ]
check "flipper: mkdir, delete, rename: never a whole storage" [ "$(fze mkdir '{"path":"/ext"}')" = "path: not a whole storage, such as /ext" ]
p1=$(fz_b64 200)
p2=$(fz_b64 300)
check "flipper: write: the first piece" [ "$(fz write "{\"path\":\"/ext/new/a.txt\",\"offset\":0,\"data\":\"$p1\",\"more\":true}" | jsonfilter -e '@.received')" = 600 ]
check "flipper: write: a piece out of place" [ "$(fze write "{\"path\":\"/ext/new/a.txt\",\"offset\":10,\"data\":\"$p2\"}")" = "offset: the next piece goes at 600" ]
check "flipper: write: one file at a time" [ "$(fze write '{"path":"/ext/new/b.txt","offset":0,"data":"QUFB"}')" = "a file is being sent to the Flipper already: wait for it to finish" ]
check "flipper: write: the last piece" [ "$(fz write "{\"path\":\"/ext/new/a.txt\",\"offset\":600,\"data\":\"$p2\",\"more\":false}" | jsonfilter -e '@.size')" = 1500 ]
check "flipper: write: 1500 bytes, 512 a message" grep -q '^write /ext/new/a.txt 1500 3$' "$FZ/fake.log"
check "flipper: write: an empty file" [ "$(fz write '{"path":"/ext/new/empty","offset":0,"data":""}' | jsonfilter -e '@.size')" = 0 ]
check "flipper: write: an empty file, one message" grep -q '^write /ext/new/empty 0 1$' "$FZ/fake.log"
check "flipper: write: not base64" [ "$(fze write '{"path":"/ext/new/c","offset":0,"data":"*"}')" = "data: not base64" ]
r=$(fz_read /ext/new/a.txt)
check "flipper: read: into memory" [ "$(echo "$r" | jsonfilter -e '@.ready') $(echo "$r" | jsonfilter -e '@.size')" = "true 1500" ]
r=$(fz read '{"path":"/ext/new/a.txt","offset":1200}')
check "flipper: read: from an offset" [ "$(echo "$r" | jsonfilter -e '@.data') $(echo "$r" | jsonfilter -e '@.more')" = "$(fz_b64 100) false" ]
check "flipper: read: done once the end is read" [ "$(fze read '{"path":"/ext/new/a.txt","offset":0}')" = "read the file first (without an offset)" ]
fz_read /ext/new/a.txt > /dev/null
check "flipper: read: the whole file" [ "$(fz read '{"path":"/ext/new/a.txt","offset":0}' | jsonfilter -e '@.data')" = "$(fz_b64 500)" ]
check "flipper: read: no such file" [ "$(fz_read /ext/new/nope | jsonfilter -e '@.error')" = "no such file or folder" ]
check "flipper: rename" fz_ok rename '{"path":"/ext/new/a.txt","to":"/ext/new/b.txt"}'
check "flipper: renamed" [ "$(fz list '{"path":"/ext/new"}' | jsonfilter -e '@.files[*].name' | tr '\n' ' ')" = "b.txt empty " ]
check "flipper: delete: a folder with files in it" [ "$(fze delete '{"path":"/ext/new"}')" = "the folder isn't empty" ]
check "flipper: delete: and all in it" fz_ok delete '{"path":"/ext/new","recursive":true}'
check "flipper: delete: gone" [ "$(fze list '{"path":"/ext/new"}')" = "no such file or folder" ]
# Pieces like the page's: more than the daemon holds unsent at once (8 KiB),
# which a port that takes it all at once mustn't leave stuck
fz_b64x() { s=QUFB; i=1; while [ $i -lt "$1" ]; do s="$s$s"; i=$((i * 2)); done; echo "$s"; }
p1=$(fz_b64x 8192)
p2=$(fz_b64x 4096)
check "flipper: write: a 24 KiB piece" [ "$(fz write "{\"path\":\"/ext/big.bin\",\"offset\":0,\"data\":\"$p1\",\"more\":true}" | jsonfilter -e '@.received')" = 24576 ]
check "flipper: write: and 12 KiB more" [ "$(fz write "{\"path\":\"/ext/big.bin\",\"offset\":24576,\"data\":\"$p2\",\"more\":false}" | jsonfilter -e '@.size')" = 36864 ]
check "flipper: write: 36 KiB, 72 messages" grep -q '^write /ext/big.bin 36864 72$' "$FZ/fake.log"
r=$(fz_read /ext/big.bin)
check "flipper: read: 36 KiB" [ "$(echo "$r" | jsonfilter -e '@.size')" = 36864 ]
check "flipper: read: 36 KiB, as written" [ "$(fz read '{"path":"/ext/big.bin","offset":0}' | jsonfilter -e '@.data')" = "$p1$p2" ]
fz delete '{"path":"/ext/big.bin"}' > /dev/null
check "flipper: storage" [ "$(fz storage '{"path":"/int"}' | jsonfilter -e '@.total') $(fz storage '{"path":"/int"}' | jsonfilter -e '@.free')" = "262144 131072" ]
r=$(fz screen '{"seq":0}')
s1=$(echo "$r" | jsonfilter -e '@.seq')
f1=$(echo "$r" | jsonfilter -e '@.frame')
check "flipper: screen: streamed, a frame" [ "$s1" -ge 1 ] 2> /dev/null
check "flipper: screen: 1024 bytes, base64" [ "${#f1}" = 1368 ]
check "flipper: screen: the stream asked for" grep -q '^stream on$' "$FZ/fake.log"
check "flipper: screen: its orientation" [ "$(echo "$r" | jsonfilter -e '@.orientation')" = horizontal ]
check "flipper: input: a click" fz_ok input '{"key":"ok","type":"click"}'
check "flipper: input: press, short, release" [ "$(grep '^input ' "$FZ/fake.log" | tr '\n' ' ')" = "input ok press input ok short input ok release " ]
r=$(fz screen "{\"seq\":$s1}")
s2=$(echo "$r" | jsonfilter -e '@.seq')
f2=$(echo "$r" | jsonfilter -e '@.frame')
check "flipper: screen: a new frame, for the click" [ "$s2" -gt "$s1" ] 2> /dev/null
check "flipper: screen: the click shows" [ -n "$f2" -a "$f2" != "$f1" ]
r=$(fz screen "{\"seq\":$s2}")
check "flipper: screen: nothing new: no frame, after a wait" [ "$(echo "$r" | jsonfilter -e '@.seq')/$(echo "$r" | jsonfilter -e '@.frame')" = "$s2/" ]
fz input '{"key":"back","type":"hold"}' > /dev/null
fz input '{"key":"up","type":"press+repeat+release"}' > /dev/null
check "flipper: input: hold, and events one by one" [ "$(grep '^input ' "$FZ/fake.log" | tail -n 6 | tr '\n' ' ')" = "input back press input back long input back release input up press input up repeat input up release " ]
check "flipper: input: a bad key" [ "$(fze input '{"key":"middle"}')" = "key: up, down, left, right, ok or back" ]
check "flipper: input: a bad type" [ "$(fze input '{"key":"ok","type":"tap"}')" = "type: press, release, short, long or repeat (or click, hold)" ]
check "flipper: alert" fz_ok alert
check "flipper: alert: asked for" grep -q '^alert$' "$FZ/fake.log"
check "flipper: time" fz_ok time '{"year":2026,"month":11,"day":4,"hour":7,"minute":30,"second":5,"weekday":3}'
check "flipper: time: set" grep -q '^time 2026-11-04 07:30:05 3$' "$FZ/fake.log"
check "flipper: time: out of range" [ "$(fze time '{"year":2026,"month":13,"day":4,"hour":7,"minute":30,"second":5,"weekday":3}')" = "month: 1 to 12" ]
check "flipper: time: the router's clock, by default" fz_ok time
check "flipper: time: set twice" [ "$(grep -c '^time ' "$FZ/fake.log")" = 2 ]
# The screen stream stops 10 s after the screen was last asked for
sleep 13
check "flipper: screen: the stream stops when no one looks" grep -q '^stream off$' "$FZ/fake.log"
check "flipper: reboot: a bad mode" [ "$(fze reboot '{"mode":"bios"}')" = "mode: os, dfu or update" ]
check "flipper: reboot" fz_ok reboot
check "flipper: reboot: asked for" grep -q '^reboot os$' "$FZ/fake.log"
check "flipper: unplugged (restarting): absent" fz_state absent
check "flipper: unplugged: nothing to list" [ "$(fze list '{"path":"/ext"}')" = "no Flipper is plugged in" ]
check "flipper: the daemon is still running" kill -0 "$FZ_DAEMON"
if [ "$FAIL" != 0 ]; then
	tail -n 30 "$FZ/daemon.log" | sed 's/^/  pirate-flipper: /'
	tail -n 30 "$FZ/fake.log" | sed 's/^/  fakeflipper: /'
	tail -n 10 "$FZ/ubusd.log" | sed 's/^/  ubusd: /'
	"$FZ_UBUS" -s "$FZ/ubus.sock" list 2>&1 | head -n 5 | sed 's/^/  ubus list: /'
fi
kill "$FZ_DAEMON" "$FZ_FAKE" "$FZ_UBUSD" 2> /dev/null

echo "# PortaPack (pirate-portapack; tests/fakeportapack plays the Mayhem shell)"
PP="$T/portapack"
mkdir -p "$PP"
check "portapack: ACL is valid JSON" sh -c 'jsonfilter -i /usr/share/rpcd/acl.d/pirate-portapack.json -e "@" > /dev/null'
# Each call the page makes, let through by rpcd's ACL (one it leaves out is refused)
check "portapack: the ACL lets through every call the page makes" sh -c '
	a=$(jsonfilter -i /usr/share/rpcd/acl.d/pirate-portapack.json -e "@[\"pirate-portapack\"].read.ubus[\"pirate.portapack\"][*]" -e "@[\"pirate-portapack\"].write.ubus[\"pirate.portapack\"][*]")
	for m in $(grep -o "call(\"pirate.portapack\", \"[a-z_]*\"" /www/app.js | sed "s/.*\"\([a-z_]*\)\"\$/\1/" | sort -u); do
		echo "$a" | grep -qx "$m" || { echo "not in the ACL: $m"; exit 1; }
	done'
# A PortaPack in device (Mayhem) mode takes /dev/ttyACM0, as a GPS would: gpsd keeps off it
mkusb 1-6 1d50 6018 "" "PortaPack"
mkdir -p "$T/sys/bus/usb/devices/1-6/1-6:1.0"
rm -f "$T/sys/class/tty/ttyACM0/device"
ln -s "$T/sys/bus/usb/devices/1-6/1-6:1.0" "$T/sys/class/tty/ttyACM0/device"
check "gps pnp: a PortaPack console is not a GPS" [ "$(gsync)" = stop ]
ubusd -s "$PP/ubus.sock" > "$PP/ubusd.log" 2>&1 &
PP_UBUSD=$!
fakeportapack -l "$PP/tty" > "$PP/fake.log" 2>&1 &
PP_FAKE=$!
i=0
while [ ! -e "$PP/tty" ] && [ $i -lt 20 ]; do sleep 1; i=$((i + 1)); done
pirate-portapack -d "$PP/tty" -u "$PP/ubus.sock" > "$PP/daemon.log" 2>&1 &
PP_DAEMON=$!
pp() { "$FZ_UBUS" -s "$PP/ubus.sock" -t 30 call pirate.portapack "$@" 2> /dev/null; }
pps() { pp status | jsonfilter -e "$1"; }
ppe() { pp "$@" | jsonfilter -e '@.error'; }
pp_ok() { [ "$(pp "$@" | jsonfilter -e '@.ok')" = true ]; }
# Wait (up to 30 s) for the state to be $1
pp_state() {
	i=0
	while [ $i -lt 30 ]; do
		[ "$(pps '@.state')" = "$1" ] && return 0
		sleep 1
		i=$((i + 1))
	done
	return 1
}
# Read a file into memory: busy, then ready (or an error)
pp_read() {
	i=0
	while [ $i -lt 30 ]; do
		r=$(pp read "{\"path\":\"$1\"}")
		[ "$(echo "$r" | jsonfilter -e '@.busy')" = true ] || break
		sleep 1
		i=$((i + 1))
	done
	echo "$r"
}
check "portapack: connects and finds the shell" pp_state ready
check "portapack: status: model, firmware, board" [ "$(pps '@.model') / $(pps '@.firmware') / $(pps '@.board')" = "HackRF One / v2.4.0 / HackRF R9" ]
check "portapack: status: device type and screen size" [ "$(pps '@.devtype') $(pps '@.screen_w')x$(pps '@.screen_h')" = "PORTAPACK 60x80" ]
check "portapack: status: the shell was asked about itself" sh -c 'grep -qx info "$0" && grep -qx getres "$0" && grep -qx getdevtype "$0"' "$PP/fake.log"
pp info > "$PP/info.json"
check "portapack: info: Mayhem's own labels, spaces made underscores" [ "$(jsonfilter -i "$PP/info.json" -e '@.info.Mayhem_Version') $(jsonfilter -i "$PP/info.json" -e '@.info.Device')" = "v2.4.0 HackRF One" ]
check "portapack: list /: the SD card's folders and files" [ "$(pp list '{"path":"/"}' | jsonfilter -e '@.files[*].name' | sort | tr '\n' ' ')" = "APPS FIRMWARE SETTINGS notes.txt " ]
check "portapack: list /: folders flagged" [ "$(pp list '{"path":"/"}' | jsonfilter -e '@.files[@.name="APPS"].dir') $(pp list '{"path":"/"}' | jsonfilter -e '@.files[@.name="notes.txt"].dir')" = "true false" ]
check "portapack: list /APPS" [ "$(pp list '{"path":"/APPS"}' | jsonfilter -e '@.files[*].name' | tr '\n' ' ')" = "analogtv.ppma " ]
check "portapack: paths: whole ones only" [ "$(ppe list '{"path":"APPS"}')" = "path: a full path on the SD card, such as /FIRMWARE" ]
check "portapack: paths: no .." [ "$(ppe read '{"path":"/APPS/../x"}')" = "path: no . or .. parts" ]
check "portapack: mkdir" pp_ok mkdir '{"path":"/SUBGHZ"}'
check "portapack: mkdir: made, and listed" [ "$(pp list '{"path":"/"}' | jsonfilter -e '@.files[@.name="SUBGHZ"].dir')" = true ]
check "portapack: mkdir: there already" [ "$(ppe mkdir '{"path":"/SUBGHZ"}')" = "directory already exists." ]
check "portapack: mkdir: asked for" grep -qx "mkdir /SUBGHZ" "$PP/fake.log"
# Upload a file (base64 of "hello"), read it back
check "portapack: write: a file" [ "$(pp write '{"path":"/FIRMWARE/t.txt","offset":0,"data":"aGVsbG8=","more":false}' | jsonfilter -e '@.size')" = 5 ]
check "portapack: write: 5 bytes, as sent to the shell" grep -qx "write /FIRMWARE/t.txt 5" "$PP/fake.log"
r=$(pp_read /FIRMWARE/t.txt)
check "portapack: read: into memory" [ "$(echo "$r" | jsonfilter -e '@.ready') $(echo "$r" | jsonfilter -e '@.size')" = "true 5" ]
check "portapack: read: its bytes, base64" [ "$(pp read '{"path":"/FIRMWARE/t.txt","offset":0}' | jsonfilter -e '@.data')" = "aGVsbG8=" ]
check "portapack: read: no such file" [ "$(pp_read /FIRMWARE/nope.txt | jsonfilter -e '@.error')" = "Error: no such file" ]
# Delete
check "portapack: delete" pp_ok delete '{"path":"/FIRMWARE/t.txt"}'
check "portapack: delete: asked for" grep -qx "delete /FIRMWARE/t.txt" "$PP/fake.log"
check "portapack: delete: gone" [ "$(pp_read /FIRMWARE/t.txt | jsonfilter -e '@.error')" = "Error: no such file" ]
# Buttons, touch, the keyboard
check "portapack: button: a key maps to a switch number" pp_ok button '{"key":"up"}'
check "portapack: button: up is switch 4" grep -qx "button 4" "$PP/fake.log"
pp button '{"key":"select"}' > /dev/null
check "portapack: button: select is switch 5" grep -qx "button 5" "$PP/fake.log"
check "portapack: button: a bad key" [ "$(ppe button '{"key":"middle"}')" = "key: up, down, left, right, select, dial_left or dial_right" ]
check "portapack: button: a raw switch number" pp_ok button '{"n":7}'
check "portapack: button: n out of range" [ "$(ppe button '{"n":9}')" = "button: n is 1..8" ]
check "portapack: touch" pp_ok touch '{"x":10,"y":20}'
check "portapack: touch: sent in screen pixels" grep -qx "touch 10 20" "$PP/fake.log"
pp keyboard '{"text":"Hi"}' > /dev/null
check "portapack: keyboard: 'Hi' sent as hex 4869" grep -qx "keyboard 4869" "$PP/fake.log"
check "portapack: keyboard: not ASCII" [ "$(ppe keyboard '{"text":"héllo"}')" = "text: plain ASCII only" ]
# The screen: a frame comes, scaled; it changes when a button moves the menu
r=$(pp screen '{"seq":0}')
s1=$(echo "$r" | jsonfilter -e '@.seq')
f1=$(echo "$r" | jsonfilter -e '@.frame')
check "portapack: screen: a frame, 60x80, scaled" [ "$(echo "$r" | jsonfilter -e '@.width')x$(echo "$r" | jsonfilter -e '@.height')" = "60x80" ]
check "portapack: screen: 4800 pixels, base64" [ "${#f1}" = 6400 ]
pp button '{"key":"down"}' > /dev/null
r=$(pp screen "{\"seq\":$s1}")
s2=$(echo "$r" | jsonfilter -e '@.seq')
f2=$(echo "$r" | jsonfilter -e '@.frame')
check "portapack: screen: a new frame after a button" [ "$s2" -gt "$s1" ] 2> /dev/null
check "portapack: screen: the menu moved" [ -n "$f2" -a "$f2" != "$f1" ]
r=$(pp screen "{\"seq\":$s2}")
check "portapack: screen: an unchanged screen gives no frame" [ "$(echo "$r" | jsonfilter -e '@.seq')/$(echo "$r" | jsonfilter -e '@.frame')" = "$s2/" ]
# reboot/flash are checked for their input; the actual switch (which ends the
# device) is tested last, with hackrf
check "portapack: reboot: a bad mode" [ "$(ppe reboot '{"mode":"bios"}')" = "mode: os or dfu" ]
check "portapack: flash: a bad path" [ "$(ppe flash '{"path":"notfull"}')" = "path: give a full path, such as /FIRMWARE" ]
# Switch to HackRF mode: the PortaPack leaves the console; the daemon goes absent
check "portapack: hackrf (switch to HackRF mode)" pp_ok hackrf
check "portapack: hackrf: the shell was told to" pp_state absent
check "portapack: hackrf: asked for" grep -qx hackrf "$PP/fake.log"
check "portapack: unplugged: nothing to list" [ "$(ppe list '{"path":"/"}')" = "no PortaPack in device mode is plugged in" ]
check "portapack: the daemon is still running" kill -0 "$PP_DAEMON"
if [ "$FAIL" != 0 ]; then
	tail -n 30 "$PP/daemon.log" | sed 's/^/  pirate-portapack: /'
	tail -n 30 "$PP/fake.log" | sed 's/^/  fakeportapack: /'
	tail -n 10 "$PP/ubusd.log" | sed 's/^/  ubusd: /'
fi
kill "$PP_DAEMON" "$PP_FAKE" "$PP_UBUSD" 2> /dev/null

echo "# MeshCore (pirate-meshcore; tests/fakemeshcore plays the radio)"
MC="$T/meshcore"
mkdir -p "$MC"
check "meshcore: ACL is valid JSON" sh -c 'jsonfilter -i /usr/share/rpcd/acl.d/pirate-meshcore.json -e "@" > /dev/null'
# Each call the page makes, let through by rpcd's ACL (one it leaves out is refused, on the router only)
check "meshcore: the ACL lets through every call the page makes" sh -c '
	a=$(jsonfilter -i /usr/share/rpcd/acl.d/pirate-meshcore.json -e "@[\"pirate-meshcore\"].read.ubus[\"pirate.meshcore\"][*]" -e "@[\"pirate-meshcore\"].write.ubus[\"pirate.meshcore\"][*]")
	for m in $(grep -o "call(\"pirate.meshcore\", \"[a-z_]*\"" /www/app.js | sed "s/.*\"\([a-z_]*\)\"\$/\1/" | sort -u); do
		echo "$a" | grep -qx "$m" || { echo "not in the ACL: $m"; exit 1; }
	done'
# An nRF52 radio on Adafruit's bootloader takes /dev/ttyACM0 too: gpsd keeps off it
mkusb 1-5 239a 8029 "" "NRF52 DK"
mkdir -p "$T/sys/bus/usb/devices/1-5/1-5:1.0"
rm -f "$T/sys/class/tty/ttyACM0/device"
ln -s "$T/sys/bus/usb/devices/1-5/1-5:1.0" "$T/sys/class/tty/ttyACM0/device"
check "gps pnp: a MeshCore radio is not a GPS" [ "$(gsync)" = stop ]
ubusd -s "$MC/ubus.sock" > "$MC/ubusd.log" 2>&1 &
MC_UBUSD=$!
mc() { "$FZ_UBUS" -s "$MC/ubus.sock" -t 30 call pirate.meshcore "$@" 2> /dev/null; }
mcs() { mc status | jsonfilter -e "$1"; }
mce() { mc "$@" | jsonfilter -e '@.error'; }
mc_ok() { [ "$(mc "$@" | jsonfilter -e '@.ok')" = true ]; }
# Wait (up to $3 s, default 30) for a jsonfilter expression on status to be $2
mc_wait() {
	i=0
	while [ $i -lt "${3:-30}" ]; do
		[ "$(mcs "$1")" = "$2" ] && return 0
		sleep 1
		i=$((i + 1))
	done
	return 1
}
mc_tty() {
	i=0
	while [ ! -e "$MC/tty" ] && [ $i -lt 20 ]; do sleep 1; i=$((i + 1)); done
}
# A message's field, by its text: "$(mc_msg <conv> <text> <field>)"
mc_msg() { mc messages "{\"conv\":\"$1\"}" | jsonfilter -e "@.messages[@.text='$2'].$3"; }
# First a Bluetooth build, which says nothing over USB
rm -f "$MC/tty"
fakemeshcore -s -l "$MC/tty" > "$MC/silent.log" 2>&1 &
MC_FAKE=$!
mc_tty
pirate-meshcore -d "$MC/tty" -m "$MC/messages" -u "$MC/ubus.sock" -p 1000 -a 1500 > "$MC/daemon.log" 2>&1 &
MC_DAEMON=$!
check "meshcore: a Bluetooth build: no answer, and why" mc_wait '@.error' "no answer from the radio: it needs a MeshCore companion build for USB (the Bluetooth one says nothing over USB)"

# Then a USB build
kill "$MC_FAKE" 2> /dev/null
rm -f "$MC/tty"
fakemeshcore -l "$MC/tty" -c "$MC/ctl" > "$MC/fake.log" 2>&1 &
MC_FAKE=$!
mc_tty
check "meshcore: connects" mc_wait '@.state' ready 40
check "meshcore: its details asked for, its clock set" sh -c "grep -q '^query$' '$MC/fake.log' && grep -q '^start$' '$MC/fake.log' && grep -q '^time [0-9]' '$MC/fake.log'"
mc status > "$MC/status.json"
mj() { jsonfilter -i "$MC/status.json" -e "$1"; }
check "meshcore: status: model, firmware, protocol" [ "$(mj '@.model') / $(mj '@.firmware') / $(mj '@.protocol') / $(mj '@.max_channels')" = "LilyGo T-Echo / v1.18.0 / 14 / 8" ]
check "meshcore: status: its name and key" [ "$(mj '@.name') $(mj '@.key')" = "PirateTest eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee" ]
check "meshcore: status: its radio" [ "$(mj '@.radio.freq_khz') $(mj '@.radio.bw_hz') $(mj '@.radio.sf') $(mj '@.radio.cr') $(mj '@.radio.tx_power')" = "910525 62500 7 5 22" ]
check "meshcore: status: battery and storage" [ "$(mj '@.battery_mv') $(mj '@.storage_used_kb') $(mj '@.storage_total_kb')" = "4012 128 4096" ]
check "meshcore: status: a GPS, off" [ "$(mj '@.gps.available') $(mj '@.gps.enabled') $(mj '@.gps.live')" = "true false false" ]
check "meshcore: status: not sharing its location" [ "$(mj '@.share_location')" = false ]
mc contacts > "$MC/contacts.json"
cj() { jsonfilter -i "$MC/contacts.json" -e "$1"; }
check "meshcore: contacts" [ "$(cj '@.contacts[*].name' | tr '\n' '|')" = "Alice|Bob|Hilltop Repeater|" ]
check "meshcore: contacts: types" [ "$(cj '@.contacts[*].type' | tr '\n' ' ')" = "chat chat repeater " ]
check "meshcore: contacts: routes" [ "$(cj '@.contacts[0].hops') $(cj '@.contacts[1].flood')" = "2 true" ]
check "meshcore: contacts: keys" [ "$(cj '@.contacts[0].key') $(cj '@.contacts[0].conv')" = "a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1 ca1a1a1a1a1a1" ]
check "meshcore: contacts: a position" sh -c "[ -n \"\$(jsonfilter -i $MC/contacts.json -e '@.contacts[0].lat')\" ] && [ -z \"\$(jsonfilter -i $MC/contacts.json -e '@.contacts[1].lat')\" ]"
mc channels > "$MC/channels.json"
hj() { jsonfilter -i "$MC/channels.json" -e "$1"; }
check "meshcore: channels: Public and #test" [ "$(hj '@.channels[*].name' | tr '\n' '|')" = "Public|#test|" ]
check "meshcore: channels: their keys" [ "$(hj '@.channels[0].secret') $(hj '@.channels[1].secret')" = "8b3387e9c5cdea6ac9e5edbaa115cd72 9cd8fcf22a47333b591d96a2b848b73f" ]
check "meshcore: channels: the first free slot" [ "$(hj '@.free')" = 2 ]
check "meshcore: messages it kept: fetched" [ "$(mc_msg ca1a1a1a1a1a1 'hello router' from)" = Alice ]
check "meshcore: a contact's: SNR, hops" [ "$(mc_msg ca1a1a1a1a1a1 'hello router' snr | awk '{ print $1 + 0 }') $(mc_msg ca1a1a1a1a1a1 'hello router' hops)" = "10 1" ]
check "meshcore: a channel's: who sent it" [ "$(mc_msg '#0' 'hi all' from) $(mc_msg '#0' 'hi all' snr | awk '{ print $1 + 0 }')" = "Bob -5.5" ]
# For a page that has not signed in: the public channel, by its key, and
# nothing else (not Alice's message to us, not #test)
mc public > "$MC/public.json"
pubj() { jsonfilter -i "$MC/public.json" -e "$1"; }
check "meshcore: public: the public channel, found by its key" [ "$(pubj '@.channel.name') $(pubj '@.channel.conv')" = "Public #0" ]
check "meshcore: public: its messages, and none of another conversation" [ "$(pubj '@.messages[*].conv' | sort -u | tr '\n' ' ')$(pubj "@.messages[@.text='hi all'].from")" = "#0 Bob" ]
check "meshcore: public: what changed in it alone" [ "$(pubj '@.seq')" = "$(mc messages '{"conv":"#0"}' | jsonfilter -e '@.messages[*].seq' | sort -n | tail -n 1)" ]
check "meshcore: unread: two" [ "$(mcs '@.unread')" = 2 ]
check "meshcore: unread: on the contact" [ "$(mc contacts | jsonfilter -e '@.contacts[0].unread')" = 1 ]
check "meshcore: read" mc_ok read '{"conv":"ca1a1a1a1a1a1"}'
check "meshcore: read: one left" [ "$(mcs '@.unread') $(mc channels | jsonfilter -e '@.channels[0].unread')" = "1 1" ]
mc_ok read '{"conv":"#0"}'
check "meshcore: read: none" [ "$(mcs '@.unread')" = 0 ]
S0=$(mcs '@.seq')
# A message to Alice: sent, then delivered (she answers)
check "meshcore: send to a contact" mc_ok send '{"to":"a1a1a1a1a1a1","text":"hi alice"}'
check "meshcore: send: the radio told" grep -qx 'send a1a1a1a1a1a1 0 hi alice' "$MC/fake.log"
sleep 2
check "meshcore: send: delivered" [ "$(mc_msg ca1a1a1a1a1a1 'hi alice' status) $(mc_msg ca1a1a1a1a1a1 'hi alice' trip_ms)" = "delivered 850" ]
check "meshcore: send: by its conv too" mc_ok send '{"to":"cb0b0b0b0b0b0","text":"hi bob"}'
check "meshcore: send: flooded to Bob" [ "$(mc_msg cb0b0b0b0b0b0 'hi bob' flood)" = true ]
check "meshcore: send: Bob doesn't answer: unconfirmed" sh -c "sleep 7; [ \"\$('$FZ_UBUS' -s '$MC/ubus.sock' call pirate.meshcore messages '{\"conv\":\"cb0b0b0b0b0b0\"}' | jsonfilter -e '@.messages[0].status')\" = unconfirmed ]"
I=$(mc_msg cb0b0b0b0b0b0 'hi bob' id)
check "meshcore: resend" mc_ok resend "{\"id\":$I}"
check "meshcore: resend: the next attempt" grep -qx 'send b0b0b0b0b0b0 1 hi bob' "$MC/fake.log"
check "meshcore: resend: on its way, not again" sh -c "[ \"\$('$FZ_UBUS' -s '$MC/ubus.sock' call pirate.meshcore resend '{\"id\":$I}' | jsonfilter -e '@.error')\" = 'it is on its way: wait for it' ]"
check "meshcore: send to a channel" mc_ok send '{"to":"#0","text":"hello mesh"}'
check "meshcore: send to a channel: the radio told" grep -qx 'chan 0 hello mesh' "$MC/fake.log"
sleep 1
check "meshcore: send to a channel: sent, from us" [ "$(mc_msg '#0' 'hello mesh' status) $(mc_msg '#0' 'hello mesh' from)" = "sent PirateTest" ]
check "meshcore: send: no text" [ "$(mce send '{"to":"#0"}')" = "text: the message" ]
check "meshcore: send: no such contact" [ "$(mce send '{"to":"ffffffffffff","text":"x"}')" = "to: no such contact" ]
check "meshcore: send: no such channel" [ "$(mce send '{"to":"#5","text":"x"}')" = "to: no such channel" ]
check "meshcore: send: too long" [ "$(mce send "{\"to\":\"#0\",\"text\":\"$(printf '%0200d' 0)\"}")" = "text: 150 bytes at most" ]
check "meshcore: poll: what changed" [ "$(mc poll "{\"since\":$S0}" | jsonfilter -e '@.messages[*].text' | sort -u | tr '\n' '|')" = "hello mesh|hi alice|hi bob|" ]
# Heard: a message (the radio tells there is one waiting), an advert
S1=$(mcs '@.seq')
echo "msg are you there" > "$MC/ctl"
sleep 2
check "meshcore: a message comes: fetched" sh -c "'$FZ_UBUS' -s '$MC/ubus.sock' call pirate.meshcore poll '{\"since\":$S1}' | jsonfilter -e '@.messages[*].text' | grep -qx 'are you there'"
echo "chan anyone about" > "$MC/ctl"
sleep 2
check "meshcore: a channel's comes" [ "$(mc_msg '#0' 'anyone about' from)" = Bob ]
# Replies, as MeshCore's apps write them ("@[Name] " first): ours to a
# message; theirs to the newest of that name's before it, or (MeshCore
# Open's, with a time) to the one nearest that time
RB=$(mc_msg '#0' 'anyone about' id)
check "meshcore: reply" mc_ok send "{\"to\":\"#0\",\"text\":\"right here\",\"reply\":$RB}"
check "meshcore: reply: the radio told, @[Name] first" grep -qxF 'chan 0 @[Bob] right here' "$MC/fake.log"
sleep 1
check "meshcore: reply: to that message" [ "$(mc_msg '#0' '@[Bob] right here' reply)" = "$RB" ]
check "meshcore: reply: what it answers, with it" [ "$(mc_msg '#0' '@[Bob] right here' reply_from)|$(mc_msg '#0' '@[Bob] right here' reply_text)" = "Bob|anyone about" ]
check "meshcore: reply: to another conversation's" [ "$(mce send "{\"to\":\"#1\",\"text\":\"x\",\"reply\":$RB}")" = "reply: a message in that conversation" ]
check "meshcore: reply: too long, with @[Name]" [ "$(mce send "{\"to\":\"a1a1a1a1a1a1\",\"text\":\"$(printf '%0145d' 0)\",\"reply\":$(mc_msg ca1a1a1a1a1a1 'hello router' id)}")" = "text: too long, with @[Alice] before it" ]
echo "chan @[PirateTest] good to hear" > "$MC/ctl"
sleep 2
check "meshcore: a reply comes: to our newest" [ "$(mc_msg '#0' '@[PirateTest] good to hear' reply)" = "$(mc_msg '#0' '@[Bob] right here' id)" ]
check "meshcore: a reply comes: to ours, it says" [ "$(mc_msg '#0' '@[PirateTest] good to hear' reply_out)" = true ]
KT=$(( $(mc_msg '#0' 'hello mesh' ts) * 1000 + 417 ))
echo "chan @[PirateTest#$KT] still on?" > "$MC/ctl"
sleep 2
check "meshcore: a reply with a time: to the one then" [ "$(mc_msg '#0' "@[PirateTest#$KT] still on?" reply)|$(mc_msg '#0' "@[PirateTest#$KT] still on?" reply_text)" = "$(mc_msg '#0' 'hello mesh' id)|hello mesh" ]
echo "chan @[Nobody] hello?" > "$MC/ctl"
sleep 2
check "meshcore: a mention of no one here: no reply" [ -z "$(mc_msg '#0' '@[Nobody] hello?' reply)" ]
# Reactions, as MeshCore One sends them ("@[Name]emoji", the message's hash
# a line down) and meshcore-open ("r:hash:ii"): the hashes as theirs (their
# own examples), one come and found its message, one sent
check "meshcore: reaction hashes, as MeshCore One's" [ "$(pirate-meshcore -H mc1 1704067200 Hello) $(pirate-meshcore -H mc1 1760000000 'café 👍 ok') $(pirate-meshcore -H mc1 1704067200 '👍')" = "b45pc4ek 8b5qzwf6 z5kxjbn0" ]
check "meshcore: reaction hashes, as meshcore-open's" [ "$(pirate-meshcore -H mco 1700000000 Bob hello) $(pirate-meshcore -H mco 1700000000 - hi) $(pirate-meshcore -H mco 1704067200 A 'abcd😀')" = "e779 b5bd 917f" ]
RT=$(mc_msg '#0' 'anyone about' ts)
RH=$(pirate-meshcore -H mc1 "$RT" 'anyone about')
U1=$(mc channels | jsonfilter -e '@.channels[0].unread')
printf '%s\n' "chan @[Bob]👍\\n$RH" > "$MC/ctl"
MH=$(pirate-meshcore -H mco "$RT" Bob 'anyone about')
printf '%s\n' "chan r:$MH:05" > "$MC/ctl"
sleep 2
check "meshcore: a reaction comes: to its message" [ "$(mc messages '{"conv":"#0"}' | jsonfilter -e "@.messages[@.emoji='👍'].react")" = "$RB" ]
check "meshcore: a reaction comes: not a reply" [ -z "$(mc messages '{"conv":"#0"}' | jsonfilter -e "@.messages[@.emoji='👍'].reply")" ]
check "meshcore: meshcore-open's: its emoji, its message" [ "$(mc_msg '#0' "r:$MH:05" emoji)|$(mc_msg '#0' "r:$MH:05" react)" = "🔥|$RB" ]
check "meshcore: reactions aren't news" [ "$(mc channels | jsonfilter -e '@.channels[0].unread')" = "$U1" ]
TA=$(mc_msg ca1a1a1a1a1a1 'hi alice' ts)
printf '%s\n' "msg ❤️\\n$(pirate-meshcore -H mc1 "$TA" 'hi alice')" > "$MC/ctl"
sleep 2
check "meshcore: a reaction comes, to ours, between two" [ "$(mc messages '{"conv":"ca1a1a1a1a1a1"}' | jsonfilter -e "@.messages[@.emoji='❤️'].react")" = "$(mc_msg ca1a1a1a1a1a1 'hi alice' id)" ]
check "meshcore: react" mc_ok react "{\"id\":$RB,\"emoji\":\"🎉\"}"
check "meshcore: react: as MeshCore One's, on the air" sh -c "grep -qxF 'chan 0 @[Bob]🎉' '$MC/fake.log' && grep -qxF '$RH' '$MC/fake.log'"
check "meshcore: react: kept as one, to its message" [ "$(mc messages '{"conv":"#0"}' | jsonfilter -e "@.messages[@.emoji='🎉'].react")" = "$RB" ]
check "meshcore: react, between two" sh -c "'$FZ_UBUS' -s '$MC/ubus.sock' -t 30 call pirate.meshcore react '{\"id\":$(mc_msg ca1a1a1a1a1a1 'hello router' id),\"emoji\":\"👍\"}' | jsonfilter -e '@.ok' | grep -qx true && grep -qxF 'send a1a1a1a1a1a1 0 👍' '$MC/fake.log'"
check "meshcore: react: one emoji" [ "$(mce react "{\"id\":$RB,\"emoji\":\"ok\"}")" = "emoji: one emoji" ]
# (Between two, only to theirs: meshcore-open looks for a DM's reaction
# only among what it sent, and would show one to ours as its text)
NS=$(grep -c '^send ' "$MC/fake.log")
check "meshcore: react, between two: to theirs only, nothing sent" [ "$(mce react "{\"id\":$(mc_msg ca1a1a1a1a1a1 'hi alice' id),\"emoji\":\"👍\"}")|$(grep -c '^send ' "$MC/fake.log")" = "id: in a DM, one of their messages (meshcore-open can't show a reaction to your own)|$NS" ]
# (meshcore-open's between two, as its users send them: to the message it's to)
AR=r:$(pirate-meshcore -H mco "$TA" - 'hi alice'):01
printf '%s\n' "msg $AR" > "$MC/ctl"
sleep 2
check "meshcore: meshcore-open's, between two: to its message" [ "$(mc_msg ca1a1a1a1a1a1 "$AR" emoji)|$(mc_msg ca1a1a1a1a1a1 "$AR" react)" = "❤️|$(mc_msg ca1a1a1a1a1a1 'hi alice' id)" ]
# (Reacting read the channel, as sending does: news again, for what's kept)
printf '%s\n' "chan still there?" > "$MC/ctl"
sleep 2
# Binary channel data, as MCO Advanced sends its images (MCOimg): kept in
# their text form, as a text message would bring them; its other kinds, and
# MeshCore Open's, as MCO Advanced's placeholder; anything else not at all.
# The payloads and their text are MCO Advanced's own test fixtures
check "meshcore: MCOimg's basE91, as its fixtures" [ "$(pirate-meshcore -H b91 137a018d0042be01) $(pirate-meshcore -H b91 b82008065340b26602) $(pirate-meshcore -H b91 1340002163a0e43301)" = 'g/5WjAL`NA CC&tj68MFSB TAYL>iBNGbA' ]
N0=$(mc messages '{"conv":"#0","limit":200}' | jsonfilter -e '@.messages[*].id' | wc -l)
printf '%s\n' "data 0 0120 04446f7261137a018d0042be01" > "$MC/ctl"
printf '%s\n' "data 0 fff0 03457665b82008065340b26602" > "$MC/ctl"
printf '%s\n' "data 0 0120 04446f726114010203" > "$MC/ctl"
printf '%s\n' "data 0 0120 04446f72613100" > "$MC/ctl"
printf '%s\n' "data 0 0100 deadbeef" > "$MC/ctl"
printf '%s\n' "data 0 0130 0102" > "$MC/ctl"
sleep 3
check "meshcore: MCOimg v3 as channel data: its im3: text, its sender" [ "$(mc_msg '#0' 'im3:g/5WjAL`NA' from)|$(mc_msg '#0' 'im3:g/5WjAL`NA' snr | awk '{ print $1 + 0 }')" = "Dora|7.5" ]
check "meshcore: MCOimg v1/v2 as channel data: its im: text" [ "$(mc_msg '#0' 'im:CC&tj68MFSB' from)" = Eve ]
check "meshcore: MCOimg v4 as channel data: its im4: text" [ "$(mc_msg '#0' 'im4:6FYA' from)" = Dora ]
check "meshcore: MCO Advanced's other kinds: its placeholder" [ "$(mc_msg '#0' 'mcoapp-unknown:0x0120:3.1' from)" = Dora ]
check "meshcore: MeshCore Open's: its placeholder" [ -n "$(mc_msg '#0' 'mcoapp-unknown:0x0100' id)" ]
check "meshcore: channel data not for a chat: nothing" [ "$(mc messages '{"conv":"#0","limit":200}' | jsonfilter -e '@.messages[*].id' | wc -l)" = $((N0 + 5)) ]
echo "advert" > "$MC/ctl"
sleep 1
check "meshcore: an advert: a new contact" [ "$(mc contacts | jsonfilter -e '@.contacts[*].name' | tr '\n' '|')" = "Alice|Bob|Hilltop Repeater|Carol|" ]
# Favourites, as the radio keeps them (a contact's flags' lowest bit): made
# and unmade, the rest of its flags (what it may ask of us) as they were
fav() { mc contacts | jsonfilter -e "@.contacts[@.name='$1'].favorite"; }
check "meshcore: a favourite, as the radio has it" [ "$(fav Alice)|$(fav Bob)" = "true|" ]
check "meshcore: favourite: made" mc_ok contact_favorite '{"key":"b0b0b0b0b0b0","favorite":true}'
check "meshcore: favourite: the radio told, its other flags kept" grep -qx 'flags b0b0b0b0b0b0 5' "$MC/fake.log"
check "meshcore: favourite: unmade" mc_ok contact_favorite '{"key":"a1a1a1a1a1a1","favorite":false}'
check "meshcore: favourite: unmade, its other flags kept" grep -qx 'flags a1a1a1a1a1a1 2' "$MC/fake.log"
check "meshcore: favourites now" [ "$(fav Alice)|$(fav Bob)" = "|true" ]
check "meshcore: favourite: true or false" [ "$(mce contact_favorite '{"key":"b0b0b0b0b0b0"}')" = "favorite: true or false" ]
# A contact's route, a trace along it, a route found, telemetry (as the
# Messenger's profiles ask them): Alice is two hops off, through the
# repeater and one it doesn't know
check "meshcore: a route: its hops, named where known" [ "$(mc contacts | jsonfilter -e "@.contacts[@.name='Alice'].path[*].id" | tr '\n' ' ')|$(mc contacts | jsonfilter -e "@.contacts[@.name='Alice'].path[0].name")" = "c2 77 |Hilltop Repeater" ]
mc trace '{"key":"a1a1a1a1a1a1"}' > "$MC/trace.json"
check "meshcore: trace: there and back" grep -qx 'trace c2 77 c2' "$MC/fake.log"
check "meshcore: trace: each hop" [ "$(jsonfilter -i "$MC/trace.json" -e '@.hops[*].id' | tr '\n' ' ')" = "c2 77 c2 " ]
check "meshcore: trace: hops named where known" [ "$(jsonfilter -i "$MC/trace.json" -e '@.hops[0].name')|$(jsonfilter -i "$MC/trace.json" -e '@.hops[1].name')" = "Hilltop Repeater|" ]
check "meshcore: trace: the SNR each heard at, then ours" [ "$(jsonfilter -i "$MC/trace.json" -e '@.hops[*].snr' -e '@.snr_back' | awk '{ printf "%s ", $1 + 0 }')" = "8 7 6 5.5 " ]
check "meshcore: trace: a repeater, to it and back" sh -c "'$FZ_UBUS' -s '$MC/ubus.sock' -t 30 call pirate.meshcore trace '{\"key\":\"c2c2c2c2c2c2\"}' | jsonfilter -e '@.ok' | grep -qx true && grep -qx 'trace c2' '$MC/fake.log'"
check "meshcore: trace: no route known" [ "$(mce trace '{"key":"b0b0b0b0b0b0"}')" = "no route known to trace: discover one first" ]
mc discover '{"key":"b0b0b0b0b0b0"}' > "$MC/discover.json"
sleep 1
check "meshcore: discover: asked" grep -qx 'discover b0b0b0b0b0b0' "$MC/fake.log"
check "meshcore: discover: the route found, both ways" [ "$(jsonfilter -i "$MC/discover.json" -e '@.out[0].id' -e '@.in[0].id' -e '@.out[0].name' | tr '\n' '|')" = "c2|c2|Hilltop Repeater|" ]
check "meshcore: discover: kept as Bob's" grep -qx 'path b0b0b0b0b0b0 1 c2' "$MC/fake.log"
check "meshcore: discover: Bob has a route now" [ "$(mc contacts | jsonfilter -e "@.contacts[@.name='Bob'].hops")" = 1 ]
check "meshcore: discover: Bob still a favourite" [ "$(fav Bob)" = true ]
check "meshcore: discover: his flags as they were, on the radio" [ "$(grep -c '^flags b0b0b0b0b0b0' "$MC/fake.log")" = 1 ]
mc telemetry '{"key":"a1a1a1a1a1a1"}' > "$MC/telemetry.json"
check "meshcore: telemetry: asked" grep -qx 'telemetry a1a1a1a1a1a1' "$MC/fake.log"
check "meshcore: telemetry: battery, temperature" [ "$(jsonfilter -i "$MC/telemetry.json" -e "@.readings[@.kind='voltage'].value" -e "@.readings[@.kind='temperature'].value" | awk '{ printf "%s ", $1 + 0 }')" = "4.12 21.5 " ]
check "meshcore: telemetry: units" [ "$(jsonfilter -i "$MC/telemetry.json" -e "@.readings[@.kind='voltage'].unit")" = V ]
check "meshcore: telemetry: a position" [ "$(jsonfilter -i "$MC/telemetry.json" -e "@.readings[@.kind='gps'].lat" -e "@.readings[@.kind='gps'].lon" -e "@.readings[@.kind='gps'].alt" | awk '{ printf "%s ", $1 + 0 }')" = "37.422 -122.084 12 " ]
check "meshcore: telemetry: no answer" [ "$(mce telemetry '{"key":"c2c2c2c2c2c2"}')" = "no answer: they may not share telemetry with you, or be out of reach" ]
# Channels: a hashtag one (its key from its name), a private one, one with a key, cleared
check "meshcore: channel: a hashtag one" mc_ok channel_set '{"index":2,"name":"#pirates"}'
check "meshcore: channel: its key, from its name" grep -qx 'channel 2 #pirates 6ea268a7936a8b03d5abda223c429af0' "$MC/fake.log"
check "meshcore: channel: listed" [ "$(mc channels | jsonfilter -e '@.channels[@.index=2].secret')" = 6ea268a7936a8b03d5abda223c429af0 ]
check "meshcore: channel: a private one" mc_ok channel_set '{"index":3,"name":"Crew"}'
check "meshcore: channel: a random key" sh -c "grep '^channel 3 Crew ' '$MC/fake.log' | grep -qv ' 00000000000000000000000000000000\$'"
check "meshcore: channel: one with a key given" mc_ok channel_set '{"index":4,"name":"Team","secret":"00112233445566778899aabbccddeeff"}'
check "meshcore: channel: that key" grep -qx 'channel 4 Team 00112233445566778899aabbccddeeff' "$MC/fake.log"
check "meshcore: channel: a bad key" [ "$(mce channel_set '{"index":4,"name":"Team","secret":"xyz"}')" = "secret: 32 hex digits (16 bytes)" ]
check "meshcore: channel: cleared" mc_ok channel_set '{"index":3,"name":""}'
check "meshcore: channel: cleared on the radio" grep -qx 'channel 3 - 00000000000000000000000000000000' "$MC/fake.log"
sleep 1
check "meshcore: channel: gone from the list" [ "$(mc channels | jsonfilter -e '@.channels[*].name' | tr '\n' '|')" = "Public|#test|#pirates|Team|" ]
check "meshcore: channel: a slot past the radio's" [ "$(mce channel_set '{"index":9,"name":"x"}')" = "index: a channel slot, 0 up" ]
# Its name, adverts
check "meshcore: set its name" mc_ok set_name '{"name":"Pirate Two"}'
check "meshcore: set its name: told" grep -qx 'name Pirate Two' "$MC/fake.log"
check "meshcore: set its name: shown" [ "$(mcs '@.name')" = "Pirate Two" ]
check "meshcore: advert, to its neighbours" mc_ok advert
check "meshcore: advert, flooded" mc_ok advert '{"flood":true}'
check "meshcore: adverts: told" [ "$(grep '^advert ' "$MC/fake.log" | tr '\n' ' ')" = "advert 0 advert 1 " ]
# Its GPS: on, its position moves (a fix), then off
check "meshcore: GPS on" mc_ok gps '{"enabled":true}'
check "meshcore: GPS on: told" grep -qx 'var gps:1' "$MC/fake.log"
check "meshcore: GPS on: a fix, as its position moves" mc_wait '@.gps.live' true 15
mc position > "$MC/pos.json"
check "meshcore: position, for the survey" sh -c "[ \"\$(jsonfilter -i $MC/pos.json -e '@.live') \$(jsonfilter -i $MC/pos.json -e '@.source')\" = 'true LilyGo T-Echo' ] && jsonfilter -i $MC/pos.json -e '@.lat' | grep -q '^37\\.42192'"
check "meshcore: the survey takes it, with no gpsd" [ "$(PIRATE_MESHCORE_POSITION="$MC/pos.json" pirate-survey gps | jsonfilter -e '@.source')" = meshcore ]
check "meshcore: GPS off" mc_ok gps '{"enabled":false}'
check "meshcore: GPS off: no fix" [ "$(mc position | jsonfilter -e '@.enabled' -e '@.live' | tr '\n' ' ')" = "false false " ]
check "meshcore: GPS: true or false" [ "$(mce gps '{}')" = "enabled: true or false" ]
# Whether its adverts carry where it is (SET_OTHER_PARAMS; the other params kept)
check "meshcore: share location on" mc_ok set_location '{"enabled":true}'
check "meshcore: share location on: told, other params kept" grep -qx 'params 1 5 1 1' "$MC/fake.log"
check "meshcore: share location on: shown" [ "$(mcs '@.share_location')" = true ]
check "meshcore: share location off" mc_ok set_location '{"enabled":false}'
check "meshcore: share location off: told" grep -qx 'params 1 5 0 1' "$MC/fake.log"
check "meshcore: share location off: shown" [ "$(mcs '@.share_location')" = false ]
# Off, its telemetry stops telling anyone where it is too (MeshCore keeps the
# two apart): from anyone down to the contacts you allow; no one, or those, as
# they are; turned on, it's left alone; set along with it, as set
lastp() { grep '^params ' "$MC/fake.log" | tail -1; }
check "meshcore: share location, telemetry all for anyone" mc_ok set_params '{"share_location":true,"telemetry_base":2,"telemetry_location":2,"telemetry_environment":2}'
check "meshcore: share location off: its location telemetry too" mc_ok set_location '{"enabled":false}'
check "meshcore: share location off: told, location telemetry for the contacts you allow" [ "$(lastp)" = 'params 1 38 0 1' ]
check "meshcore: share location off: shown, its battery and sensors as they were" [ "$(mc settings | jsonfilter -e '@.telemetry.base' -e '@.telemetry.location' -e '@.telemetry.environment' -e '@.share_location' | tr '\n' ' ')" = "2 1 2 false " ]
check "meshcore: share location on: its telemetry left as it is" mc_ok set_location '{"enabled":true}'
check "meshcore: share location on: told" [ "$(lastp)" = 'params 1 38 1 1' ]
check "meshcore: location telemetry for no one" mc_ok set_params '{"telemetry_location":0}'
check "meshcore: share location off: no one stays no one" mc_ok set_location '{"enabled":false}'
check "meshcore: share location off: no one stays no one: told" [ "$(lastp)" = 'params 1 34 0 1' ]
check "meshcore: params: sharing off and telemetry for anyone, both asked" mc_ok set_params '{"share_location":false,"telemetry_base":1,"telemetry_location":2,"telemetry_environment":0}'
check "meshcore: params: both asked: told as asked" [ "$(lastp)" = 'params 1 9 0 1' ]
check "meshcore: params: sharing off: its location telemetry too" mc_ok set_params '{"share_location":false}'
check "meshcore: params: sharing off: told" [ "$(lastp)" = 'params 1 5 0 1' ]
check "meshcore: share location: true or false" [ "$(mce set_location '{}')" = "enabled: true or false" ]
# Its settings: as the radio said them (its self-info, tuning and auto-add), and set
mc settings > "$MC/settings.json"
sj() { jsonfilter -i "$MC/settings.json" -e "$1"; }
check "meshcore: settings: its radio" [ "$(sj '@.radio.freq_khz') $(sj '@.radio.bw_hz') $(sj '@.radio.sf') $(sj '@.radio.cr') $(sj '@.radio.tx_power') $(sj '@.radio.max_tx_power')" = "910525 62500 7 5 22 22" ]
check "meshcore: settings: telemetry, auto-add, acks, location" [ "$(sj '@.telemetry.base') $(sj '@.telemetry.location') $(sj '@.telemetry.environment') $(sj '@.auto_add') $(sj '@.extra_acks') $(sj '@.share_location')" = "1 1 0 false 1 false" ]
check "meshcore: settings: the kinds it adds, from how far" [ "$(sj '@.autoadd.chat') $(sj '@.autoadd.repeater') $(sj '@.autoadd.room') $(sj '@.autoadd.sensor') $(sj '@.autoadd.overwrite_oldest') $(sj '@.autoadd.any_distance')" = "true true true true false true" ]
check "meshcore: settings: tuning" [ "$(sj '@.tuning.rx_delay' | awk '{ print $1 + 0 }') $(sj '@.tuning.airtime_factor' | awk '{ print $1 + 0 }')" = "0 1" ]
check "meshcore: settings: a command line, stats (protocol 14)" [ "$(sj '@.protocol') $(sj '@.cli') $(sj '@.stats')" = "14 true true" ]
check "meshcore: set the radio" mc_ok set_radio '{"freq_khz":869618,"bw_hz":62500,"sf":8,"cr":8}'
check "meshcore: set the radio: told" grep -qx 'radio 869618 62500 8 8' "$MC/fake.log"
check "meshcore: set the radio: shown" [ "$(mcs '@.radio.freq_khz') $(mcs '@.radio.sf') $(mcs '@.radio.cr')" = "869618 8 8" ]
check "meshcore: set the radio: SF 5 to 12" [ "$(mce set_radio '{"sf":13}')" = "sf: 5 to 12" ]
check "meshcore: set the radio: only what's given" mc_ok set_radio '{"freq_khz":910525,"sf":7,"cr":5}'
check "meshcore: set the radio: the rest kept" grep -qx 'radio 910525 62500 7 5' "$MC/fake.log"
check "meshcore: TX power" mc_ok set_tx_power '{"dbm":17}'
check "meshcore: TX power: told, shown" sh -c "grep -qx 'tx 17' '$MC/fake.log' && [ \"\$('$FZ_UBUS' -s '$MC/ubus.sock' call pirate.meshcore status | jsonfilter -e '@.radio.tx_power')\" = 17 ]"
check "meshcore: TX power: up to its most" [ "$(mce set_tx_power '{"dbm":30}')" = "dbm: -9 to 22" ]
check "meshcore: a position by hand" mc_ok set_position '{"lat":37.5,"lon":-122.25}'
check "meshcore: a position by hand: told" grep -qx 'latlon 37500000 -122250000' "$MC/fake.log"
check "meshcore: a position by hand: in range" [ "$(mce set_position '{"lat":91,"lon":0}')" = "lat: -90 to 90" ]
check "meshcore: telemetry for anyone, no extra acks" mc_ok set_params '{"telemetry_base":2,"extra_acks":0}'
check "meshcore: params: told, the rest kept" grep -qx 'params 1 6 0 0' "$MC/fake.log"
check "meshcore: contacts added by themselves" mc_ok set_params '{"auto_add":true}'
check "meshcore: contacts added by themselves: told" grep -qx 'params 0 6 0 0' "$MC/fake.log"
check "meshcore: params: telemetry 0 to 2" [ "$(mce set_params '{"telemetry_location":3}')" = "telemetry_location: 0 (no one), 1 (contacts you allow) or 2 (anyone)" ]
check "meshcore: auto-add: no repeaters, three hops out" mc_ok set_autoadd '{"repeater":false,"max_hops":3}'
check "meshcore: auto-add: told (MeshCore's hops, one more)" grep -qx 'autoadd 26 4' "$MC/fake.log"
check "meshcore: tuning" mc_ok set_tuning '{"rx_delay":2.5,"airtime_factor":1.5}'
check "meshcore: tuning: told" grep -qx 'tuning 2500 1500' "$MC/fake.log"
check "meshcore: tuning: airtime factor 0 to 9" [ "$(mce set_tuning '{"airtime_factor":10}')" = "airtime_factor: 0 to 9" ]
mc settings > "$MC/settings.json"
check "meshcore: settings: as set" [ "$(sj '@.telemetry.base') $(sj '@.auto_add') $(sj '@.autoadd.repeater') $(sj '@.autoadd.max_hops') $(sj '@.autoadd.any_distance') $(sj '@.tuning.airtime_factor' | awk '{ print $1 + 0 }') $(sj '@.position.lat' | awk '{ print $1 + 0 }')" = "2 true false 3 false 1.5 37.5" ]
# How it's doing: three questions, answered as one
mc stats > "$MC/stats.json"
tj() { jsonfilter -i "$MC/stats.json" -e "$1"; }
check "meshcore: stats: its battery, uptime, queue" [ "$(tj '@.core.battery_mv') $(tj '@.core.uptime') $(tj '@.core.queue')" = "4012 3600 0" ]
check "meshcore: stats: what it hears" [ "$(tj '@.radio.noise_floor') $(tj '@.radio.last_rssi') $(tj '@.radio.last_snr' | awk '{ print $1 + 0 }') $(tj '@.radio.tx_air') $(tj '@.radio.rx_air')" = "-112 -80 9.5 120 540" ]
check "meshcore: stats: packets" [ "$(tj '@.packets.received') $(tj '@.packets.sent') $(tj '@.packets.received_flood') $(tj '@.packets.receive_errors')" = "1234 56 1000 7" ]
check "meshcore: stats: asked in turn" [ "$(grep -c '^stats ' "$MC/fake.log")" = 3 ]
# Its own command line
check "meshcore: command line" [ "$(mc cli '{"command":"ver"}' | jsonfilter -e '@.reply')" = "v1.18.0 (Build: 05-Nov-2026)" ]
check "meshcore: command line: told" grep -qx 'cli ver' "$MC/fake.log"
check "meshcore: command line: one it doesn't know" [ "$(mc cli '{"command":"frobnicate"}' | jsonfilter -e '@.reply')" = "Unknown command" ]
check "meshcore: command line: a setting changed there, shown here" sh -c "[ \"\$('$FZ_UBUS' -s '$MC/ubus.sock' -t 30 call pirate.meshcore cli '{\"command\":\"set tx 15\"}' | jsonfilter -e '@.reply')\" = OK ] && sleep 1 && [ \"\$('$FZ_UBUS' -s '$MC/ubus.sock' call pirate.meshcore status | jsonfilter -e '@.radio.tx_power')\" = 15 ]"
check "meshcore: command line: a line" [ "$(mce cli '{}')" = "command: a line for its command line" ]
check "meshcore: command line: one line" [ "$(mce cli "{\"command\":\"ver\\nreboot\"}")" = "command: one line, no control characters" ]
# A restart: it says nothing back
check "meshcore: restart" mc_ok reboot
check "meshcore: restart: told, and still connected" sh -c "sleep 1; grep -qx reboot '$MC/fake.log' && [ \"\$('$FZ_UBUS' -s '$MC/ubus.sock' call pirate.meshcore status | jsonfilter -e '@.state')\" = ready ]"
# A repeater's remote admin, over the mesh: a login, its status, its command line
check "meshcore: log in to a repeater" [ "$(mc login '{"key":"c2c2c2c2c2c2","password":"secret"}' | jsonfilter -e '@.admin' -e '@.role' | tr '\n' ' ')" = "true 3 " ]
check "meshcore: log in: told" grep -qx 'login c2c2c2c2c2c2 secret' "$MC/fake.log"
check "meshcore: log in: a wrong password" [ "$(mce login '{"key":"c2c2c2c2c2c2","password":"nope"}')" = "it refused the login: a wrong password, or not one it knows" ]
check "meshcore: log in: as a guest" [ "$(mc login '{"key":"c2c2c2c2c2c2","password":"guest"}' | jsonfilter -e '@.admin' -e '@.role' | tr '\n' ' ')" = "false 0 " ]
check "meshcore: log in: not to a person" [ "$(mce login '{"key":"a1a1a1a1a1a1","password":"x"}')" = "only repeaters, rooms and sensors take a login" ]
check "meshcore: log in: a password, 15 bytes at most" [ "$(mce login '{"key":"c2c2c2c2c2c2","password":"0123456789abcdef"}')" = "password: 15 bytes at most" ]
mc remote_status '{"key":"c2c2c2c2c2c2"}' > "$MC/rstatus.json"
rj() { jsonfilter -i "$MC/rstatus.json" -e "$1"; }
check "meshcore: a repeater's status" [ "$(rj '@.battery_mv') $(rj '@.uptime') $(rj '@.received') $(rj '@.flood_dups') $(rj '@.receive_errors')" = "3950 86400 5000 340 3" ]
check "meshcore: a repeater's status: what it hears" [ "$(rj '@.noise_floor') $(rj '@.last_rssi') $(rj '@.last_snr' | awk '{ print $1 + 0 }')" = "-105 -70 10" ]
check "meshcore: a repeater's status: asked" grep -qx 'status c2c2c2c2c2c2' "$MC/fake.log"
check "meshcore: a repeater's command line" [ "$(mc remote_cli '{"key":"c2c2c2c2c2c2","command":"ver"}' | jsonfilter -e '@.reply')" = "MeshCore v1.18.0" ]
check "meshcore: a repeater's command line: told" grep -qx 'rcli c2c2c2c2c2c2 ver' "$MC/fake.log"
check "meshcore: a repeater's command line: another" [ "$(mc remote_cli '{"key":"c2c2c2c2c2c2","command":"get name"}' | jsonfilter -e '@.reply')" = "Hilltop Repeater" ]
check "meshcore: a repeater's command line: not a person's" [ "$(mce remote_cli '{"key":"a1a1a1a1a1a1","command":"ver"}')" = "only repeaters, rooms and sensors have a command line" ]
echo "cli neighbours: 2" > "$MC/ctl"
sleep 2
check "meshcore: an answer nobody waited for: kept for the terminal" [ "$(mc cli_log '{"key":"c2c2c2c2c2c2"}' | jsonfilter -e '@.lines[*].text')" = "neighbours: 2" ]
check "meshcore: an answer nobody waited for: only since" [ -z "$(mc cli_log "{\"since\":$(mc cli_log | jsonfilter -e '@.seq')}" | jsonfilter -e '@.lines[*].text')" ]
check "meshcore: a command line's answers aren't messages" [ -z "$(mc messages '{"conv":"cc2c2c2c2c2c2"}' | jsonfilter -e '@.messages[*].text')" ]
check "meshcore: log out" mc_ok logout '{"key":"c2c2c2c2c2c2"}'
check "meshcore: log out: told" grep -qx 'logout c2c2c2c2c2c2' "$MC/fake.log"
# The packets it hears, raw, with their signal: the packet log (not news to the messages)
S2=$(mcs '@.seq')
echo "rx 26 -61 1100aabbccdd" > "$MC/ctl"
echo "rx -12 -98 0902c277deadbeef" > "$MC/ctl"
sleep 1
mc packets > "$MC/pkts.json"
check "meshcore: packets heard, raw" [ "$(jsonfilter -i "$MC/pkts.json" -e '@.packets[*].raw' | tr '\n' ' ')" = "1100aabbccdd 0902c277deadbeef " ]
check "meshcore: packets: their signal" [ "$(jsonfilter -i "$MC/pkts.json" -e '@.packets[0].snr' | awk '{ print $1 + 0 }') $(jsonfilter -i "$MC/pkts.json" -e '@.packets[0].rssi') $(jsonfilter -i "$MC/pkts.json" -e '@.packets[1].snr' | awk '{ print $1 + 0 }')" = "6.5 -61 -3" ]
check "meshcore: packets: those since" [ "$(mc packets "{\"since\":$(jsonfilter -i "$MC/pkts.json" -e '@.packets[0].id')}" | jsonfilter -e '@.packets[*].raw')" = "0902c277deadbeef" ]
check "meshcore: packets: the newest, up to a limit" [ "$(mc packets '{"limit":1}' | jsonfilter -e '@.packets[*].raw')" = "0902c277deadbeef" ]
check "meshcore: packets aren't news to the messages" [ "$(mcs '@.seq')" = "$S2" ]
# Contacts: a route forgotten, one removed
check "meshcore: forget a route" mc_ok contact_reset_path '{"key":"b0b0b0b0b0b0"}'
check "meshcore: forget a route: told" grep -qx 'reset b0b0b0b0b0b0' "$MC/fake.log"
check "meshcore: remove a contact" mc_ok contact_remove '{"key":"c2c2c2c2c2c2"}'
check "meshcore: remove a contact: told, gone" sh -c "grep -qx 'remove c2c2c2c2c2c2' '$MC/fake.log' && [ \"\$('$FZ_UBUS' -s '$MC/ubus.sock' call pirate.meshcore contacts | jsonfilter -e '@.contacts[*].name' | tr '\n' '|')\" = 'Alice|Bob|Carol|' ]"
check "meshcore: remove: no such contact" [ "$(mce contact_remove '{"key":"999999999999"}')" = "no such contact" ]
check "meshcore: refresh" mc_ok refresh
# Kept: the messages and what became of them, after a restart
N=$(mc messages '{"conv":"ca1a1a1a1a1a1"}' | jsonfilter -e '@.messages[*].id' | wc -l)
U0=$(mc channels | jsonfilter -e '@.channels[0].unread')
kill "$MC_DAEMON"
sleep 1
pirate-meshcore -d "$MC/tty" -m "$MC/messages" -u "$MC/ubus.sock" -p 1000 -a 1500 > "$MC/daemon2.log" 2>&1 &
MC_DAEMON=$!
check "meshcore: restarted, connects again" mc_wait '@.state' ready 40
check "meshcore: kept: the messages" [ "$(mc messages '{"conv":"ca1a1a1a1a1a1"}' | jsonfilter -e '@.messages[*].id' | wc -l)" = "$N" ]
check "meshcore: kept: delivered stays delivered" [ "$(mc_msg ca1a1a1a1a1a1 'hi alice' status)" = delivered ]
check "meshcore: kept: something unread, to keep" [ "$U0" -gt 0 ]
check "meshcore: kept: what was read" [ "$(mc channels | jsonfilter -e '@.channels[0].unread')" = "$U0" ]
check "meshcore: kept: what a reply answers" [ "$(mc_msg '#0' '@[Bob] right here' reply)" = "$RB" ]
check "meshcore: kept: what a reaction is to" [ "$(mc messages '{"conv":"#0"}' | jsonfilter -e "@.messages[@.emoji='👍'].react")" = "$RB" ]
check "meshcore: kept: a favourite (the radio's)" [ "$(fav Alice)|$(fav Bob)" = "|true" ]
# Unplugged
kill "$MC_FAKE"
check "meshcore: unplugged: absent" mc_wait '@.state' absent
check "meshcore: unplugged: nothing to send with" [ "$(mce send '{"to":"#0","text":"x"}')" = "no MeshCore radio is plugged in" ]
check "meshcore: the daemon is still running" kill -0 "$MC_DAEMON"
if [ "$FAIL" != 0 ]; then
	tail -n 30 "$MC/daemon.log" "$MC/daemon2.log" 2> /dev/null | sed 's/^/  pirate-meshcore: /'
	tail -n 40 "$MC/fake.log" | sed 's/^/  fakemeshcore: /'
fi
kill "$MC_DAEMON" "$MC_UBUSD" 2> /dev/null

echo "# Bluetooth (pirate-bluetooth; tests/fakebt plays the adapter)"
BT="$T/bluetooth"
BS="$BT/sys"
mkdir -p "$BT" "$BS/class/bluetooth" "$BS/bus/usb/devices"
check "bluetooth: ACL is valid JSON" sh -c 'jsonfilter -i /usr/share/rpcd/acl.d/pirate-bluetooth.json -e "@" > /dev/null'
# Each call the page makes (they are in its own script), let through by
# rpcd's ACL (one it leaves out is refused): status and reports
check "bluetooth: the ACL lets through every call the page makes" sh -c '
	a=$(jsonfilter -i /usr/share/rpcd/acl.d/pirate-bluetooth.json -e "@[\"pirate-bluetooth\"].read.ubus[\"pirate.bluetooth\"][*]")
	n=0
	for m in $(grep -o "call(\"pirate.bluetooth\", \"[a-z_]*\"" /www/bt/scanner.js | sed "s/.*\"\([a-z_]*\)\"\$/\1/" | sort -u); do
		echo "$a" | grep -qx "$m" || { echo "not in the ACL: $m"; exit 1; }
		n=$((n + 1))
	done
	[ "$n" = 2 ]'
ubusd -s "$BT/ubus.sock" > "$BT/ubusd.log" 2>&1 &
BT_UBUSD=$!
: > "$BT/fake.log"
bt() { "$FZ_UBUS" -s "$BT/ubus.sock" -t 30 call pirate.bluetooth "$@" 2> /dev/null; }
bts() { bt status | jsonfilter -e "$1"; }
# Wait (up to 30 s) for the state to be $1, without asking what it hears
bt_is() {
	i=0
	while [ $i -lt 30 ]; do
		[ "$(bts '@.state')" = "$1" ] && return 0
		sleep 1
		i=$((i + 1))
	done
	return 1
}
# The same, asking what it hears, which is what makes it listen
bt_state() {
	i=0
	while [ $i -lt 30 ]; do
		[ "$(bt reports | jsonfilter -e '@.state')" = "$1" ] && return 0
		sleep 1
		i=$((i + 1))
	done
	return 1
}
# Wait (up to 30 s) for the error it reports to have $1 in it ("": for none)
bt_err() {
	i=0
	while [ $i -lt 30 ]; do
		e=$(bts '@.error')
		if [ -z "$1" ]; then [ -z "$e" ] && return 0; else case "$e" in *"$1"*) return 0 ;; esac; fi
		sleep 1
		i=$((i + 1))
	done
	return 1
}
# Wait (up to 30 s) for a line in the stand-in adapter's log
bt_log() {
	i=0
	while [ $i -lt 30 ]; do
		grep -q "$1" "$BT/fake.log" && return 0
		sleep 1
		i=$((i + 1))
	done
	return 1
}
# The same, asking what is heard meanwhile: which is what keeps it at it
bt_asked() {
	i=0
	while [ $i -lt 30 ]; do
		grep -q "$1" "$BT/fake.log" && return 0
		bt reports > /dev/null
		sleep 1
		i=$((i + 1))
	done
	return 1
}
# The stand-in adapter, with these options; back once its socket is there
bt_fake() {
	rm -f "$BT/hci"
	fakebt -l "$BT/hci" -c "$BT/fifo" "$@" >> "$BT/fake.log" 2>&1 &
	BT_FAKE=$!
	i=0
	while [ ! -e "$BT/hci" ] && [ $i -lt 20 ]; do sleep 1; i=$((i + 1)); done
}
pirate-bluetooth -d "$BT/hci" -s "$BS" -u "$BT/ubus.sock" -i 60000 > "$BT/daemon.log" 2>&1 &
BT_DAEMON=$!
check "bluetooth: no adapter: absent" bt_is absent
check "bluetooth: absent: asked what it hears, it says so at once" [ "$(bt reports | jsonfilter -e '@.state')" = absent ]
# A dongle on USB of which the kernel has made no adapter (it has no driver)
BU="$BS/bus/usb/devices/1-1"
mkdir -p "$BU/1-1:1.0"
echo 0a12 > "$BU/idVendor"; echo 0001 > "$BU/idProduct"; echo 8891 > "$BU/bcdDevice"
echo "CSR8510 A10" > "$BU/product"
echo e0 > "$BU/bDeviceClass"; echo 01 > "$BU/bDeviceSubClass"; echo 01 > "$BU/bDeviceProtocol"
check "bluetooth: a dongle the kernel has no driver for: said" bt_err "a Bluetooth dongle is plugged in (0a12:0001 CSR8510 A10), but the kernel has made no adapter of it"
# The kernel's adapter, hci0, on that USB device; and a connection's entry
# beside it, which is not an adapter
mkdir -p "$BS/class/bluetooth/hci0" "$BS/class/bluetooth/hci0:256"
ln -s "$BU/1-1:1.0" "$BS/class/bluetooth/hci0/device"
bt_fake
check "bluetooth: an adapter: idle" bt_is idle
check "bluetooth: idle: what it is on USB" [ "$(bts '@.adapter') $(bts '@.usb') $(bts '@.product') $(bts '@.usb_version')" = "hci0 0a12:0001 CSR8510 A10 8891" ]
check "bluetooth: idle: nothing wrong any more" bt_err ""
check "bluetooth: idle: the adapter is left alone until somebody asks" sh -c "! grep -q '^open' '$BT/fake.log'"
check "bluetooth: asked what it hears: it listens" bt_state listening
check "bluetooth: listening: the adapter was asked what it is" sh -c "grep -q '^version$' '$BT/fake.log' && grep -q '^address$' '$BT/fake.log'"
check "bluetooth: listening: a passive scan, every advertisement wanted" grep -q '^scan on passive$' "$BT/fake.log"
check "bluetooth: listening: its address, its versions, its maker" [ "$(bts '@.address') $(bts '@.hci_version') $(bts '@.hci_revision') $(bts '@.lmp_version') $(bts '@.lmp_subversion') $(bts '@.maker')" = "00:1A:7D:DA:71:13 6 8891 6 8891 10" ]
check "bluetooth: listening: with the commands every LE adapter has" [ "$(bts '@.extended')" = false ]
# The stand-in's three devices advertise in turn, ten times a second
sleep 2
r=$(bt reports)
s0=$(echo "$r" | jsonfilter -e '@.seq')
d=$(echo "$r" | jsonfilter -e '@.data')
check "bluetooth: reports: what was heard, and where to ask from next" sh -c "[ '${#d}' -gt 400 ] && [ '${s0:-0}' -gt 5 ]"
check "bluetooth: reports: the daemon's clock" [ "$(echo "$r" | jsonfilter -e '@.now')" -gt 0 ]
check "bluetooth: status: how many it has heard" [ "$(bts '@.heard')" -ge "${s0:-1}" ]
s1=$(bt reports "{\"seq\":${s0:-0}}" | jsonfilter -e '@.seq')
check "bluetooth: reports: asked from there, what has come since" [ "${s1:-0}" -gt "${s0:-0}" ]
# The adapter goes from under it (its socket ends), and is there again
kill "$BT_FAKE"
check "bluetooth: the adapter gone from under it: no longer listening" bt_is idle
: > "$BT/fake.log"
bt_fake -n
check "bluetooth: asked again: it listens again" bt_state listening
# One advertisement, of three bytes, from AA:BB:CC:DD:EE:FF at -60 dBm: the
# record is 2 bytes of length, 4 of time (which is not known here), the
# event's code (0x3e) and its parameters, as the adapter sent them
s=$(bt reports | jsonfilter -e '@.seq')
echo "adv 020106" > "$BT/fifo"
r=$(bt reports "{\"seq\":${s:-0}}")
d=$(echo "$r" | jsonfilter -e '@.data')
check "bluetooth: a record: the event as the adapter sent it" sh -c "case '$d' in FA??????PgIBAAD/7t3Mu6oDAgEGxA==) ;; *) exit 1 ;; esac"
check "bluetooth: a record: one more to ask from" [ "$(echo "$r" | jsonfilter -e '@.seq')" = "$((s + 1))" ]
# 5000 at once, of 38 bytes each as records (the thermometer's 19 bytes of
# data, 12 of the report around them, and the record's 7): 3449 are held
# (128 KiB), so 1551 are let go, and 808 fit an answer (30 KiB: 30704
# bytes, 40940 characters of base64)
s=$((s + 1))
echo "many 5000" > "$BT/fifo"
i=0
while [ "$(bts '@.heard')" != 5001 ] && [ $i -lt 30 ]; do sleep 1; i=$((i + 1)); done
r=$(bt reports "{\"seq\":$s}")
d=$(echo "$r" | jsonfilter -e '@.data')
s2=$(echo "$r" | jsonfilter -e '@.seq')
check "bluetooth: more than is held: the oldest are let go, and how many is said" [ "$(echo "$r" | jsonfilter -e '@.lost')" = 1551 ]
check "bluetooth: more than an answer holds: as many as fit, whole" [ "${#d}" = 40940 ]
check "bluetooth: and where to ask for the rest" [ "$s2" = "$((s + 1551 + 808))" ]
r=$(bt reports "{\"seq\":${s2:-0}}")
check "bluetooth: asked from there: the next, none lost" [ "$(echo "$r" | jsonfilter -e '@.seq') $(echo "$r" | jsonfilter -e '@.lost')" = "$((s2 + 808)) " ]
# Stopped while it listens: the adapter is left as it was found
: > "$BT/fake.log"
kill "$BT_DAEMON"
check "bluetooth: stopped while listening: the scan is switched off first" bt_log '^scan off$'
# (gone, before another takes its name on ubus)
wait "$BT_DAEMON" 2> /dev/null
# One that lets the adapter go 3 s after the last one asked
pirate-bluetooth -d "$BT/hci" -s "$BS" -u "$BT/ubus.sock" -i 3000 > "$BT/daemon2.log" 2>&1 &
BT_DAEMON=$!
: > "$BT/fake.log"
check "bluetooth: started again: listens when asked" bt_state listening
sleep 5
check "bluetooth: nobody asking: the scan is switched off, the adapter let go" sh -c "grep -q '^scan off$' '$BT/fake.log' && grep -q '^close$' '$BT/fake.log'"
check "bluetooth: nobody asking: idle" [ "$(bts '@.state')" = idle ]
# A Bluetooth 5 adapter, as the kernel leaves one: it refuses the scan
# commands every LE adapter has, and takes the extended ones
kill "$BT_FAKE"
: > "$BT/fake.log"
bt_fake -n -x
check "bluetooth: a Bluetooth 5 adapter: it listens" bt_state listening
check "bluetooth: extended: the older commands were tried first, and refused" grep -q '^refused 200b$' "$BT/fake.log"
check "bluetooth: extended: a passive scan, every advertisement wanted" grep -q '^xscan on passive$' "$BT/fake.log"
check "bluetooth: extended: said" [ "$(bts '@.extended') $(bts '@.hci_version')" = "true 9" ]
s=$(bt reports | jsonfilter -e '@.seq')
echo "adv 020106" > "$BT/fifo"
d=$(bt reports "{\"seq\":${s:-0}}" | jsonfilter -e '@.data')
check "bluetooth: extended: an extended advertising report, as the adapter sent it" sh -c "case '$d' in Ig??????Pg0BEwAA/+7dzLuqAQD/f8QAAAAAAAAAAAADAgEG) ;; *) exit 1 ;; esac"
# One from before Bluetooth 4.0: it knows no Low Energy command, and what
# is about is found the older way, by asking. The stand-in's inquiries are
# over in 300 ms and find three devices each: a TV (in the plain form of
# result), a phone (in the form with how strong) and headphones (in the
# form with what a device says of itself: here their name). Asked its
# name the TV tells it; the phone answers no page
kill "$BT_FAKE"
check "bluetooth: (that adapter gone)" bt_is idle
: > "$BT/fake.log"
bt_fake -o
check "bluetooth: an adapter from before Bluetooth 4.0: it searches" bt_state listening
check "bluetooth: the older way: said, with the adapter's version" [ "$(bts '@.classic') $(bts '@.hci_version') [$(bts '@.extended')]" = "true 4 []" ]
check "bluetooth: the older way: an inquiry of 8 x 1.28 s, and no Low Energy command" sh -c "grep -q '^inquiry 8$' '$BT/fake.log' && ! grep -q '^unknown' '$BT/fake.log'"
# Three searches on, each asked about meanwhile
i=0
while [ "$(grep -c '^inquiry over$' "$BT/fake.log")" -lt 3 ] && [ $i -lt 40 ]; do
	bt reports > /dev/null
	sleep 1
	i=$((i + 1))
done
r=$(bt reports)
st=$(bt status)
check "bluetooth: the older way: one search after another" [ "$(grep -c '^inquiry over$' "$BT/fake.log")" -ge 3 ]
check "bluetooth: the older way: how many searches have ended, said" [ "$(echo "$st" | jsonfilter -e '@.searches')" -ge 3 ]
check "bluetooth: the older way: the TV is asked its name, with how it listens for a page and its clock's offset" grep -q '^name 11:22:33:44:55:66 psrm 1 clock 9234$' "$BT/fake.log"
check "bluetooth: the older way: asked once of one that tells, twice running of one that answers no page, never of one that said it" [ "$(grep -c '^name 11:22:33:44:55:66 ' "$BT/fake.log") $(grep -c '^name 21:43:65:87:A9:CB ' "$BT/fake.log") $(grep -c '^name 0F:1E:2D:3C:4B:5A ' "$BT/fake.log")" = "1 2 0" ]
# What the page is handed: the first search's two short results as they
# came (the third is long), then its end, the TV's name cut where it ends,
# and the phone's that never came; then the next search's first byte. The
# pattern is made from tests/fakebt.c: the times in it are not known here
d=$(echo "$r" | jsonfilter -e '@.data')
check "bluetooth: the older way: what was found and told is handed on as it came, a record an event" sh -c "case '$d' in FA??????AgFmVUQzIhEBAAA8BAg0EhQA??????IBy6mHZUMhAQAMAlq8*Bg??????AQAaA??????HAGZVRDMiEUxpdmluZyBSb29tIFRWDA??????BwTLqYdlQyEU*) ;; *) exit 1 ;; esac"
# The phone is asked again five searches after the second time, at the
# seventh, and not in between: eight searches on, three times
i=0
while [ "$(grep -c '^inquiry over$' "$BT/fake.log")" -lt 8 ] && [ $i -lt 40 ]; do
	bt reports > /dev/null
	sleep 1
	i=$((i + 1))
done
check "bluetooth: the older way: one that answers no page is asked again five searches on, one that told it not" [ "$(grep -c '^name 21:43:65:87:A9:CB ' "$BT/fake.log") $(grep -c '^name 11:22:33:44:55:66 ' "$BT/fake.log")" = "3 1" ]
# Nobody asking, with an inquiry out (the stand-in told to take a minute
# over them): it is called off, and the adapter let go
echo slow > "$BT/fifo"
bt_asked '^slow$'
: > "$BT/fake.log"
bt_asked '^inquiry 8$'
sleep 5
check "bluetooth: the older way: nobody asking: the inquiry is called off, the adapter let go" sh -c "grep -q '^inquiry cancel$' '$BT/fake.log' && grep -q '^close$' '$BT/fake.log'"
check "bluetooth: the older way: nobody asking: idle" [ "$(bts '@.state')" = idle ]
# One that answers nothing
kill "$BT_FAKE"
: > "$BT/fake.log"
bt_fake -q
sleep 6
bt reports > /dev/null
check "bluetooth: an adapter that does not answer: said, after 3 s" bt_err "the adapter did not answer (HCI command 0x1001)"
# Unplugged: first the kernel's adapter goes, then the dongle
rm -rf "$BS/class/bluetooth/hci0"
check "bluetooth: unplugged: absent" bt_is absent
rm -rf "$BU"
check "bluetooth: unplugged: nothing more to say" bt_err ""
check "bluetooth: the daemon is still running" kill -0 "$BT_DAEMON"
# An ESP32 board on its own USB (Espressif's 303a) running Pirate Radio's
# firmware: tests/fakebt -b plays it on a pseudo-terminal, which a ttyACM
# port of the stand-in sysfs is. A daemon without -d (and no adapter of the
# kernel's) finds it by asking "hello"
kill "$BT_DAEMON" "$BT_FAKE" 2> /dev/null
wait "$BT_DAEMON" 2> /dev/null
BD="$BT/dev"
BK="$BT/lock"
BE="$BS/bus/usb/devices/1-2"
mkdir -p "$BD" "$BK" "$BE/1-2:1.0" "$BS/class/tty/ttyACM0"
echo 303a > "$BE/idVendor"; echo 1001 > "$BE/idProduct"; echo 0101 > "$BE/bcdDevice"
echo "USB JTAG/serial debug unit" > "$BE/product"; echo Espressif > "$BE/manufacturer"
echo 1 > "$BE/busnum"; echo 5 > "$BE/devnum"
ln -s "$BE/1-2:1.0" "$BS/class/tty/ttyACM0/device"
: > "$BT/fake.log"
fakebt -b "$BD/ttyACM0" -c "$BT/fifo" -n >> "$BT/fake.log" 2>&1 &
BT_FAKE=$!
pirate-bluetooth -s "$BS" -t "$BD" -k "$BK" -u "$BT/ubus.sock" -i 3000 > "$BT/daemon3.log" 2>&1 &
BT_DAEMON=$!
check "bluetooth: a board with Pirate Radio's firmware on its own USB: asked, and found" bt_is idle
check "bluetooth: a board: what it is" [ "$(bts '@.adapter') $(bts '@.board') $(bts '@.firmware') $(bts '@.usb') $(bts '@.address')" = "ttyACM0 esp32c3 0.1.0 303a:1001 34:85:18:A1:B2:C3" ]
check "bluetooth: a board: named as one" [ "$(bts '@.product')" = "ESP32-C3 board, Pirate Radio firmware 0.1.0" ]
check "bluetooth: a board: its port let go once asked" [ ! -e "$BK/LCK..ttyACM0" ]
check "bluetooth: a board: asked what it hears, it listens through it" bt_state listening
check "bluetooth: a board: what it is, then a passive scan, every advertisement wanted" sh -c "grep -q '^version$' '$BT/fake.log' && grep -q '^scan on passive$' '$BT/fake.log'"
check "bluetooth: a board: its port held while it listens, by a lock file of this daemon's" [ "$(tr -d ' ' < "$BK/LCK..ttyACM0")" = "$BT_DAEMON" ]
s=$(bt reports | jsonfilter -e '@.seq')
echo "adv 020106" > "$BT/fifo"
d=$(bt reports "{\"seq\":${s:-0}}" | jsonfilter -e '@.data')
check "bluetooth: a board: what it heard, a record as an adapter's" sh -c "case '$d' in FA??????PgIBAAD/7t3Mu6oDAgEGxA==) ;; *) exit 1 ;; esac"
echo restart > "$BT/fifo"
check "bluetooth: a board that starts again: said" bt_err "the board started again"
check "bluetooth: a board that started again: asked, it listens again" bt_state listening
: > "$BT/fake.log"
sleep 5
st=$(bts '@.state')
check "bluetooth: a board, nobody asking: the scan off, its port and its lock let go" sh -c "grep -q '^scan off$' '$BT/fake.log' && [ ! -e '$BK/LCK..ttyACM0' ] && [ '$st' = idle ]"
# Somebody else holds the port: its lock file names a process that runs
sleep 60 &
BT_HOLD=$!
printf '%10d\n' "$BT_HOLD" > "$BK/LCK..ttyACM0"
bt reports > /dev/null
check "bluetooth: a board whose port somebody else holds: left alone, and said" bt_err "the board's port (ttyACM0) is in use, by process $BT_HOLD"
e=$(PIRATE_LOCK_DIR="$BK" pirate-esp identify "$BD/ttyACM0" 2> /dev/null | jsonfilter -e '@.error')
check "esp: a port somebody else holds is refused (pirate-esp keeps to the same locks)" sh -c "case '$e' in '$BD/ttyACM0 is in use, by '*'process $BT_HOLD'*) ;; *) exit 1 ;; esac"
kill "$BT_HOLD"
rm -f "$BK/LCK..ttyACM0"
# Unplugged; then a board on the same port with another firmware, which
# answers no "hello": asked twice, and left alone from then on
rm -rf "$BS/class/tty/ttyACM0"
check "bluetooth: a board unplugged: absent" bt_is absent
kill "$BT_FAKE"
: > "$BT/fake.log"
fakebt -b "$BD/ttyACM0" -c "$BT/fifo" -n -q >> "$BT/fake.log" 2>&1 &
BT_FAKE=$!
echo 6 > "$BE/devnum"
mkdir -p "$BS/class/tty/ttyACM0"
ln -s "$BE/1-2:1.0" "$BS/class/tty/ttyACM0/device"
check "bluetooth: a board with another firmware: asked, and given up on" sh -c "i=0; while ! grep -q 'not a board with Pirate Radio' '$BT/daemon3.log' && [ \$i -lt 10 ]; do sleep 1; i=\$((i + 1)); done; [ \"\$(grep -c '^hello$' '$BT/fake.log')\" = 2 ]"
sleep 5
check "bluetooth: a board with another firmware: not asked again, and absent" [ "$(grep -c '^hello$' "$BT/fake.log") $(bts '@.state')" = "2 absent" ]
check "bluetooth: a board with another firmware: its port not held" [ ! -e "$BK/LCK..ttyACM0" ]
rm -rf "$BS/class/tty/ttyACM0"
# An M5StickC Plus: its FTDI chip (0403:6001, which says "M5stack") on
# ttyUSB0, laid out as the kernel lays out a USB-to-serial chip's port:
# inside the USB interface, the USB device two folders up (a ttyACM port's
# is one). An FTDI chip that says anything else is not asked
kill "$BT_FAKE"
: > "$BT/fake.log"
BM="$BS/bus/usb/devices/1-3"
mkdir -p "$BM/1-3:1.0/ttyUSB0" "$BS/class/tty/ttyUSB0"
echo 0403 > "$BM/idVendor"; echo 6001 > "$BM/idProduct"; echo 0500 > "$BM/bcdDevice"
echo "FT232R USB UART" > "$BM/product"; echo FTDI > "$BM/manufacturer"
echo 1 > "$BM/busnum"; echo 7 > "$BM/devnum"
ln -s "$BM/1-3:1.0/ttyUSB0" "$BS/class/tty/ttyUSB0/device"
fakebt -b "$BD/ttyUSB0" -c "$BT/fifo" -n >> "$BT/fake.log" 2>&1 &
BT_FAKE=$!
sleep 5
check "bluetooth: an FTDI chip that says nothing of M5Stack: not asked (it may be a GPS's)" [ "$(grep -c '^hello$' "$BT/fake.log") $(bts '@.state')" = "0 absent" ]
echo M5stack > "$BM/product"
check "bluetooth: an M5StickC Plus, on a USB-to-serial chip's port: asked, and found" bt_is idle
check "bluetooth: an M5StickC Plus: what it is" [ "$(bts '@.adapter') $(bts '@.usb')" = "ttyUSB0 0403:6001" ]
check "bluetooth: an M5StickC Plus: asked what it hears, it listens through it" bt_state listening
rm -rf "$BS/class/tty/ttyUSB0"
check "bluetooth: an M5StickC Plus unplugged: absent" bt_is absent
rm -rf "$BM"
check "bluetooth: the daemon is still running, after the boards" kill -0 "$BT_DAEMON"
if [ "$FAIL" != 0 ]; then
	tail -n 30 "$BT/daemon.log" "$BT/daemon2.log" "$BT/daemon3.log" 2> /dev/null | sed 's/^/  pirate-bluetooth: /'
	tail -n 30 "$BT/fake.log" | sed 's/^/  fakebt: /'
	tail -n 10 "$BT/ubusd.log" | sed 's/^/  ubusd: /'
	# (what the older way handed on: all but the long record's filling)
	echo "  the older way's records: $(echo "$d" | sed 's/AAAAAAAAAAAAAAAA*/A../g' | cut -c1-900)"
fi
kill "$BT_DAEMON" "$BT_FAKE" "$BT_UBUSD" 2> /dev/null

echo "# What a page may see without signing in (pirate-public.json)"
PUB=/usr/share/rpcd/acl.d/pirate-public.json
# The objects in it, and each one's methods
pub_objs() { jsonfilter -i "$PUB" -e '@.unauthenticated.read.ubus' | grep -o '"pirate\.[a-z]*":' | tr -d '":'; }
pub_methods() { jsonfilter -i "$PUB" -e "@.unauthenticated.read.ubus[\"$1\"][*]"; }
check "public: ACL is valid JSON, rpcd's unauthenticated group, reading only" sh -c "jsonfilter -i $PUB -e '@.unauthenticated.read' > /dev/null && ! jsonfilter -i $PUB -e '@.unauthenticated.write' > /dev/null && [ \"\$(jsonfilter -i $PUB -e '@.*' | wc -l)\" = 1 ]"
# Every call it lets through, one its page's own ACL has among its
# readings, and in none of the writes
pub_unread=""
for o in $(pub_objs); do
	for m in $(pub_methods "$o"); do
		r=$(for f in /usr/share/rpcd/acl.d/pirate-*.json; do [ "$f" = "$PUB" ] || jsonfilter -i "$f" -e "@.*.read.ubus[\"$o\"][*]"; done)
		w=$(for f in /usr/share/rpcd/acl.d/pirate-*.json; do [ "$f" = "$PUB" ] || jsonfilter -i "$f" -e "@.*.write.ubus[\"$o\"][*]"; done)
		echo "$r" | grep -qx "$m" && ! echo "$w" | grep -qx "$m" || pub_unread="$pub_unread $o.$m"
	done
done
check "public: only what the pages' own ACLs have as readings" [ -z "$pub_unread" ]
# What is private stays out: messages and contacts, files, the network's
# devices, captures and handshakes, SSH and the terminal
pub_private=""
for c in pirate.meshcore.messages pirate.meshcore.poll pirate.meshcore.contacts pirate.meshcore.channels \
	pirate.meshcore.status pirate.meshcore.position pirate.meshcore.settings pirate.meshcore.packets pirate.meshcore.cli_log \
	pirate.router.clients pirate.recon.hosts pirate.phone.files pirate.phone.midi pirate.usb.list \
	pirate.flipper.list pirate.flipper.read pirate.flipper.storage pirate.portapack.list pirate.portapack.read; do
	pub_methods "${c%.*}" | grep -qx "${c##*.}" && pub_private="$pub_private $c"
done
for o in pirate.access pirate.capture pirate.handshake; do pub_objs | grep -qx "$o" && pub_private="$pub_private $o"; done
check "public: nothing private" [ -z "$pub_private" ]
# The page knows the same list (its demo plays rpcd by it, and its pages
# ask for nothing else before a sign-in)
check "public: the page's own list of it is the same" sh -c '
	sed -n "/^[[:space:]]*var PUBLIC_CALLS = {/,/^[[:space:]]*};/p" /www/app.js | sed "1s/.*/{/; \$s/.*/}/" > /tmp/pub-page.json
	for o in $(jsonfilter -i /usr/share/rpcd/acl.d/pirate-public.json -e "@.unauthenticated.read.ubus" | grep -o "\"pirate\.[a-z]*\":" | tr -d "\":") $(grep -o "\"pirate\.[a-z]*\":" /tmp/pub-page.json | tr -d "\":"); do
		a=$(jsonfilter -i /usr/share/rpcd/acl.d/pirate-public.json -e "@.unauthenticated.read.ubus[\"$o\"][*]" | sort | tr "\n" " ")
		b=$(jsonfilter -i /tmp/pub-page.json -e "@[\"$o\"][*]" | sort | tr "\n" " ")
		[ "$a" = "$b" ] || { echo "$o: ACL [$a] page [$b]"; exit 1; }
	done'

echo "# Mayhem Mobile (pirate-mayhem) and the certificate for its port (pirate-cert)"
MM=$T/mayhem
mkdir -p "$MM/bin" "$MM/ctl" "$MM/proc" "$MM/mnt" "$MM/run"
# Stand-ins: the mount table (the card mounted, or not), and uclient-fetch,
# which serves $MM/web by URL. A file named in ctl/fail answers with an error,
# ctl/offline cannot be reached (exit 4, as uclient-fetch's network failure),
# and with ctl/swap the site changes between the first fetch of its list and
# the second.
printf '%s\n' "/dev/mmcblk0p1 $MM/mnt exfat rw 0 0" > "$MM/proc/mounts.card"
: > "$MM/proc/mounts.none"
cat > "$MM/bin/uclient-fetch" <<'EOF'
#!/bin/sh
out=
url=
while [ $# -gt 0 ]; do
	case "$1" in -O) out=$2; shift ;; -T) shift ;; -q) ;; *) url=$1 ;; esac
	shift
done
rel=${url#"$MM_BASE"}
echo "$rel" >> "$MM_CTL/log"
# What the run that asked holds open (its parent's file descriptors)
{ ls "/proc/$PPID/fd" 2> /dev/null | tr '\n' ' '; echo; } >> "$MM_CTL/fds"
[ -e "$MM_CTL/offline" ] && exit 4
[ -n "$rel" ] || rel=index.html
echo "$rel $(ulimit -f)" >> "$MM_CTL/ulimit"
[ "$rel" = "$(cat "$MM_CTL/fail" 2> /dev/null)" ] && exit 8
# (writes past any limit it was given, so that it is the system that ends it)
[ "$rel" = "$(cat "$MM_CTL/toobig" 2> /dev/null)" ] && { head -c 3000000 /dev/zero > "$out"; exit $?; }
if [ "$rel" = precache.json ]; then
	n=$(cat "$MM_CTL/n" 2> /dev/null || echo 0)
	n=$((n + 1))
	echo "$n" > "$MM_CTL/n"
	[ "$n" -ge 2 ] && [ -e "$MM_CTL/swap" ] && rel=precache.alt.json
fi
[ -f "$MM_WEB/$rel" ] || exit 8
cp "$MM_WEB/$rel" "$out"
# After this file: the card is pulled out (the mount table empties), or what is free runs low
[ "$rel" = "$(cat "$MM_CTL/fill" 2> /dev/null)" ] && echo 100 > "$MM_CTL/free-kb"
[ "$rel" = "$(cat "$MM_CTL/pull" 2> /dev/null)" ] && : > "$PIRATE_PROC/mounts"
[ "$rel" = "$(cat "$MM_CTL/open-during" 2> /dev/null)" ] && echo 1 > "$MM_CTL/card-open"
exit 0
EOF
# What a running update looks like to the lock: a process with the tool's name
cat > "$MM/bin/pirate-mayhem-wait" <<'EOF'
#!/bin/sh
sleep 30
EOF
# df, with what is free from ctl/free-kb
cat > "$MM/bin/df" <<'EOF'
#!/bin/sh
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/x 1 0 $(cat "$MM_CTL/free-kb" 2> /dev/null || echo 999999999) 0% /mnt"
EOF
# pirate-usb's card_open: 1 if ctl/card-open says so
cat > "$MM/bin/usb-stub" <<'EOF'
#!/bin/sh
[ "$1" = card_open ] && { cat "$MM_CTL/card-open" 2> /dev/null || echo 0; }
EOF
# sync, which can change a file after it was downloaded and before it is swapped in
cat > "$MM/bin/sync" <<'EOF'
#!/bin/sh
[ -e "$MM_CTL/tamper-new" ] && echo evil >> "$MM_NEW/build/app.js"
exit 0
EOF
chmod 755 "$MM/bin/uclient-fetch" "$MM/bin/pirate-mayhem-wait" "$MM/bin/df" "$MM/bin/usb-stub" "$MM/bin/sync"
# The stand-in for WebUSB the firmware ships (mayhem-usb.js): a file of its own here, so that
# a newer one can be "shipped" by changing it
echo "// the stand-in for WebUSB, version 1" > "$MM/standin.js"
mmenv() {
	env PATH="$MM/bin:$PATH" PIRATE_PROC="$MM/proc" PIRATE_MAYHEM_MOUNT="$MM/mnt" \
		PIRATE_MAYHEM_RUN="$MM/run" PIRATE_MAYHEM_URL=https://example.test/mayhem-mobile/ \
		PIRATE_MAYHEM_MIN_FREE_MB="${MM_MIN_FREE:-1}" PIRATE_MAYHEM_MAX_BYTES="${MM_MAX:-}" PIRATE_MAYHEM_MANIFEST="$MM/flash/manifest" PIRATE_MAYHEM_ETC="$MM/flash" PIRATE_USB="$MM/bin/usb-stub" PIRATE_MAYHEM_STANDIN="$MM/standin.js" MM_BASE=https://example.test/mayhem-mobile/ MM_CTL="$MM/ctl" MM_WEB="$MM/web" MM_NEW="$MM/mnt/mayhem-mobile/new" "$@"
}
# mm: the tool, with the card in (mmn: with no card)
mm() { cp "$MM/proc/mounts.card" "$MM/proc/mounts"; mmenv pirate-mayhem "$@"; }
mmn() { cp "$MM/proc/mounts.none" "$MM/proc/mounts"; mmenv pirate-mayhem "$@"; }
mm_res() { jsonfilter -e '@.result'; }
mm_commit() { jsonfilter -i "$SITE/precache.json" -e '@.commit'; }
mm_reset() { : > "$MM/ctl/log"; rm -f "$MM/ctl/n" "$MM/ctl/swap" "$MM/ctl/fail" "$MM/ctl/offline" "$MM/ctl/pull" "$MM/ctl/fill" "$MM/ctl/toobig" "$MM/ctl/free-kb" "$MM/ctl/ulimit" "$MM/ctl/fds" "$MM/ctl/tamper-new" "$MM/ctl/open-during"; }
# mm_idle: wait for a background run to begin (it fetches: the log) and to end
mm_idle() {
	for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
		[ -s "$MM/ctl/log" ] && break
		sleep 1
	done
	for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
		[ "$(mm status | jsonfilter -e '@.running')" = false ] && break
		sleep 1
	done
}
# mm_list <commit> <the entries of "files">: the site's list of files
mm_list() { printf '{"commit":"%s","files":[%s]}\n' "$1" "$2" > "$MM/web/precache.json"; }
# mm_site <commit> <tag> <the entries of "files"> <version's last number>:
# the site as one deploy leaves it
mm_site() {
	rm -rf "$MM/web"
	mkdir -p "$MM/web/assets" "$MM/web/build"
	echo "<html>$2</html>" > "$MM/web/index.html"
	echo '<head><meta charset="utf-8"></head>' >> "$MM/web/index.html"
	# (over 512 bytes, so that the limits of the files that follow are told apart)
	printf '<!-- %0600d -->\n' 0 >> "$MM/web/index.html"
	echo "// sw $2" > "$MM/web/sw.js"
	echo "{\"a\":\"$2\"}" > "$MM/web/assets/a.json"
	echo "// app $2" > "$MM/web/build/app.js"
	printf '{"version":"0.9.%s","versionCode":1,"commit":"%s","builtAt":"2026-11-29T19:16:42Z"}\n' "$4" "$1" > "$MM/web/version.json"
	mm_list "$1" "$3"
}
FILES='"./","./assets/a.json","./build/app.js","./version.json"'
SITE=$MM/mnt/mayhem-mobile/site

# No card: nothing is fetched, and nothing is written
mm_site aaaa111 one "$FILES" 83
mm_reset
r=$(mmn update)
check "mayhem: no card in: nocard" [ "$(echo "$r" | mm_res)" = nocard ]
check "mayhem: no card in: nothing fetched" [ ! -s "$MM/ctl/log" ]
check "mayhem: no card in: nothing written" [ ! -e "$MM/mnt/mayhem-mobile" ]
r=$(mmn status)
check "mayhem: no card in: status says so" [ "$(echo "$r" | jsonfilter -e '@.card')" = false ]
check "mayhem: no card in: status shows no copy" [ -z "$(echo "$r" | jsonfilter -e '@.copy')" ]
check "mayhem: no card in: start refuses" [ "$(mmn start | jsonfilter -e '@.error')" = "no microSD card is mounted at $MM/mnt" ]
# Not enough room on the card
r=$(MM_MIN_FREE=999999999 mm update)
check "mayhem: a card without room for it: failed" [ "$(echo "$r" | mm_res)" = failed ]
check "mayhem: a card without room for it: says how much room it has" [ -n "$(echo "$r" | jsonfilter -e '@.message' | grep 'MB free')" ]
check "mayhem: a card without room for it: nothing fetched" [ ! -s "$MM/ctl/log" ]

# The first copy
r=$(mm update)
check "mayhem: first copy: updated" [ "$(echo "$r" | mm_res)" = updated ]
check "mayhem: first copy: the start page is saved as index.html" has "$SITE/index.html" "<html>one</html>"
check "mayhem: first copy: every file at its own path" [ -f "$SITE/assets/a.json" -a -f "$SITE/build/app.js" -a -f "$SITE/version.json" ]
check "mayhem: first copy: the service worker, which the list leaves out, and the list itself" [ -f "$SITE/sw.js" -a -f "$SITE/precache.json" ]
check "mayhem: first copy: no staging or old copy left" [ ! -e "$MM/mnt/mayhem-mobile/new" -a ! -e "$MM/mnt/mayhem-mobile/old" ]
check "mayhem: first copy: nothing is running, and the progress is put away" [ "$(mm status | jsonfilter -e '@.running')" = false -a ! -e "$MM/run/progress" ]
mm status > "$MM/status.json"
check "mayhem: status: the card" [ "$(jsonfilter -i "$MM/status.json" -e '@.card')" = true ]
check "mayhem: status: the copy's version" [ "$(jsonfilter -i "$MM/status.json" -e '@.copy.version')" = 0.9.83 ]
check "mayhem: status: the copy's commit" [ "$(jsonfilter -i "$MM/status.json" -e '@.copy.commit')" = aaaa111 ]
check "mayhem: status: when the copy was built" [ "$(jsonfilter -i "$MM/status.json" -e '@.copy.built_at')" = 2026-11-29T19:16:42Z ]
check "mayhem: status: when it was saved" [ "$(jsonfilter -i "$MM/status.json" -e '@.copy.saved_at')" -gt 1700000000 ]
# index, assets, build, version, sw.js, precache.json, and the stand-in for WebUSB
check "mayhem: status: seven files" [ "$(jsonfilter -i "$MM/status.json" -e '@.copy.files')" = 7 ]
mm_bytes=0
for f in index.html sw.js assets/a.json build/app.js version.json precache.json mayhem-usb.js; do
	mm_bytes=$((mm_bytes + $(wc -c < "$SITE/$f")))
done
check "mayhem: status: the bytes of them all" [ "$(jsonfilter -i "$MM/status.json" -e '@.copy.bytes')" = "$mm_bytes" ]
check "mayhem: status: not running" [ "$(jsonfilter -i "$MM/status.json" -e '@.running')" = false ]
check "mayhem: status: the last check updated it" [ "$(jsonfilter -i "$MM/status.json" -e '@.last.result')" = updated ]
check "mayhem: status: the last check has a time" [ "$(jsonfilter -i "$MM/status.json" -e '@.last.at')" -gt 1700000000 ]
check "mayhem: status: where it is served" [ "$(jsonfilter -i "$MM/status.json" -e '@.served.port')" = 8443 -a "$(jsonfilter -i "$MM/status.json" -e '@.served.path')" = /mayhem-mobile/ ]
check "mayhem: the card holds only the copy and the last check" [ "$(ls "$MM/mnt/mayhem-mobile" | tr '\n' ' ')" = "last-check.json site " ]

# The copy is checked against a list of its files kept on the flash, and served (by the
# link in the web server's root) only while it matches
check "mayhem: verify: the list is on the flash, not on the card" [ -s "$MM/flash/manifest" -a ! -e "$SITE/manifest" ]
check "mayhem: verify: it has every file of the copy and its note" [ "$(wc -l < "$MM/flash/manifest")" = 8 ]
check "mayhem: verify: with each file's md5sum and relative path" grep -q "^$(md5sum < "$SITE/index.html" | cut -d' ' -f1)[ ][ *]./index.html$" "$MM/flash/manifest"
check "mayhem: verify: the link the web server serves the copy by is in place" [ -e "$MM/run/www/mayhem-mobile/index.html" ]
check "mayhem: verify: status: the copy is verified" [ "$(mm status | jsonfilter -e '@.copy.verified')" = true ]
# The stand-in for WebUSB is in the copy: the file, a script tag for it right after <head>, and
# a line in the list the service worker keeps; and the list on the flash is of the files as they are now
check "mayhem: stand-in: the file is in the copy" cmp -s "$MM/standin.js" "$SITE/mayhem-usb.js"
check "mayhem: stand-in: the start page loads it, right after <head>" grep -q '^<head><script src="./mayhem-usb.js"></script><meta charset="utf-8"></head>$' "$SITE/index.html"
check "mayhem: stand-in: once" [ "$(grep -c 'mayhem-usb.js' "$SITE/index.html")" = 1 ]
check "mayhem: stand-in: the rest of the start page is as it was" has "$SITE/index.html" "<html>one</html>"
check "mayhem: stand-in: the site's list names it" [ "$(jsonfilter -i "$SITE/precache.json" -e '@.files[*]' | grep -cx './mayhem-usb.js')" = 1 ]
check "mayhem: stand-in: and what it listed before, and its commit" [ "$(jsonfilter -i "$SITE/precache.json" -e '@.files[*]' | wc -l)" = 5 -a "$(mm_commit)" = aaaa111 ]
check "mayhem: stand-in: the list on the flash has the start page as injected" grep -q "^$(md5sum < "$SITE/index.html" | cut -d' ' -f1)[ ][ *]./index.html$" "$MM/flash/manifest"
check "mayhem: stand-in: the list has the site's list as changed" grep -q "^$(md5sum < "$SITE/precache.json" | cut -d' ' -f1)[ ][ *]./precache.json$" "$MM/flash/manifest"
check "mayhem: stand-in: the list has the stand-in" grep -q "^$(md5sum < "$SITE/mayhem-usb.js" | cut -d' ' -f1)[ ][ *]./mayhem-usb.js$" "$MM/flash/manifest"
check "mayhem: stand-in: every file of the copy matches the list" sh -c "cd '$SITE' && md5sum -c '$MM/flash/manifest' > /dev/null 2>&1"
check "mayhem: stand-in: the site's own file was not changed" has "$MM/web/index.html" "^<head><meta"
check "mayhem: status: a card not shared without a password is not reported" [ "$(mm status | jsonfilter -e '@.card_shared_open')" = false ]
echo 1 > "$MM/ctl/card-open"
check "mayhem: status: a card shared with no share password is reported" [ "$(mm status | jsonfilter -e '@.card_shared_open')" = true ]
rm -f "$MM/ctl/card-open"

# Which radio the copy is set to (/etc/pirate-mayhem/radio, read by pirate-websdr)
rm -f "$MM/flash/radio"
mm status > "$MM/status.json"
check "mayhem: radio: none set: status says null (either)" sh -c "tr -d ' \t\n' < '$MM/status.json' | grep -q '\"radio\":null'"
check "mayhem: radio: set_radio hackrf succeeds" mm set_radio hackrf
check "mayhem: radio: the file is hackrf and a newline" [ "$(cat "$MM/flash/radio")" = hackrf -a "$(wc -l < "$MM/flash/radio")" = 1 ]
check "mayhem: radio: status says hackrf" [ "$(mm status | jsonfilter -e '@.radio')" = hackrf ]
mm set_radio rtlsdr > "$MM/radio.out"
check "mayhem: radio: rtlsdr replaces hackrf, and the answer says so" [ "$(cat "$MM/flash/radio")" = rtlsdr -a "$(jsonfilter -i "$MM/radio.out" -e '@.radio')" = rtlsdr ]
check "mayhem: radio: status says rtlsdr" [ "$(mm status | jsonfilter -e '@.radio')" = rtlsdr ]
check "mayhem: radio: written whole, no temporary file left" [ -z "$(find "$MM/flash" -name 'radio.tmp*')" ]
for bad in sdrplay HACKRF "hackrf " "hackrf
rtlsdr" "../x" airspy; do
	mm set_radio "$bad" > "$MM/radio.out"
	rc=$?
	check "mayhem: radio: $(printf '%s' "$bad" | tr '\n' ' '): refused, exit 2, an error, and the setting as it was" [ "$rc" = 2 -a -n "$(jsonfilter -i "$MM/radio.out" -e '@.error')" -a "$(cat "$MM/flash/radio")" = rtlsdr ]
done
echo evil > "$MM/flash/radio"
check "mayhem: radio: a file with something else in it is no radio (status null)" [ -z "$(mm status | jsonfilter -e '@.radio')" ]
mm set_radio "" > "$MM/radio.out"
check "mayhem: radio: empty removes the file (either radio)" [ ! -e "$MM/flash/radio" -a "$(jsonfilter -i "$MM/radio.out" -e '@.radio' | wc -c)" -le 1 ]
check "mayhem: radio: empty with no file is fine" mm set_radio ""
mmenv env PIRATE_MAYHEM_ETC="$MM/etc-new/pirate-mayhem" pirate-mayhem set_radio hackrf
check "mayhem: radio: the directory is made if there is none" [ "$(cat "$MM/etc-new/pirate-mayhem/radio" 2> /dev/null)" = hackrf ]
printf '%s\n' hackrf > "$MM/flash/radio"
mm set_radio > /dev/null 2>&1
rc=$?
check "mayhem: radio: set_radio with no argument is refused (usage), not read as empty" [ "$rc" = 2 -a "$(cat "$MM/flash/radio")" = hackrf ]
# The rpcd method over it
RM=/usr/libexec/rpcd/pirate.mayhem
echo '{"radio":"rtlsdr"}' | mmenv sh "$RM" call set_radio > "$MM/radio.out"
check "mayhem: rpcd: set_radio rtlsdr: set, and answered" [ "$(cat "$MM/flash/radio")" = rtlsdr -a "$(jsonfilter -i "$MM/radio.out" -e '@.radio')" = rtlsdr ]
echo '{"radio":"hackrf"}' | mmenv sh "$RM" call set_radio > /dev/null
check "mayhem: rpcd: set_radio hackrf" [ "$(cat "$MM/flash/radio")" = hackrf ]
echo '{"radio":"airspy"}' | mmenv sh "$RM" call set_radio > "$MM/radio.out"
check "mayhem: rpcd: an invalid radio: an error, the setting as it was" [ -n "$(jsonfilter -i "$MM/radio.out" -e '@.error')" -a "$(cat "$MM/flash/radio")" = hackrf ]
echo '{"radio":"hackrf; touch '"$MM"'/injected"}' | mmenv sh "$RM" call set_radio > /dev/null
check "mayhem: rpcd: nothing is run from the value" [ ! -e "$MM/injected" -a "$(cat "$MM/flash/radio")" = hackrf ]
echo '{}' | mmenv sh "$RM" call set_radio > "$MM/radio.out"
check "mayhem: rpcd: no radio given: an error, not the same as empty" [ -n "$(jsonfilter -i "$MM/radio.out" -e '@.error')" -a "$(cat "$MM/flash/radio")" = hackrf ]
echo '{"radio":""}' | mmenv sh "$RM" call set_radio > /dev/null
check "mayhem: rpcd: empty: the setting goes (either radio)" [ ! -e "$MM/flash/radio" ]
mmn verify
check "mayhem: verify: with no card, the link is taken away" [ ! -e "$MM/run/www/mayhem-mobile" ]
mm verify
check "mayhem: verify: with the card back and the copy matching, it is made again" [ -e "$MM/run/www/mayhem-mobile/index.html" ]
mm_app_sum=$(md5sum < "$SITE/build/app.js")
mm_tree=$(cd "$SITE" && find . -type f ! -name .pirate-mayhem | sort | xargs md5sum)
# Each damage takes the link down at once (and a repair is tried, which fails here: no
# connection); the next check, with a connection, fetches the copy again
mm_tamper() {
	mm_reset
	: > "$MM/ctl/offline"
	eval "$2"
	mm verify
	# (The repair it starts: wait for it to begin, and to end. Not a fixed time.)
	for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
		[ -s "$MM/ctl/log" ] && break
		sleep 1
	done
	for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
		[ "$(mm status | jsonfilter -e '@.running')" = false ] && break
		sleep 1
	done
	check "mayhem: verify: $1: the link is taken down" [ ! -e "$MM/run/www/mayhem-mobile" ]
	mm_status=$(mm status)
	check "mayhem: verify: $1: status says the copy is not verified" [ "$(echo "$mm_status" | jsonfilter -e '@.copy.verified')" = false ]
	check "mayhem: verify: $1: and why" [ -n "$(echo "$mm_status" | jsonfilter -e '@.copy.verify_message')" ]
	check "mayhem: verify: $1: a repair was tried at once" [ -s "$MM/ctl/log" ]
	mm_reset
	mm check
	check "mayhem: verify: $1: the next check puts the copy right" [ "$(cd "$SITE" && find . -type f ! -name .pirate-mayhem | sort | xargs md5sum)" = "$mm_tree" ]
	check "mayhem: verify: $1: and the link is back" [ -e "$MM/run/www/mayhem-mobile/index.html" ]
	check "mayhem: verify: $1: verified again" [ "$(mm status | jsonfilter -e '@.copy.verified')" = true ]
}
mm_tamper "a file changed" 'echo evil >> "$SITE/build/app.js"'
mm_tamper "a file deleted" 'rm "$SITE/assets/a.json"'
mm_tamper "a file added" 'echo x > "$SITE/extra.txt"'
mm_tamper "no list (a copy from before there was one)" 'rm -f "$MM/flash/manifest"'
check "mayhem: verify: the list is written again with the repair" [ "$(wc -l < "$MM/flash/manifest")" = 8 ]

# The copy is served only while nobody but the owner can write the card over the network:
# not shared, or shared with a share password. What is on the card is served as it is when
# asked, so a check at one moment is not enough.
mm_reset
echo 1 > "$MM/ctl/card-open"
mm verify
sleep 1
check "mayhem: served only if the card is not open to writing: the link is taken down" [ ! -e "$MM/run/www/mayhem-mobile" ]
mm_status=$(mm status)
check "mayhem: ...status: not served" [ "$(echo "$mm_status" | jsonfilter -e '@.copy.served')" = false ]
check "mayhem: ...and why" [ "$(echo "$mm_status" | jsonfilter -e '@.copy.not_served_reason')" = card_shared_open ]
check "mayhem: ...with the reason in words" [ -n "$(echo "$mm_status" | jsonfilter -e '@.copy.verify_message' | grep 'share password')" ]
check "mayhem: ...and it is not fetched again for that" [ ! -s "$MM/ctl/log" ]
rm -f "$MM/ctl/card-open"
mm verify
check "mayhem: ...a share password set (or sharing turned off): the link is made again" [ -e "$MM/run/www/mayhem-mobile/index.html" ]
check "mayhem: ...status: served" [ "$(mm status | jsonfilter -e '@.copy.served')" = true ]
# A sharing change while a run holds the lock still takes the link down (always safe)
( exec 9> "$MM/run/lock"; flock 9; exec sleep 30 ) &
mm_hold=$!
sleep 1
echo 1 > "$MM/ctl/card-open"
mm verify
check "mayhem: a look while a run holds the lock: the card open takes the link down all the same" [ ! -e "$MM/run/www/mayhem-mobile" ]
check "mayhem: ...and says why" [ "$(mm status | jsonfilter -e '@.copy.not_served_reason')" = card_shared_open ]
kill "$mm_hold" 2> /dev/null
wait "$mm_hold" 2> /dev/null
rm -f "$MM/ctl/card-open"
mm verify
check "mayhem: ...and with the run gone and the card closed, the link is made again" [ -e "$MM/run/www/mayhem-mobile/index.html" ]
# A download made with the card open to writing is not listed, so not served: someone could
# have written a file while it was fetched, or before it was hashed. It is downloaded again
# when the card is closed.
echo 1 > "$MM/ctl/card-open"
mm_site aaaa222 openup "$FILES" 84
mm_reset
r=$(mm update)
check "mayhem: an update with the card open: saved" [ "$(echo "$r" | mm_res)" = updated ]
check "mayhem: ...and not served" [ ! -e "$MM/run/www/mayhem-mobile" ]
check "mayhem: ...and no list is written for it (it is unverified)" [ ! -e "$MM/flash/manifest" ]
rm -f "$MM/ctl/card-open"
mm_reset
mm verify
mm_idle
check "mayhem: ...the card closed: it is downloaded again" [ -s "$MM/ctl/log" ]
check "mayhem: ...and then listed, and served" [ -s "$MM/flash/manifest" -a -e "$MM/run/www/mayhem-mobile/index.html" ]
# The card opens while an update runs (and is open at its end): no list either, and the link
# is looked at after the run, so it is down
mm_site aaaa444 during "$FILES" 86
mm_reset
echo sw.js > "$MM/ctl/open-during"
r=$(mm update)
check "mayhem: the card opened during an update: saved" [ "$(echo "$r" | mm_res)" = updated ]
check "mayhem: ...no list written, and not served" [ ! -e "$MM/flash/manifest" -a ! -e "$MM/run/www/mayhem-mobile" ]
rm -f "$MM/ctl/card-open"
mm_reset
mm verify
mm_idle
check "mayhem: ...the card closed: downloaded again, listed and served" [ -s "$MM/flash/manifest" -a -e "$MM/run/www/mayhem-mobile/index.html" ]
# The card opens during a run that finds nothing new: the link is looked at at its end all the same
mm_reset
echo precache.json > "$MM/ctl/open-during"
r=$(mm update)
check "mayhem: the card opened during a run with nothing new: current" [ "$(echo "$r" | mm_res)" = current ]
check "mayhem: ...and the link is down at its end" [ ! -e "$MM/run/www/mayhem-mobile" ]
rm -f "$MM/ctl/card-open"
mm_reset
mm verify
check "mayhem: ...served again when the card is closed (nothing to download: the copy matches its list)" [ -e "$MM/run/www/mayhem-mobile/index.html" ]
# The list is of what was downloaded, not of what is on the card after the swap: a file
# changed in between is not served (and is fetched again by the next check)
mm_site aaaa333 racy "$FILES" 85
mm_reset
: > "$MM/ctl/tamper-new"
r=$(mm update)
rm -f "$MM/ctl/tamper-new"
check "mayhem: a file changed between its download and the swap: saved" [ "$(echo "$r" | mm_res)" = updated ]
check "mayhem: ...the list has the hash of what was downloaded" grep -q "^$(md5sum < "$MM/web/build/app.js" | cut -d' ' -f1)[ ][ *]./build/app.js$" "$MM/flash/manifest"
check "mayhem: ...and the copy is not served" [ ! -e "$MM/run/www/mayhem-mobile" ]
check "mayhem: ...and said not to match" [ "$(mm status | jsonfilter -e '@.copy.verified')" = false ]
mm_reset
mm check
check "mayhem: ...the next check fetches it again, and it is served" [ -e "$MM/run/www/mayhem-mobile/index.html" -a "$(mm status | jsonfilter -e '@.copy.verified')" = true ]
mm_site aaaa111 one "$FILES" 83
mm_reset
mm update > /dev/null

# The same commit: nothing to fetch but the list
mm_reset
r=$(mm update)
check "mayhem: same commit: current" [ "$(echo "$r" | mm_res)" = current ]
check "mayhem: same commit: only the list was fetched" [ "$(wc -l < "$MM/ctl/log")" = 1 ]
mm_reset
r=$(mm update --force)
check "mayhem: --force: updated" [ "$(echo "$r" | mm_res)" = updated ]
check "mayhem: --force: fetched the files again" [ "$(wc -l < "$MM/ctl/log")" -gt 4 ]
# A copy that was not saved whole is fetched again, though the commit is the same
rm -f "$SITE/.pirate-mayhem"
mm_reset
check "mayhem: a copy without its note is fetched again" [ "$(mm update | mm_res)" = updated ]

# A newer stand-in for WebUSB, shipped later (a package or firmware update), is put in the copy there
# is by check, with no download of the site, and the list on the flash is made to match
echo "// the stand-in for WebUSB, version 2" > "$MM/standin.js"
mm_reset
mm check
check "mayhem: a newer stand-in: check puts it in the copy" cmp -s "$MM/standin.js" "$SITE/mayhem-usb.js"
check "mayhem: ...without fetching the site again" [ ! -s "$MM/ctl/log" ]
check "mayhem: ...the list on the flash has it" grep -q "^$(md5sum < "$SITE/mayhem-usb.js" | cut -d' ' -f1)[ ][ *]./mayhem-usb.js$" "$MM/flash/manifest"
check "mayhem: ...the copy still verifies, and is served" [ "$(mm status | jsonfilter -e '@.copy.verified')" = true -a -e "$MM/run/www/mayhem-mobile/index.html" ]
check "mayhem: ...the start page loads it once, and the list names it once" [ "$(grep -c 'mayhem-usb.js' "$SITE/index.html")" = 1 -a "$(jsonfilter -i "$SITE/precache.json" -e '@.files[*]' | grep -cx './mayhem-usb.js')" = 1 ]
check "mayhem: ...nothing else was left on the card" [ "$(ls "$MM/mnt/mayhem-mobile" | tr '
' ' ')" = "last-check.json site " ]
mm_bytes=0
for f in index.html sw.js assets/a.json build/app.js version.json precache.json mayhem-usb.js; do
	mm_bytes=$((mm_bytes + $(wc -c < "$SITE/$f")))
done
check "mayhem: ...the note's counts are of the files as they are" [ "$(mm status | jsonfilter -e '@.copy.files')" = 7 -a "$(mm status | jsonfilter -e '@.copy.bytes')" = "$mm_bytes" ]
check "mayhem: ...and the commit is as it was" [ "$(mm_commit)" = aaaa111 ]
# The same by start, which also runs an update in the background (that fetches only the list: nothing is new)
echo "// the stand-in for WebUSB, version 3" > "$MM/standin.js"
mm_reset
mm start > /dev/null
check "mayhem: a newer stand-in: start puts it in the copy" cmp -s "$MM/standin.js" "$SITE/mayhem-usb.js"
mm_idle
check "mayhem: ...and the update it started fetched only the list" [ "$(wc -l < "$MM/ctl/log")" = 1 ]
check "mayhem: ...and the copy is verified and served" [ "$(mm status | jsonfilter -e '@.copy.verified')" = true -a -e "$MM/run/www/mayhem-mobile/index.html" ]
# A stand-in that is not the one shipped (the copy was changed, or is older than the firmware) with the card
# open to writing: the copy is not touched, and is not served
echo 1 > "$MM/ctl/card-open"
echo "// the stand-in for WebUSB, version 4" > "$MM/standin.js"
mm_reset
mm check
check "mayhem: a newer stand-in with the card open to writing: the copy is not touched" [ "$(sed -n 1p "$SITE/mayhem-usb.js")" = "// the stand-in for WebUSB, version 3" ]
rm -f "$MM/ctl/card-open"
mm check
check "mayhem: ...the card closed: it goes in at the next check" cmp -s "$MM/standin.js" "$SITE/mayhem-usb.js"
check "mayhem: ...and the copy is served" [ "$(mm status | jsonfilter -e '@.copy.verified')" = true ]
# A start page that has the script tag already is left as it is (once, and the list not doubled)
mm_site aaaa555 tagged "$FILES" 88
printf '<html>tagged</html>
<head><script src="./mayhem-usb.js"></script></head>
' > "$MM/web/index.html"
mm_reset
r=$(mm update)
check "mayhem: a start page with the tag already: updated" [ "$(echo "$r" | mm_res)" = updated ]
check "mayhem: ...it is there once" [ "$(grep -c 'mayhem-usb.js' "$SITE/index.html")" = 1 ]
check "mayhem: ...and as the site had it" cmp -s "$MM/web/index.html" "$SITE/index.html"
check "mayhem: ...the stand-in is in the copy, and the copy verifies" [ -f "$SITE/mayhem-usb.js" -a "$(mm status | jsonfilter -e '@.copy.verified')" = true ]
# Run again over the same site (forced): the same copy, the tag still once
mm_reset
mm update --force > /dev/null
check "mayhem: run twice: the tag is still once, and the list names it once" [ "$(grep -c 'mayhem-usb.js' "$SITE/index.html")" = 1 -a "$(jsonfilter -i "$SITE/precache.json" -e '@.files[*]' | grep -cx './mayhem-usb.js')" = 1 ]
mm_site aaaa111 one "$FILES" 83
mm_reset
mm update > /dev/null
# A start page with no <head> fails the update, and the live copy stays as it was
mm_tree=$(cd "$SITE" && find . -type f | sort | xargs md5sum)
mm_site aaaa666 nohead "$FILES" 89
echo "<html>nohead</html>" > "$MM/web/index.html"
mm_reset
r=$(mm update)
check "mayhem: a start page with no <head>: failed" [ "$(echo "$r" | mm_res)" = failed ]
check "mayhem: ...saying why" [ -n "$(echo "$r" | jsonfilter -e '@.message' | grep '<head>')" ]
check "mayhem: ...the live copy is as it was" [ "$(cd "$SITE" && find . -type f | sort | xargs md5sum)" = "$mm_tree" ]
check "mayhem: ...and still served, with no staging left" [ -e "$MM/run/www/mayhem-mobile/index.html" -a ! -e "$MM/mnt/mayhem-mobile/new" ]
# No stand-in on this firmware: no copy is saved without it
mm_site aaaa777 nostandin "$FILES" 90
mm_reset
cp "$MM/proc/mounts.card" "$MM/proc/mounts"
r=$(mmenv env PIRATE_MAYHEM_STANDIN="$MM/none.js" pirate-mayhem update)
check "mayhem: no stand-in to put in: failed, and the live copy is as it was" [ "$(echo "$r" | mm_res)" = failed -a "$(cd "$SITE" && find . -type f | sort | xargs md5sum)" = "$mm_tree" ]
mm_site aaaa111 one "$FILES" 83
mm_reset
mm update > /dev/null

# A new commit: swapped in whole, the old copy gone
mm_site bbbb222 two '"./","./build/app.js","./version.json","./assets/b.json","./index.html"' 84
echo '{"b":1}' > "$MM/web/assets/b.json"
mm_reset
r=$(mm update)
check "mayhem: new commit: updated" [ "$(echo "$r" | mm_res)" = updated ]
check "mayhem: new commit: the new files are in" has "$SITE/index.html" "<html>two</html>"
check "mayhem: new commit: and a file it added" [ -f "$SITE/assets/b.json" ]
check "mayhem: new commit: a file it dropped is gone" [ ! -e "$SITE/assets/a.json" ]
check "mayhem: new commit: the start page, listed as ./ and ./index.html, was fetched once" [ "$(grep -c '^index.html$' "$MM/ctl/log")" = 1 -a "$(grep -c '^$' "$MM/ctl/log")" = 0 ]
check "mayhem: new commit: no old copy, no staging" [ ! -e "$MM/mnt/mayhem-mobile/old" -a ! -e "$MM/mnt/mayhem-mobile/new" ]
check "mayhem: new commit: status shows it" [ "$(mm status | jsonfilter -e '@.copy.version')" = 0.9.84 ]

# One file failing: the old copy stays, no staging is left
mm_site cccc333 three "$FILES" 85
mm_reset
echo build/app.js > "$MM/ctl/fail"
r=$(mm update)
check "mayhem: a file failing: failed" [ "$(echo "$r" | mm_res)" = failed ]
check "mayhem: a file failing: names it" [ "$(echo "$r" | jsonfilter -e '@.message')" = "could not fetch build/app.js" ]
check "mayhem: a file failing: the old copy is as it was" has "$SITE/index.html" "<html>two</html>"
check "mayhem: a file failing: and still the old commit" [ "$(mm_commit)" = bbbb222 ]
check "mayhem: a file failing: no staging left" [ ! -e "$MM/mnt/mayhem-mobile/new" ]
check "mayhem: a file failing: the last check says so" [ "$(mm status | jsonfilter -e '@.last.result')" = failed ]
# The site changing while its files are fetched
mm_reset
echo '{"commit":"dddd444","files":["./"]}' > "$MM/web/precache.alt.json"
: > "$MM/ctl/swap"
r=$(mm update)
check "mayhem: the site changing meanwhile: failed" [ "$(echo "$r" | mm_res)" = failed ]
check "mayhem: the site changing meanwhile: the old copy stays" [ "$(mm_commit)" = bbbb222 -a ! -e "$MM/mnt/mayhem-mobile/new" ]

# A list that can't be trusted: refused, and nothing is written
mm_bad() {
	mm_site "$2" bad "$3" 99
	mm_reset
	r=$(mm update)
	bad_ok=0
	if echo "$r" | jsonfilter -e '@.message' | grep -q refused &&
		[ "$(wc -l < "$MM/ctl/log")" = 1 ] &&
		[ "$(ls "$MM/mnt/mayhem-mobile" | tr '\n' ' ')" = "last-check.json site " ] &&
		[ "$(mm_commit)" = bbbb222 ]; then
		bad_ok=1
	fi
	check "mayhem: a list refused: $1, and nothing written" [ "$bad_ok" = 1 ]
}
mm_bad "a path going up (../)" eeee555 '"./","./../x.js"'
mm_bad "a path in the middle going up (./a/../b)" eeee555 '"./","./a/../b.js"'
mm_bad "an absolute path" eeee555 '"./","/etc/passwd"'
mm_bad "a URL" eeee555 '"./","https://example.test/x.js"'
mm_bad "a dot segment (./a/./b)" eeee555 '"./","./a/./b.js"'
mm_bad "a hidden file" eeee555 '"./","./.x"'
mm_bad "a hidden folder" eeee555 '"./","./a/.b/c.js"'
mm_bad "a space in a name" eeee555 '"./","./a b.js"'
mm_bad "a backslash" eeee555 '"./","./a\\b.js"'
mm_bad "no start page" eeee555 '"./a.js"'
mm_bad "no files" eeee555 ''
mm_bad "a commit that is not hex" "../x" '"./"'
mm_bad "a commit that is too short" abc '"./"'
mm_bad "a commit of two lines, the first of them hex" 'abcd\nzz' '"./"'
mm_bad "more than 500 files" eeee555 "\"./\",$(awk 'BEGIN { for (i = 1; i <= 500; i++) printf "%s\"./f%d.js\"", (i > 1 ? "," : ""), i }')"

# Not reachable at all: offline, and check says so by its exit code, quietly
mm_site ffff666 six "$FILES" 86
mm_reset
: > "$MM/ctl/offline"
r=$(mm update)
check "mayhem: no connection: offline" [ "$(echo "$r" | mm_res)" = offline ]
check "mayhem: no connection: the old copy stays" [ "$(mm_commit)" = bbbb222 ]
check "mayhem: no connection: the last check says so" [ "$(mm status | jsonfilter -e '@.last.result')" = offline ]
mm check > "$MM/check.out"
rc=$?
check "mayhem: check with no connection: quiet" [ ! -s "$MM/check.out" ]
check "mayhem: check with no connection: exits 3" [ "$rc" = 3 ]
mm_reset

# check: an update with no output, not repeated within 10 minutes of one that worked
mm check > "$MM/check.out"
check "mayhem: check: quiet" [ ! -s "$MM/check.out" ]
check "mayhem: check: and the copy is new" [ "$(mm_commit)" = ffff666 ]
: > "$MM/ctl/log"
mm check
check "mayhem: check: not repeated within 10 minutes of one that worked" [ ! -s "$MM/ctl/log" ]
check "mayhem: update is never skipped like that" [ "$(mm update | mm_res)" = current ]
sed 's/"at": *[0-9]*/"at": 1700000000/' "$MM/mnt/mayhem-mobile/last-check.json" > "$MM/last.tmp"
cp "$MM/last.tmp" "$MM/mnt/mayhem-mobile/last-check.json"
: > "$MM/ctl/log"
mm check
check "mayhem: check: made again after that" [ -s "$MM/ctl/log" ]

# Limits before anything is written: the list is fetched under a 256 KB cap, and each
# file under what is left of the 64 MB (ulimit -f counts 512-byte blocks); a file the
# system killed for writing too much is said to be too big
mm_site 55556666 limits "$FILES" 90
mm_reset
mm update > /dev/null
check "mayhem: limits: the list is fetched with at most 256 KB" [ "$(sed -n 1p "$MM/ctl/ulimit")" = "precache.json 513" ]
check "mayhem: limits: the first file with at most the whole 64 MB" [ "$(sed -n 2p "$MM/ctl/ulimit")" = "index.html 131073" ]
check "mayhem: limits: the next with less (what is left)" [ "$(sed -n 3p "$MM/ctl/ulimit" | cut -d' ' -f2)" -lt 131073 ]
mm_site 66667777 big "$FILES" 91
mm_reset
echo build/app.js > "$MM/ctl/toobig"
r=$(MM_MAX=1048576 mm update)
check "mayhem: a file killed for writing too much: failed" [ "$(echo "$r" | mm_res)" = failed ]
check "mayhem: a file killed for writing too much: said to be too big" [ -n "$(echo "$r" | jsonfilter -e '@.message' | grep 'build/app.js is bigger')" ]
# A card pulled out in the middle: nothing is fetched after that, nothing made, nothing recorded
mm_site 88889999 pulled "$FILES" 92
mm_reset
echo build/app.js > "$MM/ctl/pull"
mm_live=$(mm_commit)
mm_sum=$(md5sum < "$MM/mnt/mayhem-mobile/last-check.json")
r=$(mm update)
check "mayhem: a card pulled out mid-update: failed" [ "$(echo "$r" | mm_res)" = failed ]
check "mayhem: a card pulled out mid-update: says so" [ -n "$(echo "$r" | jsonfilter -e '@.message' | grep 'taken out')" ]
check "mayhem: a card pulled out mid-update: no file fetched after it" [ -z "$(grep -e '^sw.js' -e '^version.json' "$MM/ctl/log")" ]
check "mayhem: a card pulled out mid-update: the list not fetched again" [ "$(grep -c '^precache.json' "$MM/ctl/log")" = 1 ]
check "mayhem: a card pulled out mid-update: nothing written after it" [ ! -e "$MM/mnt/mayhem-mobile/new/sw.js" ]
check "mayhem: a card pulled out mid-update: not recorded on what is no longer the card" [ "$(md5sum < "$MM/mnt/mayhem-mobile/last-check.json")" = "$mm_sum" ]
check "mayhem: a card pulled out mid-update: the copy is as it was" [ "$(mm_commit)" = "$mm_live" ]
# Free space is looked at before each file, not only at the start
mm_site 99990000 full "$FILES" 93
mm_reset
echo build/app.js > "$MM/ctl/fill"
r=$(mm update)
check "mayhem: the card filling up mid-update: failed, saying so" [ "$(echo "$r" | mm_res)" = failed -a -n "$(echo "$r" | jsonfilter -e '@.message' | grep 'card is full')" ]
check "mayhem: the card filling up mid-update: no file fetched after it" [ -z "$(grep -e '^sw.js' -e '^version.json' "$MM/ctl/log")" ]
check "mayhem: the card filling up mid-update: the staging is gone" [ ! -e "$MM/mnt/mayhem-mobile/new" ]
mm_site ffff666 six "$FILES" 86
mm_reset
mm update > /dev/null

# One at a time: a lock held by a live update (flock: a process that dies lets go of it)
mkdir -p "$MM/run"
( exec 9> "$MM/run/lock"; flock 9; exec sleep 30 ) &
mm_pid=$!
sleep 1
echo "2 5" > "$MM/run/progress"
mm_reset
mm status > "$MM/status.json"
check "mayhem: an update running: status says so" [ "$(jsonfilter -i "$MM/status.json" -e '@.running')" = true ]
check "mayhem: an update running: and how far it is" [ "$(jsonfilter -i "$MM/status.json" -e '@.progress.done')" = 2 -a "$(jsonfilter -i "$MM/status.json" -e '@.progress.total')" = 5 ]
r=$(mm update)
check "mayhem: an update running: another is refused" [ "$(echo "$r" | mm_res)" = busy ]
check "mayhem: an update running: start refuses" [ "$(mm start | jsonfilter -e '@.error')" = "an update is running already" ]
mm check
check "mayhem: an update running: nothing is fetched, by it or by check" [ ! -s "$MM/ctl/log" ]
kill "$mm_pid" 2> /dev/null
wait "$mm_pid" 2> /dev/null
# A shared lock for a moment (what a look at "running" takes) does not make a run busy:
# it tries again after a second
( exec 8< "$MM/run/lock"; flock -s 8; sleep 0.5 ) &
sleep 0.2
check "mayhem: a look at the lock, for a moment, does not make an update busy" [ "$(mm update | mm_res)" = current ]
wait
check "mayhem: a lock whose process is gone does not hold it" [ "$(mm update | mm_res)" = current ]
check "mayhem: the progress is put away" [ ! -e "$MM/run/progress" ]

# start: an update in the background, which the call does not wait for
mm_site 11112222 seven "$FILES" 87
mm_reset
# shellcheck disable=SC3023
r=$( ( exec 1000> "$MM/fd1000"; mm start ) )
check "mayhem: start: started" [ "$(echo "$r" | jsonfilter -e '@.started')" = true ]
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	sleep 1
	[ "$(mm_commit)" = 11112222 ] && break
done
# (and is done: the swap is not the end of it)
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	[ "$(mm status | jsonfilter -e '@.running')" = false ] && break
	sleep 1
done
check "mayhem: start: the update ran" [ "$(mm_commit)" = 11112222 ]
check "mayhem: start: the background update holds nothing of the caller's (procd's lock, on fd 1000)" [ -s "$MM/ctl/fds" -a -z "$(grep -w 1000 "$MM/ctl/fds")" ]

# What the network coming up does: nothing for the LAN, a check for another interface
rm -f "$MM/mnt/mayhem-mobile/last-check.json"
mm_site 33334444 eight "$FILES" 88
mm_reset
cp "$MM/proc/mounts.card" "$MM/proc/mounts"
mmenv env ACTION=ifup INTERFACE=lan PIRATE_MAYHEM_DELAY=0 PIRATE_CERT_DIR="$MM/cert-hp" PIRATE_CERT_RUN="$MM/run-hp" PIRATE_HTTPS_INIT=/bin/true sh /etc/hotplug.d/iface/40-pirate-mayhem
mmenv env ACTION=ifdown INTERFACE=wan PIRATE_MAYHEM_DELAY=0 PIRATE_CERT_DIR="$MM/cert-hp" PIRATE_CERT_RUN="$MM/run-hp" PIRATE_HTTPS_INIT=/bin/true sh /etc/hotplug.d/iface/40-pirate-mayhem
sleep 2
check "mayhem: hotplug: nothing for the LAN coming up, or an interface going down" [ ! -s "$MM/ctl/log" ]
mmenv env ACTION=ifup INTERFACE=wan PIRATE_MAYHEM_DELAY=0 PIRATE_CERT_DIR="$MM/cert-hp" PIRATE_CERT_RUN="$MM/run-hp" PIRATE_HTTPS_INIT=/bin/true sh /etc/hotplug.d/iface/40-pirate-mayhem
for i in 1 2 3 4 5 6 7 8 9 10; do
	[ "$(mm_commit)" = 33334444 ] && break
	sleep 1
done
check "mayhem: hotplug: an interface coming up brings a check" [ "$(mm_commit)" = 33334444 ]
# A card put in: the copy is looked at, and the link made (nothing for other events)
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
	[ "$(mm status | jsonfilter -e '@.running')" = false ] && break
	sleep 1
done
rm -f "$MM/run/www/mayhem-mobile"
mmenv env ACTION=change PIRATE_MAYHEM_DELAY=0 sh /etc/hotplug.d/block/30-pirate-mayhem
sleep 2
check "mayhem: block hotplug: nothing for a change" [ ! -e "$MM/run/www/mayhem-mobile" ]
mmenv env ACTION=add PIRATE_MAYHEM_DELAY=0 sh /etc/hotplug.d/block/30-pirate-mayhem
for i in 1 2 3 4 5 6 7 8 9 10; do
	[ -e "$MM/run/www/mayhem-mobile/index.html" ] && break
	sleep 1
done
check "mayhem: block hotplug: a card put in: the copy is looked at and the link made" [ -e "$MM/run/www/mayhem-mobile/index.html" ]

# The rpcd plugins and their ACLs
for p in pirate.mayhem pirate.cert; do
	sh "/usr/libexec/rpcd/$p" list > "$MM/list.json"
	check "mayhem: $p: list is valid JSON" jsonfilter -i "$MM/list.json" -e '@.status' -q
done
sh /usr/libexec/rpcd/pirate.mayhem list > "$MM/list.json"
check "mayhem: pirate.mayhem offers update as well" jsonfilter -i "$MM/list.json" -e '@.update' -q
check "mayhem: pirate.mayhem offers set_radio, with a radio" [ "$(jsonfilter -i "$MM/list.json" -e '@.set_radio.radio')" = str ]
check "mayhem: ACL is valid JSON" jsonfilter -i /usr/share/rpcd/acl.d/pirate-mayhem.json -e '@' -q
check "mayhem: cert ACL is valid JSON" jsonfilter -i /usr/share/rpcd/acl.d/pirate-cert.json -e '@' -q
check "mayhem: status is a reading" [ "$(jsonfilter -i /usr/share/rpcd/acl.d/pirate-mayhem.json -e '@["pirate-mayhem"].read.ubus["pirate.mayhem"][*]')" = status ]
check "mayhem: update and set_radio are writes (signed in only), and nothing else is" [ "$(jsonfilter -i /usr/share/rpcd/acl.d/pirate-mayhem.json -e '@["pirate-mayhem"].write.ubus["pirate.mayhem"][*]' | sort | tr '\n' ' ')" = "set_radio update " ]
check "mayhem: set_radio is not a reading" [ "$(jsonfilter -i /usr/share/rpcd/acl.d/pirate-mayhem.json -e '@["pirate-mayhem"].read.ubus["pirate.mayhem"][*]' | grep -c set_radio)" = 0 ]
check "mayhem: set_radio is not among what a page may do without signing in (pirate-public.json)" [ "$(jsonfilter -i /usr/share/rpcd/acl.d/pirate-public.json -e '@.unauthenticated.read.ubus["pirate.mayhem"][*]' | grep -c set_radio)" = 0 ]
check "mayhem: and not in the page's own list of those calls either" sh -c "! sed -n '/^[[:space:]]*var PUBLIC_CALLS = {/,/^[[:space:]]*};/p' /www/app.js | grep -q set_radio"
check "mayhem: the page can set the radio, and the Receivers page lists Mayhem Mobile" sh -c "grep -q 'call(\"pirate.mayhem\", \"set_radio\"' /www/app.js && grep -q 'id: \"mayhem\", label: \"Mayhem Mobile\"' /www/app.js"
check "mayhem: the page can ask for the update" grep -q 'call("pirate.mayhem", "update"' /www/app.js

# First boot: the instance on 8443, the router's own pages on HTTP only, cron
if [ -e /etc/config/uhttpd ]; then
	mmcert=$MM/cert
	# /etc/init.d/boot makes /var/lock before it runs the first-boot scripts, and
	# this container has none: without it every procd init script stops as soon
	# as rc.common loads procd.sh (its lock is an exec 1000> into /var/lock), so
	# "enable" would make no link. It goes again after these checks, so that
	# the tests below run as they always have.
	mm_lock=
	[ -d /var/lock ] || { mkdir -p /var/lock && mm_lock=made; }
	# As an earlier version left it: an instance of uhttpd in UCI, and the old daily cron line
	uci set uhttpd.mayhem=uhttpd
	uci add_list uhttpd.mayhem.listen_https='0.0.0.0:8443'
	uci -q add_list uhttpd.main.listen_https='0.0.0.0:443'
	uci commit uhttpd
	touch /etc/crontabs/root
	echo '41 4 * * * /usr/sbin/pirate-cert ensure > /dev/null 2>&1' >> /etc/crontabs/root
	mkdir -p "$mmcert"
	echo router.example.com > "$mmcert/domain"
	[ -z "$(uci -q get dhcp.lan)" ] || uci add_list dhcp.lan.interface_name=router.example.com
	PIRATE_CERT_DIR="$mmcert" sh /etc/uci-defaults/97-pirate-mayhem > /dev/null 2>&1
	check "mayhem: first boot, run twice: exits cleanly" sh -c "PIRATE_CERT_DIR='$mmcert' sh /etc/uci-defaults/97-pirate-mayhem > /dev/null 2>&1"
	check "mayhem: first boot: the server is no uhttpd instance in UCI (an earlier one is taken out)" [ -z "$(uci -q get uhttpd.mayhem)" ]
	check "mayhem: first boot: the server is enabled" [ -e /etc/rc.d/S51pirate-mayhem ]
	[ -z "$mm_lock" ] || rm -rf /var/lock
	if [ -n "$(uci -q get dhcp.lan)" ]; then
		check "mayhem: first boot, twice: the router's DNS has mayhem.lan, once" [ "$(uci -q get dhcp.lan.interface_name | tr ' ' '\n' | grep -cx mayhem.lan)" = 1 ]
		check "mayhem: first boot: the bare domain an earlier version answered is not the router's any more" [ "$(uci -q get dhcp.lan.interface_name | tr ' ' '\n' | grep -cx router.example.com)" = 0 ]
	fi
	rm -f "$mmcert/domain"
	check "mayhem: first boot: the router's own pages are HTTP only" [ -z "$(uci -q get uhttpd.main.listen_https)" -a -n "$(uci -q get uhttpd.main.listen_http)" ]
	check "mayhem: first boot, twice: one cron line for the check" [ "$(grep -c 'pirate-mayhem check' /etc/crontabs/root)" = 1 ]
	check "mayhem: first boot, twice: one cron line for the certificate, renewing" [ "$(grep -c 'pirate-cert renew' /etc/crontabs/root)" = 1 ]
	check "mayhem: first boot: the old daily line (ensure) is gone" [ "$(grep -c 'pirate-cert ensure' /etc/crontabs/root)" = 0 ]
	check "mayhem: cron: every 6 hours, at an odd minute" [ "$(sed -n 's/^\([0-9]*\) \*\/6 \* \* \* \/usr\/sbin\/pirate-mayhem check.*/\1/p' /etc/crontabs/root | awk '{ print $1 % 2 }')" = 1 ]
else
	echo "skip - mayhem: first boot: no /etc/config/uhttpd in this rootfs"
fi

# pirate-cert: the router's own certificate, with openssl; skipped without it
if command -v openssl > /dev/null 2>&1; then
	CD=$MM/cert2
	cat > "$MM/bin/uhttpd-init" <<'EOF'
#!/bin/sh
echo "$*" >> "$MM_CTL/uhttpd"
EOF
	chmod 755 "$MM/bin/uhttpd-init"
	pc() { env PIRATE_NSLOOKUP=false PIRATE_CERT_DIR="$CD" PIRATE_HTTPS_INIT="$MM/bin/uhttpd-init" MM_CTL="$MM/ctl" pirate-cert "$@"; }
	rm -f "$MM/ctl/uhttpd"
	check "cert: ensure succeeds" pc ensure
	check "cert: ensure makes a certificate and a key" [ -s "$CD/server.crt" -a -s "$CD/server.key" ]
	check "cert: the key is readable by root only" [ -n "$(find "$CD/server.key" -perm 0600)" ]
	check "cert: it reloads the HTTPS service, having made one" [ "$(cat "$MM/ctl/uhttpd" 2> /dev/null)" = reload ]
	check "cert: an EC P-256 key" sh -c "openssl ec -in '$CD/server.key' -noout -text 2> /dev/null | grep -q prime256v1"
	check "cert: for a server" sh -c "openssl x509 -in '$CD/server.crt' -noout -ext extendedKeyUsage | grep -q 'TLS Web Server Authentication'"
	check "cert: good for more than 800 days" openssl x509 -in "$CD/server.crt" -noout -checkend $((800 * 86400))
	check "cert: and not for 830" sh -c "! openssl x509 -in '$CD/server.crt' -noout -checkend $((830 * 86400)) > /dev/null"
	pc status > "$MM/cert.json"
	check "cert: status: self-signed" [ "$(jsonfilter -i "$MM/cert.json" -e '@.kind')" = self-signed ]
	jsonfilter -i "$MM/cert.json" -e '@.names[*]' > "$MM/cert.names"
	check "cert: status: for mayhem.lan, the app's own name, and no other (not the router's address or name)" [ "$(cat "$MM/cert.names")" = mayhem.lan ]
	check "cert: status: the name the app is opened at" [ "$(jsonfilter -i "$MM/cert.json" -e '@.mayhem_host')" = mayhem.lan ]
	check "cert: status: when it runs out" sh -c "jsonfilter -i '$MM/cert.json' -e '@.not_after' | grep -qE '^20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z\$'"
	before=$(md5sum < "$CD/server.crt")
	rm -f "$MM/ctl/uhttpd"
	pc ensure
	check "cert: ensure leaves a good certificate alone" [ "$(md5sum < "$CD/server.crt")" = "$before" ]
	check "cert: and does not reload the HTTPS service for it" [ ! -e "$MM/ctl/uhttpd" ]
	# One that runs out within 30 days is made again
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 10 -subj /CN=short \
		-keyout "$CD/server.key" -out "$CD/server.crt" > /dev/null 2>&1
	pc ensure
	check "cert: ensure makes a new one when it runs out within 30 days" openssl x509 -in "$CD/server.crt" -noout -checkend $((800 * 86400))
	check "cert: and reloads the HTTPS service for it" [ "$(cat "$MM/ctl/uhttpd" 2> /dev/null)" = reload ]
	# At boot, the server is not running: nothing to reload
	rm -f "$CD/server.crt" "$CD/server.key" "$MM/ctl/uhttpd"
	pc ensure --no-reload
	check "cert: ensure --no-reload makes one" [ -s "$CD/server.crt" ]
	check "cert: ensure --no-reload does not reload" [ ! -e "$MM/ctl/uhttpd" ]
	# A certificate of another kind is its own tool's to renew
	echo other > "$CD/kind"
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 10 -subj /CN=short \
		-keyout "$CD/server.key" -out "$CD/server.crt" > /dev/null 2>&1
	before=$(md5sum < "$CD/server.crt")
	pc ensure
	check "cert: ensure leaves a certificate of another kind alone" [ "$(md5sum < "$CD/server.crt")" = "$before" ]
	check "cert: status: names the other kind" [ "$(pc status | jsonfilter -e '@.kind')" = other ]
	if [ -e /etc/config/uhttpd ]; then
		check "cert: first boot made one too" [ -s "$MM/cert/server.crt" ]
	fi
else
	echo "skip - cert: no openssl in this rootfs (the package depends on openssl-util): the certificate is not tested"
fi
# A domain, and a Let's Encrypt certificate for it (Cloudflare DNS-01, uacme).
# Stand-ins: Cloudflare's API (uclient-fetch, serving fixtures; it logs what is
# asked, and notes a LEAK if the token is in an argument other than the
# Authorization header), uacme, nslookup, and the init scripts that are
# reloaded. Nothing touches the internet, or the live certificate.
PC=$MM/pc
mkdir -p "$PC/bin" "$PC/ctl" "$PC/run"
SECRET=tok_Abc123_secret-TEST
ZID=0123456789abcdef0123456789abcdef
cat > "$PC/bin/cf-fetch" <<'EOF'
#!/bin/sh
method=GET
body=
url=
hdr=
for a in "$@"; do
	case "$a" in
	--method=*) method=${a#--method=} ;;
	--body-data=*) body=${a#--body-data=} ;;
	--header=Authorization:*) hdr=${a#--header=Authorization: Bearer } ;;
	http*) url=$a ;;
	esac
	case "$a" in
	*"$CF_SECRET"*) [ "$a" = "--header=Authorization: Bearer $CF_SECRET" ] || echo LEAK >> "$PC_CTL/log" ;;
	esac
done
path=${url#"$PIRATE_CF_API"}
echo "$method $path $body" >> "$PC_CTL/log"
[ -e "$PC_CTL/tls" ] && exit 5
[ "$hdr" = "$CF_SECRET" ] || exit 8
ZID=0123456789abcdef0123456789abcdef
case "$method $path" in
"GET /user/tokens/verify")
	if [ -e "$PC_CTL/failmsg" ]; then
		echo '{"success":false,"errors":[{"code":10000,"message":"Authentication error"}]}'
	elif [ -e "$PC_CTL/inactive" ]; then
		echo '{"success":true,"result":{"status":"disabled"}}'
	else
		echo '{"success":true,"result":{"status":"active"}}'
	fi ;;
"GET /zones?name="*)
	[ -e "$PC_CTL/zones403" ] && exit 8
	if [ "$path" = "/zones?name=example.com" ] && [ ! -e "$PC_CTL/nozones" ]; then
		echo "{\"success\":true,\"result\":[{\"id\":\"$ZID\",\"name\":\"example.com\"}]}"
	else
		echo '{"success":true,"result":[]}'
	fi ;;
"GET /zones/$ZID/dns_records?"*)
	[ -e "$PC_CTL/nodns" ] && exit 8
	if [ -f "$PC_CTL/records.json" ]; then cat "$PC_CTL/records.json"; else echo '{"success":true,"result":[]}'; fi ;;
"POST /zones/$ZID/dns_records") echo '{"success":true,"result":{"id":"rec123"}}' ;;
"DELETE /zones/$ZID/dns_records/"*) echo "{\"success\":true,\"result\":{\"id\":\"${path##*/}\"}}" ;;
*) exit 8 ;;
esac
EOF
# uacme: exit status from ctl/uacme-rc (0 if none), a line for stderr from ctl/uacme-err
cat > "$PC/bin/uacme" <<'EOF'
#!/bin/sh
conf=
staging=
verb=
dom=
{ ls "/proc/$PPID/fd" 2> /dev/null | tr '\n' ' '; echo; } >> "$PC_CTL/uacme.fds"
while [ $# -gt 0 ]; do
	case "$1" in
	-c) conf=$2; shift ;;
	-s) staging=" staging" ;;
	-t | -b | -h) shift ;;
	-y) ;;
	new | issue) verb=$1; dom=$2; break ;;
	esac
	shift
done
echo "$verb $dom$staging $conf" >> "$PC_CTL/uacme.log"
case "$verb" in
new)
	mkdir -p "$conf/private"
	echo account > "$conf/private/key.pem"
	exit 0 ;;
issue)
	rc=$(cat "$PC_CTL/uacme-rc" 2> /dev/null || echo 0)
	if [ "$rc" = 0 ]; then
		mkdir -p "$conf/$dom" "$conf/private/$dom"
		cp "$PC_LE/le.crt" "$conf/$dom/cert.pem"
		cp "$PC_LE/le.key" "$conf/private/$dom/key.pem"
	fi
	[ "$rc" != 2 ] || cat "$PC_CTL/uacme-err" >&2
	exit "$rc" ;;
esac
exit 2
EOF
cat > "$PC/bin/nslookup" <<'EOF'
#!/bin/sh
echo "$*" >> "$PC_CTL/nslookup.log"
case "$1" in
-type=NS) printf 'example.com\tnameserver = ns1.example.net.\n' ;;
-type=TXT) [ -e "$PC_CTL/ns-has" ] && printf '%s\ttext = "%s"\n' "$2" "$PC_AUTH" ;;
*)
	# a name asked of the router's own DNS: answered as ctl/dns-answer says, or not
	if [ -s "$PC_CTL/dns-answer" ]; then
		printf 'Server:\t\t%s\nAddress:\t%s:53\n\nName:\t%s\nAddress: %s\n' "$2" "$2" "$1" "$(cat "$PC_CTL/dns-answer")"
	else
		printf "Server:\t\t%s\nAddress:\t%s:53\n\n** server can't find %s: NXDOMAIN\n\n" "$2" "$2" "$1"
		exit 1
	fi ;;
esac
exit 0
EOF
# A reload, noted
cat > "$PC/bin/reload" <<'EOF'
#!/bin/sh
echo "$0 $*" >> "$PC_CTL/reloads"
EOF
# openssl that finds one certificate run out: the file ends with "# EXPIRED"
cat > "$PC/bin/openssl-wrap" <<'EOF'
#!/bin/sh
case "$*" in
*-checkend*)
	for a in "$@"; do f=$a; done
	grep -q '^# EXPIRED' "$f" 2> /dev/null && exit 1 ;;
esac
exec openssl "$@"
EOF
# openssl that notes what it is asked
cat > "$PC/bin/openssl-count" <<'EOF'
#!/bin/sh
echo "$*" >> "$PC_CTL/openssl.log"
exec openssl "$@"
EOF
# Stands in for pirate-cert in front of the rpcd plugin: what it was given
cat > "$PC/bin/tool" <<'EOF'
#!/bin/sh
echo "ARGS: $*" >> "$PC_CTL/tool.log"
if [ "$1" = set ]; then cat >> "$PC_CTL/tool.log"; fi
echo '{}'
EOF
chmod 755 "$PC/bin/"*
# What uacme "issues": a real certificate if there is openssl (named as Let's Encrypt's are)
PC_LE=$PC/le
mkdir -p "$PC_LE"
if command -v openssl > /dev/null 2>&1; then
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 90 -subj "/O=Let's Encrypt/CN=mayhem.router.example.com" \
		-addext "subjectAltName=DNS:mayhem.router.example.com" -keyout "$PC_LE/le.key" -out "$PC_LE/le.crt" > /dev/null 2>&1
else
	echo cert > "$PC_LE/le.crt"
	echo key > "$PC_LE/le.key"
fi
pcenv() {
	env PATH="$PC/bin:$PATH" PIRATE_CERT_DIR="$PC/cert" PIRATE_CERT_RUN="$PC/run" PIRATE_HTTPS_INIT="$PC/bin/reload" \
		PIRATE_DNSMASQ_INIT="$PC/bin/reload" PIRATE_CERT_FETCH="$PC/bin/cf-fetch" PIRATE_UACME="$PC/bin/uacme" \
		PIRATE_CERT_HOOK="/usr/libexec/pirate-cert-hook" PIRATE_CF_API=https://api.example.test/v4 \
		CF_SECRET="$SECRET" PC_CTL="$PC/ctl" PC_LE="$PC_LE" PC_AUTH=AUTHVALUE \
		PIRATE_NSLOOKUP="$PC/bin/nslookup" PIRATE_CERT_DNS_TTL=0 \
		PIRATE_CERT_TRIES=2 PIRATE_CERT_POLL=0 PIRATE_CERT_FALLBACK=0 "$@"
}
pc2() { pcenv pirate-cert "$@"; }
# pc_set <domain> <token> <zone>: the token on standard input, as the plugin gives it
pc_set() { printf 'token=%s\nzone=%s\n' "$2" "$3" | pc2 set "$1"; }
pc_reset() { rm -f "$PC/ctl/log" "$PC/ctl/uacme.log" "$PC/ctl/reloads" "$PC/ctl/nslookup.log" "$PC/ctl/records.json" "$PC/ctl/nozones" "$PC/ctl/zones403" "$PC/ctl/tls" "$PC/ctl/dns-answer" "$PC/ctl/openssl.log" "$PC/ctl/nodns" "$PC/ctl/inactive" "$PC/ctl/failmsg" "$PC/ctl/uacme-rc" "$PC/ctl/ns-has"; }
pc_err() { jsonfilter -e '@.error'; }
mm_dns=0
[ -z "$(uci -q get dhcp.lan)" ] || mm_dns=1
# (the entries this tool makes: not mayhem.lan, which the package's first boot adds)
pc_names() { uci -q get dhcp.lan.interface_name | tr ' ' '\n' | grep -vx 'mayhem.lan' | tr '\n' ' ' | sed 's/ $//'; }
have_ssl() { command -v openssl > /dev/null 2>&1; }
rm -rf "$PC/cert"
pc_reset
if [ "$mm_dns" = 1 ]; then
	uci -q del_list dhcp.lan.interface_name=mayhem.lan
	uci add_list dhcp.lan.interface_name=mayhem.lan
fi

# The name the app is opened at, and whether the router's own DNS answers it
r=$(pc2 status)
check "letsencrypt: status: with no domain the app is opened at mayhem.lan" [ "$(echo "$r" | jsonfilter -e '@.mayhem_host')" = mayhem.lan ]
check "letsencrypt: status: a router DNS that does not answer it is said" [ "$(echo "$r" | jsonfilter -e '@.dns_ok')" = false ]
echo 192.168.8.1 > "$PC/ctl/dns-answer"
check "letsencrypt: status: a LAN address is the router answering" [ "$(pc2 status | jsonfilter -e '@.dns_ok')" = true ]
echo 1.2.3.4 > "$PC/ctl/dns-answer"
check "letsencrypt: status: a public address is not" [ "$(pc2 status | jsonfilter -e '@.dns_ok')" = false ]
rm -f "$PC/ctl/dns-answer"
# The router's DNS is asked once a minute, not for every status (and by the stand-in, not a real server)
echo 192.168.8.1 > "$PC/ctl/dns-answer"
rm -f "$PC/ctl/nslookup.log" "$PC/run/dns.cache"
pcenv env PIRATE_CERT_DNS_TTL=60 pirate-cert status > /dev/null
pcenv env PIRATE_CERT_DNS_TTL=60 pirate-cert status > /dev/null
check "letsencrypt: status: the router's DNS is asked once for two statuses" [ "$(grep -vc '^-type=' "$PC/ctl/nslookup.log")" = 1 ]
rm -f "$PC/ctl/dns-answer" "$PC/run/dns.cache"

# Domains that are refused, before anything is asked of Cloudflare
for d in example 1.2.3.4 '*.example.com' -a.example.com a-.example.com 'exa mple.com' example.com. a..example.com ex_ample.com; do
	r=$(pc_set "$d" "$SECRET" "")
	check "letsencrypt: set refuses the domain '$d'" [ "$(echo "$r" | pc_err)" = "enter a domain name such as example.com" ]
done
long=$(awk 'BEGIN { for (i = 0; i < 26; i++) printf "abcdefghi."; print "com" }')
r=$(pc_set "$long" "$SECRET" "")
check "letsencrypt: set refuses a name over 253 characters" [ "$(echo "$r" | pc_err)" = "enter a domain name such as example.com" ]
check "letsencrypt: nothing was asked of Cloudflare, and nothing saved" [ ! -s "$PC/ctl/log" -a ! -e "$PC/cert/domain" -a ! -e "$PC/cert/cloudflare" ]
r=$(pc_set router.example.com "" "")
check "letsencrypt: set with no token and none saved says so" [ "$(echo "$r" | pc_err)" = "enter the Cloudflare API token" ]
r=$(pc_set router.example.com "bad token!" "")
check "letsencrypt: set refuses a token that is not one" [ -n "$(echo "$r" | pc_err)" ]
r=$(pc_set router.example.com "$SECRET" "nothex")
check "letsencrypt: set refuses a Zone ID that is not one" [ -n "$(echo "$r" | pc_err | grep 'Zone ID')" ]
r=$(pc_set router.example.com wrong_token_value "")
check "letsencrypt: a token Cloudflare does not accept: said so, in words" [ -n "$(echo "$r" | pc_err | grep 'did not accept the token')" ]
check "letsencrypt: and not saved" [ ! -e "$PC/cert/cloudflare" -a ! -e "$PC/cert/domain" ]
: > "$PC/ctl/failmsg"
r=$(pc_set router.example.com "$SECRET" "")
check "letsencrypt: Cloudflare's own message is passed on" [ "$(echo "$r" | pc_err)" = "Cloudflare said: Authentication error" ]
pc_reset
: > "$PC/ctl/inactive"
r=$(pc_set router.example.com "$SECRET" "")
check "letsencrypt: a token that is not active is refused" [ -n "$(echo "$r" | pc_err | grep 'not active')" ]
pc_reset
: > "$PC/ctl/nozones"
r=$(pc_set router.example.com "$SECRET" "")
check "letsencrypt: an empty answer to the zone lookup (a token that may not read zones) says what to do" [ -n "$(echo "$r" | pc_err | grep 'Zone, Zone, Read' | grep 'Zone ID')" ]
check "letsencrypt: and does not say there is no such zone" [ -z "$(echo "$r" | pc_err | grep 'no zone for example.com\.' )" ]
pc_reset
: > "$PC/ctl/zones403"
r=$(pc_set router.example.com "$SECRET" "")
check "letsencrypt: a zone lookup refused outright says the same" [ -n "$(echo "$r" | pc_err | grep 'Zone, Zone, Read' | grep 'Zone ID')" ]
pc_reset
: > "$PC/ctl/tls"
r=$(pc_set router.example.com "$SECRET" "")
check "letsencrypt: a TLS failure is not reported as a refused token" [ -n "$(echo "$r" | pc_err | grep 'clock')" -a -z "$(echo "$r" | pc_err | grep 'did not accept')" ]
pc_reset
: > "$PC/ctl/nodns"
r=$(pc_set router.example.com "$SECRET" "$ZID")
check "letsencrypt: a token that cannot edit the zone's DNS says what it needs" [ -n "$(echo "$r" | pc_err | grep 'Zone, DNS, Edit')" ]
pc_reset
check "letsencrypt: the failures saved nothing" [ ! -e "$PC/cert/cloudflare" -a ! -e "$PC/cert/domain" ]

# set: the domain (any case), the token (0600), the zone found by walking up the name
r=$(pc_set Router.Example.COM "$SECRET" "")
check "letsencrypt: set works" [ "$(echo "$r" | jsonfilter -e '@.ok')" = true ]
check "letsencrypt: the domain is saved in lower case" [ "$(cat "$PC/cert/domain")" = router.example.com ]
check "letsencrypt: status: the app is opened at mayhem.<domain> now" [ "$(pc2 status | jsonfilter -e '@.mayhem_host')" = mayhem.router.example.com ]
if have_ssl; then
	check "letsencrypt: the router's own certificate is made again with the new name, so there is no mismatch before Let's Encrypt's" [ "$(pc2 status | jsonfilter -e '@.names[*]' | tr '\n' ' ')" = "mayhem.lan mayhem.router.example.com " ]
fi
check "letsencrypt: the zone was found by walking up the name from mayhem.<domain>" [ "$(grep -c '^GET /zones?name=' "$PC/ctl/log")" = 3 ]
check "letsencrypt: the token file is 0600" [ -n "$(find "$PC/cert/cloudflare" -perm 0600)" ]
check "letsencrypt: it holds the token and the zone" [ "$(sed -n 's/^token=//p' "$PC/cert/cloudflare")" = "$SECRET" -a "$(sed -n 's/^zone=//p' "$PC/cert/cloudflare")" = "$ZID" ]
check "letsencrypt: Cloudflare was asked nothing it should not be" [ -z "$(grep -v '^GET ' "$PC/ctl/log")" ]
if [ "$mm_dns" = 1 ]; then
	check "letsencrypt: the router's DNS has mayhem.<domain>, once, and not the bare domain" [ "$(pc_names)" = "mayhem.router.example.com" ]
	check "letsencrypt: and was reloaded" [ -s "$PC/ctl/reloads" ]
else
	echo "skip - letsencrypt: no dhcp.lan in this rootfs: the DNS entry is not tested"
fi
pc2 status > "$PC/status.json"
check "letsencrypt: status: the domain, provider, token and zone set" [ "$(jsonfilter -i "$PC/status.json" -e '@.domain')" = router.example.com -a "$(jsonfilter -i "$PC/status.json" -e '@.provider')" = cloudflare -a "$(jsonfilter -i "$PC/status.json" -e '@.token_set')" = true -a "$(jsonfilter -i "$PC/status.json" -e '@.zone_set')" = true ]
check "letsencrypt: status: no account yet, nothing running" [ "$(jsonfilter -i "$PC/status.json" -e '@.account')" = false -a "$(jsonfilter -i "$PC/status.json" -e '@.running')" = false ]
# set with an empty token keeps the one saved; another domain swaps the entry (and an
# earlier version's entry for the bare domain goes with the old one)
[ "$mm_dns" = 0 ] || uci add_list dhcp.lan.interface_name=router.example.com
r=$(pc_set other.example.com "" "")
check "letsencrypt: an empty token keeps the saved one" [ "$(echo "$r" | jsonfilter -e '@.ok')" = true -a "$(sed -n 's/^token=//p' "$PC/cert/cloudflare")" = "$SECRET" ]
check "letsencrypt: another domain replaces the first" [ "$(cat "$PC/cert/domain")" = other.example.com ]
if [ "$mm_dns" = 1 ]; then
	check "letsencrypt: and the DNS entry is swapped, only ours" [ "$(pc_names)" = "mayhem.other.example.com" ]
fi
# A Zone ID given is used as it is (the lookup is refused for a token that has only DNS: Edit)
: > "$PC/ctl/nozones"
r=$(pc_set router.example.com "" "$ZID")
check "letsencrypt: a Zone ID given needs no zone lookup" [ "$(echo "$r" | jsonfilter -e '@.ok')" = true ]
pc_reset
# Nothing secret in any reply, file or log
r=$(pc_set router.example.com "$SECRET" "")
pc2 status > "$PC/status.json"
check "letsencrypt: the token is not in a reply" [ -z "$(echo "$r$(cat "$PC/status.json")" | grep "$SECRET")" ]
check "letsencrypt: Cloudflare was called with it only in the Authorization header" [ -z "$(grep LEAK "$PC/ctl/log")" ]
check "letsencrypt: the token is in no file but its own" [ "$(grep -rl "$SECRET" "$PC/cert" | tr '\n' ' ')" = "$PC/cert/cloudflare " ]
check "letsencrypt: nor in what Cloudflare was asked" [ -z "$(grep "$SECRET" "$PC/ctl/log")" ]

# issue: the terms must be accepted; the account once for each server; no email
pc_reset
r=$(pc2 issue)
check "letsencrypt: issue without --accept-terms is refused" [ -n "$(echo "$r" | pc_err | grep 'Subscriber Agreement')" ]
check "letsencrypt: and nothing was tried" [ ! -e "$PC/ctl/uacme.log" ]
r=$(pc2 start)
check "letsencrypt: start without the terms is refused too" [ -n "$(echo "$r" | pc_err | grep 'Subscriber Agreement')" ]
cp "$PC_LE/le.crt" "$PC/other.crt"
r=$(pc2 issue --accept-terms)
check "letsencrypt: issue (uacme exits 0): issued" [ "$(echo "$r" | jsonfilter -e '@.result')" = issued ]
check "letsencrypt: the account was made first, then the certificate asked for, under the hook" [ "$(sed 's/ .*//' "$PC/ctl/uacme.log" | tr '\n' ' ')" = "new issue " ]
check "letsencrypt: for the domain, on the real server" [ "$(sed -n 2p "$PC/ctl/uacme.log")" = "issue mayhem.router.example.com $PC/cert/acme" ]
check "letsencrypt: installed: the chain and key are the ones uhttpd reads" [ -n "$(cmp "$PC/cert/server.crt" "$PC_LE/le.crt" && cmp "$PC/cert/server.key" "$PC_LE/le.key" && echo same)" ]
check "letsencrypt: the key is 0600" [ -n "$(find "$PC/cert/server.key" -perm 0600)" ]
check "letsencrypt: the kind is letsencrypt" [ "$(cat "$PC/cert/kind")" = letsencrypt ]
check "letsencrypt: the HTTPS service was reloaded" [ -s "$PC/ctl/reloads" ]
check "letsencrypt: last.json records it" [ "$(jsonfilter -i "$PC/cert/last.json" -e '@.result')" = issued -a "$(jsonfilter -i "$PC/cert/last.json" -e '@.staging')" = false ]
check "letsencrypt: nothing is running after" [ "$(pc2 status | jsonfilter -e '@.running')" = false ]
pc2 status > "$PC/status.json"
check "letsencrypt: status: an account now, and the last run" [ "$(jsonfilter -i "$PC/status.json" -e '@.account')" = true -a "$(jsonfilter -i "$PC/status.json" -e '@.last.result')" = issued -a "$(jsonfilter -i "$PC/status.json" -e '@.last.staging')" = false ]
check "letsencrypt: status: the kind" [ "$(jsonfilter -i "$PC/status.json" -e '@.kind')" = letsencrypt ]
if have_ssl; then
	check "letsencrypt: status: trusted, for the domain" [ "$(jsonfilter -i "$PC/status.json" -e '@.trusted')" = true ]
	check "letsencrypt: status: the name, the issuer, the days left" [ "$(jsonfilter -i "$PC/status.json" -e '@.names[*]')" = mayhem.router.example.com -a "$(jsonfilter -i "$PC/status.json" -e '@.issuer')" = "Let's Encrypt" -a "$(jsonfilter -i "$PC/status.json" -e '@.days_left')" -ge 88 ]
	# Reading the certificate takes openssl several times: once, then not again until it changes
	rm -f "$PC/run/cert.cache"
	: > "$PC/ctl/openssl.log"
	pcenv env PIRATE_OPENSSL="$PC/bin/openssl-count" pirate-cert status > /dev/null
	pc_n1=$(wc -l < "$PC/ctl/openssl.log")
	pcenv env PIRATE_OPENSSL="$PC/bin/openssl-count" pirate-cert status > /dev/null
	check "letsencrypt: status reads the certificate with openssl the first time" [ "$pc_n1" -ge 3 ]
	check "letsencrypt: and not the next (it is kept until the certificate changes)" [ "$(wc -l < "$PC/ctl/openssl.log")" = "$pc_n1" ]
	cp "$PC/cert/server.crt" "$PC/cert/server.crt.keep"
	echo '# changed' >> "$PC/cert/server.crt"
	pcenv env PIRATE_OPENSSL="$PC/bin/openssl-count" pirate-cert status > /dev/null
	check "letsencrypt: and again when the certificate has changed" [ "$(wc -l < "$PC/ctl/openssl.log")" -gt "$pc_n1" ]
	cp "$PC/cert/server.crt.keep" "$PC/cert/server.crt"
	rm -f "$PC/cert/server.crt.keep"
fi
check "letsencrypt: status has nothing secret in it" [ -z "$(grep "$SECRET" "$PC/status.json")" ]
: > "$PC/ctl/uacme.log"
pc2 issue --accept-terms > /dev/null
check "letsencrypt: the account is made once" [ "$(sed 's/ .*//' "$PC/ctl/uacme.log" | tr '\n' ' ')" = "issue " ]

# uacme exits 1: still current. The pair in use is made the Let's Encrypt one if it is not
cp "$PC/cert/server.crt" "$PC/cert/letsencrypt.bak"
echo "not it" > "$PC/cert/server.crt"
echo self-signed > "$PC/cert/kind"
echo 1 > "$PC/ctl/uacme-rc"
rm -f "$PC/ctl/reloads"
r=$(pc2 issue --accept-terms)
check "letsencrypt: uacme exits 1: current" [ "$(echo "$r" | jsonfilter -e '@.result')" = current ]
check "letsencrypt: and the Let's Encrypt pair is made the one in use" [ "$(cat "$PC/cert/kind")" = letsencrypt ]
check "letsencrypt: with its certificate" cmp -s "$PC/cert/server.crt" "$PC_LE/le.crt"
cp "$PC/cert/server.crt" "$PC/ctl/inuse"
rm -f "$PC/ctl/reloads"
pc2 issue --accept-terms > /dev/null
check "letsencrypt: current and in use already: nothing is reloaded" [ ! -e "$PC/ctl/reloads" ]
check "letsencrypt: or changed" cmp -s "$PC/cert/server.crt" "$PC/ctl/inuse"
# uacme fails: said, with the line it gave; never the token
echo 2 > "$PC/ctl/uacme-rc"
echo "uacme: the server said: too many certificates already issued" > "$PC/ctl/uacme-err"
r=$(pc2 issue --accept-terms)
check "letsencrypt: uacme fails: failed, with its line" [ "$(echo "$r" | jsonfilter -e '@.result')" = failed -a -n "$(echo "$r" | jsonfilter -e '@.message' | grep 'too many certificates')" ]
check "letsencrypt: last.json records the failure" [ "$(jsonfilter -i "$PC/cert/last.json" -e '@.result')" = failed -a -n "$(jsonfilter -i "$PC/cert/last.json" -e '@.message' | grep 'too many')" ]
check "letsencrypt: and the pair in use was not touched" cmp -s "$PC/cert/server.crt" "$PC/ctl/inuse"
check "letsencrypt: nothing is running after a failure" [ "$(pc2 status | jsonfilter -e '@.running')" = false ]
rm -f "$PC/ctl/uacme-rc" "$PC/ctl/uacme-err"
# The test server: its own account, and nothing installed
echo "other pair" > "$PC/cert/server.crt"
cp "$PC/cert/server.crt" "$PC/ctl/inuse"
rm -f "$PC/ctl/reloads" "$PC/ctl/uacme.log"
r=$(pc2 issue --staging --accept-terms)
check "letsencrypt: staging: issued, and says it was the test server" [ "$(echo "$r" | jsonfilter -e '@.result')" = issued -a "$(echo "$r" | jsonfilter -e '@.staging')" = true ]
check "letsencrypt: staging: its own account, on the staging server" [ "$(cat "$PC/ctl/uacme.log" | tr '\n' '|')" = "new  staging $PC/cert/acme-staging|issue mayhem.router.example.com staging $PC/cert/acme-staging|" ]
check "letsencrypt: staging reloads nothing" [ ! -e "$PC/ctl/reloads" ]
check "letsencrypt: and installs nothing" cmp -s "$PC/cert/server.crt" "$PC/ctl/inuse"
check "letsencrypt: staging is recorded as such" [ "$(jsonfilter -i "$PC/cert/last.json" -e '@.staging')" = true ]
check "letsencrypt: the production account is untouched" [ -f "$PC/cert/acme/private/key.pem" ]
cp "$PC/cert/letsencrypt.bak" "$PC/cert/server.crt"

# uacme keeps the certificate it replaced: two are enough
for t in 1 2 3 4; do echo "old $t" > "$PC/cert/acme/mayhem.router.example.com/cert-2026010$t.pem"; touch -d "2026-01-0$t 00:00:00" "$PC/cert/acme/mayhem.router.example.com/cert-2026010$t.pem"; done
pc2 issue --accept-terms > /dev/null
pc_kept=$(find "$PC/cert/acme/mayhem.router.example.com" -name 'cert-*.pem' | wc -l)
check "letsencrypt: old certificates are pruned to two (the newest)" [ "$pc_kept" = 2 -a -f "$PC/cert/acme/mayhem.router.example.com/cert-20260104.pem" ]

# start: in the background, which the call does not wait for
rm -f "$PC/cert/last.json"
echo 1 > "$PC/ctl/uacme-rc"
rm -f "$PC/ctl/uacme.fds"
# shellcheck disable=SC3023
r=$( ( exec 1000> "$PC/fd1000"; pc2 start --accept-terms ) )
check "letsencrypt: start: started" [ "$(echo "$r" | jsonfilter -e '@.started')" = true ]
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	[ -s "$PC/cert/last.json" ] && break
	sleep 1
done
for i in 1 2 3 4 5 6 7 8 9 10; do
	[ "$(pc2 status | jsonfilter -e '@.running')" = false ] && break
	sleep 1
done
check "letsencrypt: start: the background run holds nothing of the caller's (fd 1000)" [ -s "$PC/ctl/uacme.fds" -a -z "$(grep -w 1000 "$PC/ctl/uacme.fds")" ]
check "letsencrypt: start: it ran" [ "$(jsonfilter -i "$PC/cert/last.json" -e '@.result')" = current ]
# A look at the lock (a shared one, for a moment) does not make a run busy
( exec 8< "$PC/run/lock"; flock -s 8; sleep 0.5 ) &
sleep 0.2
check "letsencrypt: a look at the lock, for a moment, does not make a run busy" [ "$(pc2 issue --accept-terms | jsonfilter -e '@.result')" != busy ]
wait
# One at a time (flock), and the page's polling sees it
mkdir -p "$PC/run"
( exec 9> "$PC/run/lock"; flock 9; exec sleep 30 ) &
pc_pid2=$!
sleep 1
check "letsencrypt: status: running while a run holds the lock" [ "$(pc2 status | jsonfilter -e '@.running')" = true ]
r=$(pc2 issue --accept-terms)
check "letsencrypt: a second run is refused" [ "$(echo "$r" | jsonfilter -e '@.result')" = busy ]
check "letsencrypt: start refuses too" [ -n "$(pc2 start --accept-terms | pc_err)" ]
r=$(pc_set other.example.com "$SECRET" "")
check "letsencrypt: set is refused while a certificate is being got" [ -n "$(echo "$r" | pc_err | grep 'being got')" ]
check "letsencrypt: and changed nothing" [ "$(cat "$PC/cert/domain")" = router.example.com ]
r=$(pc2 clear)
check "letsencrypt: clear is refused while a certificate is being got" [ -n "$(echo "$r" | pc_err | grep 'being got')" ]
check "letsencrypt: and changed nothing either" [ -s "$PC/cert/domain" -a -s "$PC/cert/cloudflare" ]
kill "$pc_pid2" 2> /dev/null
wait "$pc_pid2" 2> /dev/null

# renew: nothing without a domain and an account; uacme renews only when it is due
rm -f "$PC/ctl/uacme-rc" "$PC/ctl/uacme.log" "$PC/ctl/reloads"
mv "$PC/cert/acme" "$PC/acme.away"
pc2 renew
check "letsencrypt: renew with no account does not call uacme" [ ! -e "$PC/ctl/uacme.log" ]
mv "$PC/acme.away" "$PC/cert/acme"
mv "$PC/cert/domain" "$PC/domain.away"
pc2 renew
check "letsencrypt: renew with no domain does not call uacme" [ ! -e "$PC/ctl/uacme.log" ]
mv "$PC/domain.away" "$PC/cert/domain"
echo 1 > "$PC/ctl/uacme-rc"
rm -f "$PC/cert/last.json"
pc2 renew
check "letsencrypt: renew with a domain and an account asks uacme" [ "$(sed 's/ .*//' "$PC/ctl/uacme.log" | tr '\n' ' ')" = "issue " ]
rm -f "$PC/ctl/uacme.log"
pc2 renew --throttled
check "letsencrypt: renew --throttled does not ask again within 12 hours" [ ! -e "$PC/ctl/uacme.log" ]
sed 's/"at": *[0-9]*/"at": 1700000000/' "$PC/cert/last.json" > "$PC/last.tmp"
cp "$PC/last.tmp" "$PC/cert/last.json"
pc2 renew --throttled
check "letsencrypt: and does after that" [ -s "$PC/ctl/uacme.log" ]
# The hotplug asks for it too (not for a domain that is not set: it does nothing then)
check "letsencrypt: the network coming up renews, throttled" grep -q 'pirate-cert renew --throttled' /etc/hotplug.d/iface/40-pirate-mayhem

# The floor: a Let's Encrypt certificate that has run out is put right by a self-signed one
if have_ssl; then
	cp "$PC_LE/le.crt" "$PC/cert/server.crt"
	echo '# EXPIRED' >> "$PC/cert/server.crt"
	cp "$PC_LE/le.key" "$PC/cert/server.key"
	echo letsencrypt > "$PC/cert/kind"
	echo 2 > "$PC/ctl/uacme-rc"
	echo "uacme: no" > "$PC/ctl/uacme-err"
	rm -f "$PC/ctl/reloads" "$PC/cert/last.json"
	pcenv env PIRATE_OPENSSL="$PC/bin/openssl-wrap" pirate-cert renew
	check "letsencrypt: a certificate that ran out, and no renewal: self-signed in its place" [ "$(cat "$PC/cert/kind")" = self-signed ]
	check "letsencrypt: with a valid pair" openssl x509 -checkend 0 -noout -in "$PC/cert/server.crt"
	check "letsencrypt: and the service reloaded" [ -s "$PC/ctl/reloads" ]
	check "letsencrypt: the domain and token are kept for the next try" [ -s "$PC/cert/domain" -a -s "$PC/cert/cloudflare" ]
	check "letsencrypt: the self-signed one is for the app's names: mayhem.lan and mayhem.<domain>" [ "$(pc2 status | jsonfilter -e '@.names[*]' | tr '\n' ' ')" = "mayhem.lan mayhem.router.example.com " ]
	# One that is good is left alone, even a day from its end
	cp "$PC_LE/le.crt" "$PC/cert/server.crt"
	cp "$PC_LE/le.key" "$PC/cert/server.key"
	echo letsencrypt > "$PC/cert/kind"
	cp "$PC/cert/server.crt" "$PC/ctl/inuse"
	rm -f "$PC/ctl/reloads"
	pc2 ensure
	check "letsencrypt: ensure leaves a good Let's Encrypt certificate alone" cmp -s "$PC/cert/server.crt" "$PC/ctl/inuse"
	check "letsencrypt: and does not reload for it" [ ! -e "$PC/ctl/reloads" ]
	# A key that is not the certificate's is put right too
	cp "$PC_LE/le.crt" "$PC/cert/server.crt"
	openssl ecparam -name prime256v1 -genkey -noout -out "$PC/cert/server.key" 2> /dev/null
	echo letsencrypt > "$PC/cert/kind"
	pc2 ensure
	check "letsencrypt: ensure remakes the pair when the key is not the certificate's" [ "$(cat "$PC/cert/kind")" = self-signed ]
	cp "$PC_LE/le.crt" "$PC/cert/server.crt"
	cp "$PC_LE/le.key" "$PC/cert/server.key"
	echo letsencrypt > "$PC/cert/kind"
	# clear: the domain, the token and the DNS entry gone, the router's own certificate back
	rm -f "$PC/ctl/reloads"
	r=$(pc2 clear)
	check "letsencrypt: clear works" [ "$(echo "$r" | jsonfilter -e '@.ok')" = true ]
	check "letsencrypt: clear forgets the domain and the token" [ ! -e "$PC/cert/domain" -a ! -e "$PC/cert/cloudflare" -a ! -e "$PC/cert/last.json" ]
	check "letsencrypt: clear goes back to the self-signed certificate" [ "$(cat "$PC/cert/kind")" = self-signed ]
	check "letsencrypt: clear reloads the HTTPS service" [ -s "$PC/ctl/reloads" ]
	check "letsencrypt: clear keeps the account key" [ -f "$PC/cert/acme/private/key.pem" ]
	check "letsencrypt: status after clear: no domain, no token" [ -z "$(pc2 status | jsonfilter -e '@.domain')" -a "$(pc2 status | jsonfilter -e '@.token_set')" = false -a "$(pc2 status | jsonfilter -e '@.trusted')" = false ]
else
	echo "skip - letsencrypt: no openssl in this rootfs: the fall back to a self-signed certificate, and clear, are not tested"
	pc2 clear > /dev/null
fi
if [ "$mm_dns" = 1 ]; then
	check "letsencrypt: clear takes the DNS entries out" [ -z "$(pc_names)" ]
	check "letsencrypt: and leaves mayhem.lan" [ "$(uci -q get dhcp.lan.interface_name | tr ' ' '\n' | grep -cx mayhem.lan)" = 1 ]
fi

# The hook: creates the record, waits for the name servers, deletes it; declines what is not DNS-01
pc_reset
pc_set router.example.com "$SECRET" "" > /dev/null
rm -f "$PC/ctl/log"
hook() { pcenv /usr/libexec/pirate-cert-hook "$@"; }
check "letsencrypt: hook: declines http-01" sh -c "! env PIRATE_CERT_DIR='$PC/cert' PIRATE_CERT_FETCH='$PC/bin/cf-fetch' /usr/libexec/pirate-cert-hook begin http-01 mayhem.router.example.com tok AUTHVALUE"
for t in tls-alpn-01 dns-persist-01; do
	check "letsencrypt: hook: declines $t" sh -c "! env PIRATE_CERT_DIR='$PC/cert' PIRATE_CERT_FETCH='$PC/bin/cf-fetch' /usr/libexec/pirate-cert-hook begin $t mayhem.router.example.com tok AUTHVALUE"
done
check "letsencrypt: hook: declines a name that is not a plain one" sh -c "! env PIRATE_CERT_DIR='$PC/cert' PIRATE_CERT_FETCH='$PC/bin/cf-fetch' /usr/libexec/pirate-cert-hook begin dns-01 '*.example.com' tok AUTHVALUE"
check "letsencrypt: hook: Cloudflare was not asked about any of them" [ ! -s "$PC/ctl/log" ]
: > "$PC/ctl/ns-has"
check "letsencrypt: hook: begin dns-01 accepts the challenge" hook begin dns-01 mayhem.router.example.com tok AUTHVALUE
check "letsencrypt: hook: the record is created at _acme-challenge.<name>, with the proof, short-lived and marked as ours" grep -q '^POST /zones/'"$ZID"'/dns_records {"type":"TXT","name":"_acme-challenge.mayhem.router.example.com","content":"\\"AUTHVALUE\\"","ttl":60,"comment":"pirate-radio acme"}$' "$PC/ctl/log"
check "letsencrypt: hook: the zone's own name server was asked for the record" grep -q '^-type=TXT _acme-challenge.mayhem.router.example.com ns1.example.net$' "$PC/ctl/nslookup.log"
check "letsencrypt: hook: the record's id is kept for the end" [ "$(cat "$PC/run/record.mayhem.router.example.com")" = rec123 ]
hook "done" dns-01 mayhem.router.example.com tok AUTHVALUE
check "letsencrypt: hook: done deletes the record" grep -q "^DELETE /zones/$ZID/dns_records/rec123" "$PC/ctl/log"
check "letsencrypt: hook: and forgets its id" [ ! -e "$PC/run/record.mayhem.router.example.com" ]
hook begin dns-01 mayhem.router.example.com tok AUTHVALUE
rm -f "$PC/ctl/log"
hook failed dns-01 mayhem.router.example.com tok AUTHVALUE
check "letsencrypt: hook: failed deletes it too" grep -q "^DELETE /zones/$ZID/dns_records/rec123" "$PC/ctl/log"
# Leftovers of ours from a run that was cut off are deleted first; other people's records are not
cat > "$PC/ctl/records.json" <<'EOF'
{"success":true,"result":[{"id":"old1","comment":"pirate-radio acme"},{"id":"other1","comment":"mine"},{"id":"old2","comment":"pirate-radio acme"}]}
EOF
rm -f "$PC/ctl/log"
hook begin dns-01 mayhem.router.example.com tok AUTHVALUE
check "letsencrypt: hook: leftover records of ours are deleted" [ "$(grep -c '^DELETE ' "$PC/ctl/log")" = 2 ]
check "letsencrypt: hook: both of them" [ "$(grep '^DELETE ' "$PC/ctl/log" | sed 's#.*/##; s/ *$//' | tr '\n' ' ')" = "old1 old2 " ]
check "letsencrypt: hook: and nobody else's" [ -z "$(grep other1 "$PC/ctl/log")" ]
check "letsencrypt: hook: the leftovers go before the new record" [ "$(grep -n '^POST ' "$PC/ctl/log" | cut -d: -f1)" -gt "$(grep -n 'old2' "$PC/ctl/log" | cut -d: -f1)" ]
hook "done" dns-01 mayhem.router.example.com tok AUTHVALUE
# Name servers that never show the record: it goes on after its tries (it asked more than once)
rm -f "$PC/ctl/ns-has" "$PC/ctl/nslookup.log" "$PC/ctl/records.json"
check "letsencrypt: hook: goes on when the name servers do not show it in time" hook begin dns-01 mayhem.router.example.com tok AUTHVALUE
check "letsencrypt: hook: having asked them more than once" [ "$(grep -c '^-type=TXT' "$PC/ctl/nslookup.log")" -ge 2 ]
hook "done" dns-01 mayhem.router.example.com tok AUTHVALUE
rm -f "$PC/cert/cloudflare"
check "letsencrypt: hook: with no token saved, declines" sh -c "! env PIRATE_CERT_DIR='$PC/cert' PIRATE_CERT_FETCH='$PC/bin/cf-fetch' /usr/libexec/pirate-cert-hook begin dns-01 mayhem.router.example.com tok AUTHVALUE"
check "letsencrypt: hook: the token was never in any argument but the header" [ -z "$(grep LEAK "$PC/ctl/log")" ]
pc2 clear > /dev/null 2>&1

# The rpcd plugin hands the token on in standard input, never in an argument
rm -f "$PC/ctl/tool.log"
echo '{"domain":"router.example.com","token":"'"$SECRET"'","zone":""}' | env PIRATE_CERT="$PC/bin/tool" PC_CTL="$PC/ctl" sh /usr/libexec/rpcd/pirate.cert call set > /dev/null
check "letsencrypt: plugin: set gives the tool the domain as its only argument" [ "$(sed -n 1p "$PC/ctl/tool.log")" = "ARGS: set router.example.com" ]
check "letsencrypt: plugin: and the token and zone on standard input" [ "$(sed -n 2p "$PC/ctl/tool.log")" = "token=$SECRET" -a "$(sed -n 3p "$PC/ctl/tool.log")" = "zone=" ]
rm -f "$PC/ctl/tool.log"
echo '{"accept_terms":true,"staging":true}' | env PIRATE_CERT="$PC/bin/tool" PC_CTL="$PC/ctl" sh /usr/libexec/rpcd/pirate.cert call issue > /dev/null
check "letsencrypt: plugin: issue with the terms accepted, on the test server" [ "$(cat "$PC/ctl/tool.log")" = "ARGS: start --accept-terms --staging" ]
rm -f "$PC/ctl/tool.log"
echo '{}' | env PIRATE_CERT="$PC/bin/tool" PC_CTL="$PC/ctl" sh /usr/libexec/rpcd/pirate.cert call issue > /dev/null
check "letsencrypt: plugin: issue without the terms passes none on" [ "$(cat "$PC/ctl/tool.log")" = "ARGS: start" ]
rm -f "$PC/ctl/tool.log"
env PIRATE_CERT="$PC/bin/tool" PC_CTL="$PC/ctl" sh /usr/libexec/rpcd/pirate.cert call clear > /dev/null
check "letsencrypt: plugin: clear" [ "$(cat "$PC/ctl/tool.log")" = "ARGS: clear" ]
sh /usr/libexec/rpcd/pirate.cert list > "$MM/list.json"
check "letsencrypt: plugin: list offers set, issue and clear" jsonfilter -i "$MM/list.json" -e '@.set' -e '@.issue' -e '@.clear' -q
check "letsencrypt: ACL: status is the only reading" [ "$(jsonfilter -i /usr/share/rpcd/acl.d/pirate-cert.json -e '@["pirate-cert"].read.ubus["pirate.cert"][*]')" = status ]
check "letsencrypt: ACL: set, issue and clear are writes" [ "$(jsonfilter -i /usr/share/rpcd/acl.d/pirate-cert.json -e '@["pirate-cert"].write.ubus["pirate.cert"][*]' | sort | tr '\n' ' ')" = "clear issue set " ]
check "letsencrypt: the page asks for them" grep -q 'call("pirate.cert", "set"' /www/app.js

# The server: its own uhttpd, ChaCha20 only (no AES hardware here), restarted when the pair changes
mkdir -p "$MM/cert-init"
echo crt > "$MM/cert-init/server.crt"
echo key > "$MM/cert-init/server.key"
rm -f "$MM/procd.log" "$MM/verify.log"
cat > "$MM/bin/verify-stub" <<'EOF'
#!/bin/sh
echo "$*" >> "$MM_VLOG"
ls "/proc/$$/fd" 2> /dev/null | tr '\n' ' ' >> "$MM_VLOG.fds"
EOF
chmod 755 "$MM/bin/verify-stub"
MM_VLOG=$MM/verify.log
export MM_VLOG
(
	# shellcheck disable=SC2329
	procd_open_instance() { :; }
	# shellcheck disable=SC2329
	procd_close_instance() { :; }
	# shellcheck disable=SC2329
	procd_set_param() { echo "$*" >> "$MM/procd.log"; }
	PIRATE_CERT_DIR=$MM/cert-init
	PIRATE_MAYHEM_RUN=$MM/run-init
	PIRATE_MAYHEM_MOUNT=$MM/mnt
	PIRATE_MAYHEM_SHARE=/usr/share/pirate-mayhem
	PIRATE_MAYHEM_TOOL=$MM/bin/verify-stub
	# Locks held, as procd's (fd 1000) and a script's own (fd 9) would be
	# shellcheck disable=SC3023
	exec 1000> "$MM/fd1000"
	exec 9> "$MM/fd9"
	# shellcheck disable=SC1091
	. /etc/init.d/pirate-mayhem
	start_service
)
sleep 1
check "init: it runs uhttpd in the foreground, from its own web root" grep -q "^command /usr/sbin/uhttpd -f -h $MM/run-init/www " "$MM/procd.log"
check "init: the web root is made in RAM, with the page that sends the browser on" [ -f "$MM/run-init/www/index.html" ]
check "init: it makes no link to the copy: pirate-mayhem verify does, when the copy matches its list" [ ! -e "$MM/run-init/www/mayhem-mobile" ]
check "init: and it asks for that look" [ "$(cat "$MM/verify.log" 2> /dev/null)" = verify ]
check "init: in the background, without procd's lock (fd 1000) or the script's (fd 9), so a reload is not held up by it" [ -s "$MM/verify.log.fds" -a -z "$(grep -w -e 1000 -e 9 "$MM/verify.log.fds")" ]
check "init: and no cgi-bin folder, which uhttpd would take for CGI" [ ! -e "$MM/run-init/www/cgi-bin" ]
check "init: on 8443, IPv4 and IPv6, HTTPS with the pair" grep -q -e '-s 0.0.0.0:8443 -s \[::\]:8443 -C '"$MM"'/cert-init/server.crt -K '"$MM"'/cert-init/server.key' "$MM/procd.log"
check "init: only ChaCha20-Poly1305 is offered" grep -q -e '-P TLS1-3-CHACHA20-POLY1305-SHA256:TLS-ECDHE-ECDSA-WITH-CHACHA20-POLY1305-SHA256:TLS-ECDHE-RSA-WITH-CHACHA20-POLY1305-SHA256 ' "$MM/procd.log"
check "init: no listings, the RFC 1918 filter, keepalives, timeouts" grep -q -e ' -D -R -k 20 -A 1 -T 30 -N 20 -n 3$' "$MM/procd.log"
check "init: no ubus or Lua, and no restriction on following the link to the card" [ -z "$(grep -e ' -x ' -e ' -u ' -e ' -l ' -e ' -S ' "$MM/procd.log")" ]
check "init: it restarts when the certificate or key changes" grep -q "^file $MM/cert-init/server.crt $MM/cert-init/server.key" "$MM/procd.log"
check "init: and comes back if it dies" grep -q '^respawn' "$MM/procd.log"
if have_ssl; then
	rm -rf "$MM/cert-init2"
	(
		# shellcheck disable=SC2329
		procd_open_instance() { :; }
		# shellcheck disable=SC2329
		procd_close_instance() { :; }
		# shellcheck disable=SC2329
		procd_set_param() { :; }
		PIRATE_CERT_DIR=$MM/cert-init2
		PIRATE_MAYHEM_RUN=$MM/run-init2
		PIRATE_MAYHEM_MOUNT=$MM/mnt
		PIRATE_MAYHEM_SHARE=/usr/share/pirate-mayhem
		PIRATE_MAYHEM_TOOL=/bin/true
		export PIRATE_CERT_DIR
		# shellcheck disable=SC1091
		. /etc/init.d/pirate-mayhem
		start_service
	)
	check "init: with no pair, it makes one before it starts" [ -s "$MM/cert-init2/server.crt" -a -s "$MM/cert-init2/server.key" ]
fi
check "cert: with no certificate, status says so" [ "$(env PIRATE_NSLOOKUP=false PIRATE_CERT_DIR="$MM/no-cert" pirate-cert status | jsonfilter -e '@.present')" = false ]
check "cert: the keep.d file keeps /etc/pirate-cert" grep -qx /etc/pirate-cert/ /lib/upgrade/keep.d/pirate-cert

echo "# ESP32 boards (pirate-esp)"
pe() { pirate-esp "$@" 2> /dev/null | jsonfilter -e '@.error'; }
check "esp: runs, and says how it is used" sh -c 'pirate-esp 2>&1 | grep -q "^usage: pirate-esp identify"; [ $? = 0 ] && { pirate-esp > /dev/null 2>&1; [ $? = 2 ]; }'
check "esp: no board there, said so" [ "$(pe identify /dev/no-such-tty)" = "can't open /dev/no-such-tty: No such file or directory" ]
check "esp: an offset not on a 4 KB boundary is refused before anything is touched" [ "$(pe flash /dev/no-such-tty 0x10001 /etc/hostname)" = "0x10001: not an offset in flash on a 4 KB boundary" ]
check "esp: md5 of nothing is refused" [ "$(pe md5 /dev/no-such-tty 0 0)" = "0 0: not a part of flash (an offset and a size, within 16 MB)" ]

echo "# phone (an Android phone on the USB port; pirate-phone)"
PH="$T/phone"
mkdir -p "$PH/bin"
export PH_LOG="$PH/calls.log"
: > "$PH_LOG"

# Fake sysfs: a phone in a file-transfer composition (MTP still-image + ADB).
# USB interfaces are children of the device node, as in real sysfs.
PS="$PH/sys/bus/usb/devices"
mkdir -p "$PS/1-1/1-1:1.0" "$PS/1-1/1-1:1.1"
echo 18d1 > "$PS/1-1/idVendor"; echo 4ee2 > "$PS/1-1/idProduct"
echo 1 > "$PS/1-1/bConfigurationValue"; echo 2 > "$PS/1-1/bNumInterfaces"
echo 06 > "$PS/1-1/1-1:1.0/bInterfaceClass"; echo 01 > "$PS/1-1/1-1:1.0/bInterfaceSubClass"; echo 01 > "$PS/1-1/1-1:1.0/bInterfaceProtocol"
printf MTP > "$PS/1-1/1-1:1.0/interface"
echo ff > "$PS/1-1/1-1:1.1/bInterfaceClass"; echo 42 > "$PS/1-1/1-1:1.1/bInterfaceSubClass"; echo 01 > "$PS/1-1/1-1:1.1/bInterfaceProtocol"
# cdc_ncm "loaded", so tethering shows as supported; nothing else is
mkdir -p "$PH/sys/module/cdc_ncm"

# A second sysfs: a phone in USB-tethering (CDC NCM + CDC Data + ADB)
PS2="$PH/sys2/bus/usb/devices"
mkdir -p "$PS2/2-1/2-1:1.0" "$PS2/2-1/2-1:1.1" "$PS2/2-1/2-1:1.2"
echo 18d1 > "$PS2/2-1/idVendor"; echo 4ef3 > "$PS2/2-1/idProduct"
echo 1 > "$PS2/2-1/bConfigurationValue"; echo 3 > "$PS2/2-1/bNumInterfaces"
echo ff > "$PS2/2-1/2-1:1.0/bInterfaceClass"; echo 42 > "$PS2/2-1/2-1:1.0/bInterfaceSubClass"; echo 01 > "$PS2/2-1/2-1:1.0/bInterfaceProtocol"
echo 02 > "$PS2/2-1/2-1:1.1/bInterfaceClass"; echo 0d > "$PS2/2-1/2-1:1.1/bInterfaceSubClass"; echo 00 > "$PS2/2-1/2-1:1.1/bInterfaceProtocol"
echo 0a > "$PS2/2-1/2-1:1.2/bInterfaceClass"; echo 00 > "$PS2/2-1/2-1:1.2/bInterfaceSubClass"; echo 01 > "$PS2/2-1/2-1:1.2/bInterfaceProtocol"

# A fake adb: a ready Wi-Fi transport, the few props/commands the tool asks,
# and a directory listing with a space in a name and a subfolder.
cat > "$PH/bin/adb" <<'EOF'
#!/bin/sh
echo "adb $*" >> "${PH_LOG:-/dev/null}"
[ "$1" = devices ] && { printf '10.0.0.9:5555\tdevice\n'; exit 0; }
cmd=
while [ $# -gt 0 ]; do case "$1" in shell|exec-out) shift; cmd=$1; break ;; esac; shift; done
case "$cmd" in
	"svc usb getFunctions") echo mtp ;;
	"getprop ro.product.model") echo "Pixel 6a" ;;
	"getprop ro.build.version.release") echo 17 ;;
	"dumpsys battery") echo "  level: 84" ;;
	"ls -lA "*) printf 'total 8\n-rw-rw---- 1 u0 media_rw 46159 2024-11-11 13:52 my notes.txt\ndrwxrwx--- 2 u0 media_rw 3452 2026-01-01 00:00 DCIM\n-rw-rw---- 1 u0 media_rw 28206 2024-11-11 13:39 song.mp3\n' ;;
esac
exit 0
EOF
chmod +x "$PH/bin/adb"
# A fake adb with no device, to test the sysfs-only path
cat > "$PH/bin/adb-none" <<'EOF'
#!/bin/sh
[ "$1" = devices ] && echo "List of devices attached"
exit 0
EOF
chmod +x "$PH/bin/adb-none"

phn() { PIRATE_SYSFS="$PH/sys" PIRATE_PHONE_ADB="$PH/bin/adb" pirate-phone "$@"; }
phn status > "$PH/status.json"
check "phone: a phone is present" [ "$(jsonfilter -i "$PH/status.json" -e '@.present')" = true ]
check "phone: vendor named from the id" [ "$(jsonfilter -i "$PH/status.json" -e '@.vendor')" = Google ]
check "phone: mode mtp from the product id, no adb" [ "$(jsonfilter -i "$PH/status.json" -e '@.mode')" = mtp ]
check "phone: status carries no adb object" [ -z "$(jsonfilter -i "$PH/status.json" -e '@.adb')" ]
check "phone: tethering shows supported (cdc_ncm present)" [ "$(jsonfilter -i "$PH/status.json" -e '@.supports.tether')" = true ]
check "phone: MIDI shows unsupported (no snd-usb-audio)" [ "$(jsonfilter -i "$PH/status.json" -e '@.supports.midi')" = false ]
check "phone: webcam unsupported without the uvcvideo module" [ "$(jsonfilter -i "$PH/status.json" -e '@.supports.webcam')" = false ]
mkdir -p "$PH/sys/module/uvcvideo"
phn status > "$PH/status-uvc.json"
check "phone: webcam supported once uvcvideo loads, even with no /dev/video0" [ "$(jsonfilter -i "$PH/status-uvc.json" -e '@.supports.webcam')" = true ]
rm -rf "$PH/sys/module/uvcvideo"

phn files /sdcard > "$PH/ls.json"
check "phone: a folder lists its entries" [ "$(jsonfilter -i "$PH/ls.json" -e '@.entries[*].name' | wc -l)" = 3 ]
check "phone: a name with a space survives" grep -q "my notes.txt" "$PH/ls.json"
check "phone: a directory is flagged" [ "$(jsonfilter -i "$PH/ls.json" -e '@.entries[@.name="DCIM"].dir')" = true ]
check "phone: a file keeps its size" [ "$(jsonfilter -i "$PH/ls.json" -e '@.entries[@.name="song.mp3"].size')" = 28206 ]

check "phone: mode is mtp with no adb available at all" [ "$(PIRATE_SYSFS="$PH/sys" PIRATE_PHONE_ADB="$PH/bin/adb-none" pirate-phone status | jsonfilter -e '@.mode')" = mtp ]
check "phone: tethering composition read from sysfs" [ "$(PIRATE_SYSFS="$PH/sys2" PIRATE_PHONE_ADB="$PH/bin/adb-none" pirate-phone status | jsonfilter -e '@.mode')" = tether ]
check "phone: no phone -> present false" [ "$(PIRATE_SYSFS="$T" PIRATE_PHONE_ADB="$PH/bin/adb-none" pirate-phone status | jsonfilter -e '@.present')" = false ]

# PTP uses the same 06/01 still-image class as MTP; the product id tells them apart.
PS3="$PH/sys3/bus/usb/devices"; mkdir -p "$PS3/3-1/3-1:1.0"
echo 18d1 > "$PS3/3-1/idVendor"; echo 4ee6 > "$PS3/3-1/idProduct"
echo 06 > "$PS3/3-1/3-1:1.0/bInterfaceClass"; echo 01 > "$PS3/3-1/3-1:1.0/bInterfaceSubClass"; echo 01 > "$PS3/3-1/3-1:1.0/bInterfaceProtocol"
check "phone: ptp told apart from mtp by product id" [ "$(PIRATE_SYSFS="$PH/sys3" PIRATE_PHONE_ADB="$PH/bin/adb-none" pirate-phone status | jsonfilter -e '@.mode')" = ptp ]

# A function isn't visible inside sh -c, so these inline the fake environment
# (no spaces in the paths). The pipelines need a sub-shell.
PHX="PIRATE_SYSFS=$PH/sys PIRATE_PHONE_ADB=$PH/bin/adb"
check "phone: an unknown mode is refused" sh -c "$PHX pirate-phone set_mode nope | jsonfilter -e '@.error' | grep -q 'unknown mode'"
: > "$PH_LOG"
phn set_mode webcam > /dev/null
check "phone: switching to webcam asks adb for uvc" grep -q "setFunctions uvc" "$PH_LOG"
check "phone: switching to tethering asks adb for ncm" sh -c "$PHX pirate-phone set_mode tether >/dev/null; grep -q 'setFunctions ncm' '$PH_LOG'"
check "phone: a file path outside shared storage is refused" sh -c "$PHX pirate-phone pull /etc/passwd | jsonfilter -e '@.error' | grep -q 'not allowed'"
check "phone: a bad folder path is refused" sh -c "$PHX pirate-phone files /etc | jsonfilter -e '@.error' | grep -q 'not allowed'"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
