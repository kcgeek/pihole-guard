#!/usr/bin/env bash
# shellcheck disable=SC2015  # P/F/W always succeed, so A && P || F is safe here
# Check filtering from a device on your network (Linux or macOS; needs dig).
#   ./scripts/test.sh <pihole-ip>
# Results reflect THIS device's group: a device in "ai-allowed" will see AI
# services resolve, which is expected.
set -uo pipefail

S=${1:?Usage: test.sh <pihole-ip>}
command -v dig >/dev/null || { echo "dig is required (Ubuntu: apt install dnsutils)"; exit 2; }

pass=0; fail=0; warnc=0
P() { printf '  \e[32mPASS\e[0m %s\n' "$*"; pass=$((pass+1)); }
F() { printf '  \e[31mFAIL\e[0m %s\n' "$*"; fail=$((fail+1)); }
W() { printf '  \e[33mWARN\e[0m %s\n' "$*"; warnc=$((warnc+1)); }

ans()    { dig +time=3 +tries=1 +short "@$1" "$2" A 2>/dev/null | grep -E '^[0-9.]+$' | head -1; }
status() { dig +time=4 +tries=1 "@$1" "$2" A 2>/dev/null | grep -o 'status: [A-Z]*' | cut -d' ' -f2; }
blocked() { [[ $(ans "$S" "$1") == 0.0.0.0 ]]; }

echo "Testing Pi-hole at $S"

echo "Basic resolution"
for d in example.com www.google.com www.bing.com wikipedia.org; do
    a=$(ans "$S" "$d")
    if [[ -n $a && $a != 0.0.0.0 ]]; then P "$d resolves ($a)"; else F "$d does not resolve (got '${a:-nothing}')"; fi
done

echo "Ads and trackers"
for d in adnxs.com pagead2.googlesyndication.com scorecardresearch.com; do
    blocked "$d" && P "$d blocked" || F "$d NOT blocked"
done

echo "Smart TV telemetry"
for d in ads.lgtvcommon.com ad.lgappstv.com ad.nextlgsdp.com samsung-com.112.2o7.net; do
    blocked "$d" && P "$d blocked" || F "$d NOT blocked"
done

echo "AI services (blocked for Default and strict groups)"
ai_open=0
for d in chatgpt.com api.openai.com gemini.google.com claude.ai copilot.microsoft.com perplexity.ai; do
    if blocked "$d"; then P "$d blocked"; else W "$d resolves (fine if this device is in ai-allowed)"; ai_open=1; fi
done
[[ $ai_open == 1 ]] && echo "       Google and Bing search should still work above; only their AI hosts are blocked."

echo "DNSSEC (validated by Unbound)"
[[ $(status "$S" fail01.dnssec.works) == SERVFAIL ]] \
    && P "bad signature rejected (fail01.dnssec.works -> SERVFAIL)" \
    || F "fail01.dnssec.works was not rejected: DNSSEC validation is off"
a=$(ans "$S" dnssec.works); [[ -n $a ]] && P "signed domain resolves (dnssec.works)" || W "dnssec.works did not resolve"

echo "Bypass protection"
for d in dns.google cloudflare-dns.com mozilla.cloudflare-dns.com dns.quad9.net; do
    blocked "$d" && P "DoH server $d blocked" || F "DoH server $d NOT blocked"
done
[[ $(status "$S" use-application-dns.net) == NXDOMAIN ]] \
    && P "Firefox canary returns NXDOMAIN (Firefox keeps using Pi-hole)" \
    || W "use-application-dns.net not NXDOMAIN"

# Hard-coded DNS: ask Google directly. With router redirect rules, Pi-hole answers anyway.
a=$(ans 8.8.8.8 adnxs.com)
if [[ $a == 0.0.0.0 ]]; then
    P "query sent to 8.8.8.8 was redirected to Pi-hole (router rules work)"
elif [[ -z $a ]]; then
    P "direct DNS to 8.8.8.8 is blocked by the router"
else
    F "query sent to 8.8.8.8 bypassed Pi-hole ($a); add the rules in router/README.md"
fi

if dig -h 2>&1 | grep -q '+\[no\]tls'; then
    if dig +tls +time=4 +tries=1 +short @1.1.1.1 example.com A >/dev/null 2>&1 \
       && [[ -n $(dig +tls +time=4 +tries=1 +short @1.1.1.1 example.com A 2>/dev/null) ]]; then
        F "DNS-over-TLS to 1.1.1.1:853 works, so devices can bypass Pi-hole; block port 853 on the router"
    else
        P "DNS-over-TLS (port 853) is blocked"
    fi
else
    W "this dig has no +tls support; skipped the port 853 check"
fi

echo "Web admin"
if command -v curl >/dev/null; then
    code=$(curl --noproxy "*" -sk -o /dev/null -w '%{http_code}' --max-time 5 "https://$S/admin/")
    [[ $code =~ ^(200|302|301)$ ]] && P "https://$S/admin reachable (HTTP $code)" || F "web admin not reachable (HTTP $code)"
fi

echo
echo "Passed $pass, failed $fail, warnings $warnc"
[[ $fail -eq 0 ]]
