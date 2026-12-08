#!/usr/bin/env bash
# Build-time CPU frequency cap, applied in the kernel's built-in cpufreq core.
#
# Design (v3): clamp policy->max in cpufreq_set_policy() (drivers/cpufreq/cpufreq.c).
# Every change of the frequency limits - thermal, Android power services, sysfs, vendor
# modules - ends in that function, so the clamp cannot be raised from userspace.
# Nothing else is touched: the frequency table, the OPPs, the Energy Model, cpuinfo
# min/max and the CPU capacities stay exactly as the ROM's own modules (sched-walt,
# qcom-cpufreq-hw, ...) expect. This is the same state as writing scaling_max_freq,
# but permanent. (v1/v2 shrank the tables and capacities, which the ROM's scheduler
# module did not tolerate.)
#
# Inputs (env, kHz; empty = leave that cluster untouched):
#   BIG_MAX_KHZ, PRIME_MAX_KHZ, BIG_CPU (default 4), PRIME_CPU (default 7)
# With both caps empty this script does nothing.
set -euo pipefail

KERNEL_DIR="${KERNEL_DIR:-kernel-source}"
BIG_MAX_KHZ="${BIG_MAX_KHZ:-}"
PRIME_MAX_KHZ="${PRIME_MAX_KHZ:-}"
BIG_CPU="${BIG_CPU:-4}"
PRIME_CPU="${PRIME_CPU:-7}"

if [[ -z "${BIG_MAX_KHZ}" && -z "${PRIME_MAX_KHZ}" ]]; then
    echo "No CPU frequency cap requested; leaving cpufreq core untouched."
    exit 0
fi

# Lowest real step of each cluster (from the device's scaling_available_frequencies).
BIG_MIN_KHZ="${BIG_MIN_KHZ:-633600}"
PRIME_MIN_KHZ="${PRIME_MIN_KHZ:-787200}"

check() {  # name value min
    local name="$1" value="$2" min="$3"
    [[ -z "${value}" ]] && return 0
    if ! [[ "${value}" =~ ^[0-9]+$ ]]; then
        echo "::error::${name}='${value}' is not a number (use kHz, e.g. 2227200)"; exit 1
    fi
    if (( value < 100000 )); then
        echo "::error::${name}=${value} looks like MHz; use kHz (e.g. 2227200)"; exit 1
    fi
    if (( value < min )); then
        echo "::error::${name}=${value} is below the cluster's lowest step (${min} kHz)"; exit 1
    fi
}
check BIG_MAX_KHZ "${BIG_MAX_KHZ}" "${BIG_MIN_KHZ}"
check PRIME_MAX_KHZ "${PRIME_MAX_KHZ}" "${PRIME_MIN_KHZ}"

SRC="${KERNEL_DIR}/drivers/cpufreq/cpufreq.c"
[[ -f "${SRC}" ]] || { echo "::error::${SRC} not found"; exit 1; }

SRC="${SRC}" BIG_MAX_KHZ="${BIG_MAX_KHZ:-0}" PRIME_MAX_KHZ="${PRIME_MAX_KHZ:-0}" \
BIG_CPU="${BIG_CPU}" PRIME_CPU="${PRIME_CPU}" python3 - <<'PY'
import os, sys, pathlib

p = pathlib.Path(os.environ["SRC"])
t = p.read_text()

if "QCOM_CPUFREQ_CAP" in t:
    print("cpufreq cap already applied; nothing to do")
    sys.exit(0)

def sub(old, new):
    global t
    n = t.count(old)
    if n != 1:
        print(f"::error::cpufreq cap: anchor found {n} times (need exactly 1):\n{old}")
        sys.exit(1)
    t = t.replace(old, new, 1)

big, prime = os.environ["BIG_MAX_KHZ"], os.environ["PRIME_MAX_KHZ"]
bigcpu, primecpu = os.environ["BIG_CPU"], os.environ["PRIME_CPU"]

sub('''static int cpufreq_set_policy(struct cpufreq_policy *policy,
\t\t\t      struct cpufreq_governor *new_gov,
\t\t\t      unsigned int new_pol)
{''', f'''/* QCOM_CPUFREQ_CAP: build-time per-cluster maximum frequency (kHz), 0 = none */
#define QCOM_CPUFREQ_CAP_BIG_CPU\t{bigcpu}
#define QCOM_CPUFREQ_CAP_PRIME_CPU\t{primecpu}
#define QCOM_CPUFREQ_CAP_BIG_KHZ\t{big}U
#define QCOM_CPUFREQ_CAP_PRIME_KHZ\t{prime}U

static unsigned int qcom_cpufreq_cap_khz(struct cpufreq_policy *policy)
{{
\tif (cpumask_test_cpu(QCOM_CPUFREQ_CAP_PRIME_CPU, policy->related_cpus) ||
\t    cpumask_test_cpu(QCOM_CPUFREQ_CAP_PRIME_CPU, policy->cpus))
\t\treturn QCOM_CPUFREQ_CAP_PRIME_KHZ;
\tif (cpumask_test_cpu(QCOM_CPUFREQ_CAP_BIG_CPU, policy->related_cpus) ||
\t    cpumask_test_cpu(QCOM_CPUFREQ_CAP_BIG_CPU, policy->cpus))
\t\treturn QCOM_CPUFREQ_CAP_BIG_KHZ;
\treturn 0;
}}

static int cpufreq_set_policy(struct cpufreq_policy *policy,
\t\t\t      struct cpufreq_governor *new_gov,
\t\t\t      unsigned int new_pol)
{{''')

sub('''\tnew_data.max = freq_qos_read_value(&policy->constraints, FREQ_QOS_MAX);
''', '''\tnew_data.max = freq_qos_read_value(&policy->constraints, FREQ_QOS_MAX);

\t{
\t\tunsigned int cap = qcom_cpufreq_cap_khz(policy);

\t\tif (cap && new_data.max > cap) {
\t\t\tpr_info_once("cpufreq: build-time max caps active (first: CPU%u -> %u kHz)\\n",
\t\t\t\t     policy->cpu, cap);
\t\t\tnew_data.max = cap;
\t\t}
\t}
''')

p.write_text(t)
print("cpufreq cap applied")
PY
echo "cpufreq cap: big=${BIG_MAX_KHZ:-none} kHz (cpu${BIG_CPU}), prime=${PRIME_MAX_KHZ:-none} kHz (cpu${PRIME_CPU})"
