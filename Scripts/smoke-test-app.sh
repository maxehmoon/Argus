#!/bin/zsh

set -euo pipefail

if (( $# != 1 )); then
    echo "Usage: $0 /path/to/Argus.app" >&2
    exit 64
fi

app_bundle="$1"
app_executable="${app_bundle}/Contents/MacOS/Argus"
if [[ ! -x "${app_executable}" ]]; then
    echo "Argus executable not found in ${app_bundle}." >&2
    exit 1
fi

/usr/bin/codesign --verify --deep --strict "${app_bundle}"

machine_arch="$(/usr/bin/uname -m)"
if [[ "${machine_arch}" == x86_64 && "$(/usr/sbin/sysctl -in hw.optional.arm64 2>/dev/null)" == 1 ]]; then
    machine_arch=arm64
fi
echo "Checking Argus on macOS $(/usr/bin/sw_vers -productVersion) (${machine_arch})."

# An alarm remains active after exec and bounds the test even if AppKit hangs.
/usr/bin/perl -e '
    $SIG{ALRM} = "DEFAULT";
    alarm(30);
    exec @ARGV or die "Could not launch Argus: $!\n";
' /usr/bin/arch "-${machine_arch}" "${app_executable}" --smoke-test
