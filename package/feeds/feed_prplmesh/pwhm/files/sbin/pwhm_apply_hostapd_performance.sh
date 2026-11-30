#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: ISC
#

set -eu
set -f

case "${1-}" in
    '') dry_run=0 ;;
    --dry-run) dry_run=1 ;;
    --help|-h) echo "Usage: $0 [--dry-run]"; exit 0 ;;
    *) echo "Usage: $0 [--dry-run]" >&2; exit 1 ;;
esac
[ "$#" -le 1 ] || { echo 'Too many arguments.' >&2; exit 1; }
command -v ubus-cli >/dev/null 2>&1 || { echo 'ubus-cli is required.' >&2; exit 1; }

# Run a DM command. Check the output because ubus-cli can report an error
# without returning a nonzero exit status. The -l option prints bare values.
dm() {
    result=$(ubus-cli -l "$1" 2>&1) || { echo "$result" >&2; exit 1; }
    case "$result" in
        *ERROR:*|*'No data found'*) echo "$result" >&2; exit 1 ;;
    esac
    printf '%s\n' "$result" | sed '/^[[:space:]]*$/d'
}

# Each set_dm line below is one setting (or a related group of settings).
# With --dry-run, print the command instead of applying it.
set_dm() {
    printf "ubus-cli -l '%s'\n" "$1"
    if [ "$dry_run" -eq 0 ]; then
        dm "$1" >/dev/null
    fi
}

# 1. Find the radios. Instance numbers are discovered, not hardcoded.
radios=$(dm 'resolve WiFi.Radio.*.') || exit 1
[ -n "$radios" ] || { echo 'No radios found. Start PWHM first.' >&2; exit 1; }
configured=0
for radio in $radios; do
    band=$(dm "${radio}OperatingFrequencyBand?") || exit 1
    case "$band" in
        2.4GHz|5GHz|6GHz) configured=1 ;;
        '') echo "Cannot read the band of $radio" >&2; exit 1 ;;
        *) continue ;;
    esac

    # Settings shared by all three bands.
    set_dm "${radio}ExplicitBeamFormingEnabled=true"
    set_dm "${radio}ImplicitBeamFormingEnabled=true"
    set_dm "${radio}MultiUserMIMOEnabled=true"
    set_dm "${radio}ACS.QacsEnable=false"
    set_dm "${radio}IEEE80211ax.PSRDisallowed=true"

    # 2. Apply the settings specific to this radio's band.
    case "$band" in
        2.4GHz)
            set_dm "${radio}IEEE80211ax.BssColor=15"
            set_dm "${radio}ACS.ChannelList=\"1-11\""
            ;;
        5GHz)
            set_dm "${radio}IEEE80211hEnabled=true"
            set_dm "${radio}IEEE80211ax.BssColor=31"
            set_dm "${radio}ACS.ChannelList=\"36-165\""
            ;;
        6GHz)
            set_dm "${radio}IEEE80211hEnabled=true"
            set_dm "${radio}IEEE80211ax.BssColor=60"
            set_dm "${radio}ACS.ChannelList=\"1-233\""
            ;;
    esac
done
[ "$configured" -eq 1 ] || { echo 'No 2.4/5/6 GHz radios found.' >&2; exit 1; }

# 3. All APs on these bands use the same settings, including guest/backhaul APs.
aps=$(dm 'resolve WiFi.AccessPoint.*.') || exit 1
for ap in $aps; do
    # Read AP -> SSID -> radio separately. References may start with Device.;
    # remove that prefix so all ubus queries use the WiFi. object.
    ssid=$(dm "${ap}SSIDReference?") || exit 1
    if [ -z "$ssid" ]; then
        echo "Skipping $ap: no SSID assigned." >&2
        continue
    fi
    ssid=${ssid#Device.}
    case "$ssid" in
        WiFi.SSID.*) ssid="${ssid%.}." ;;
        *) echo "${ap}SSIDReference is invalid: '$ssid'" >&2; exit 1 ;;
    esac

    radio=$(dm "${ssid}LowerLayers?") || exit 1
    if [ -z "$radio" ]; then
        echo "Skipping $ap: $ssid has no radio assigned." >&2
        continue
    fi
    radio=${radio#Device.}
    case "$radio" in
        WiFi.Radio.*) radio="${radio%.}." ;;
        *) echo "${ssid}LowerLayers is invalid: '$radio' (AP: $ap)" >&2; exit 1 ;;
    esac

    band=$(dm "${radio}OperatingFrequencyBand?") || exit 1
    case "$band" in
        2.4GHz|5GHz|6GHz) ;;
        '') echo "Cannot find the radio band for $ap" >&2; exit 1 ;;
        *) continue ;;
    esac

    set_dm "${ap}IEEE80211kEnabled=false"
    set_dm "${ap}MBOEnable=false"
    set_dm "${ap}WMMEnable=true"
    set_dm "${ap}UAPSDEnable=true"
    set_dm "${ap}WDSEnable=true"
    set_dm "${ap}Qbss.Enable=true"
    set_dm "${ap}Qbss.ChanUtilAvgPeriod=600"
    set_dm "${ap}Qbss.BssLoadUpdatePeriod=10"
    set_dm "${ap}IEEE80211u.QoSMapSet=\"0,0,2,16,1,1,255,255,18,22,24,38,40,40,44,46,48,56\""

    # Set mode, MFP and password together so security validation sees all three.
    set_dm "${ap}Security.{MFPConfig=\"Required\"}"
done

if [ "$dry_run" -eq 1 ]; then
    echo 'Preview complete. No settings changed.'
else
    echo 'Settings applied Successfully.'
fi
