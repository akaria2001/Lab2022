
#!/usr/bin/env bash

set -o pipefail

PASSED=0
FAILED=0
SKIPPED=0
TESTED=0

POOL_PATH="/var/snap/lxd/common/lxd/storage-pools/default"
MOUNT_NS="/run/snapd/ns/lxd.mnt"
BTRFS="/snap/lxd/current/bin/btrfs"

check_result() {
    local description="$1"
    local expected="$2"
    local actual="$3"

    if [[ -n "$expected" && "$expected" == "$actual" ]]; then
        printf '\033[32mPASS\033[0m %-20s %s\n' \
            "$description" "$actual"
        ((PASSED+=1))
    else
        printf '\033[31mFAIL\033[0m %-20s Expected: %s | Actual: %s\n' \
            "$description" "${expected:-MISSING}" "${actual:-MISSING}"
        ((FAILED+=1))
    fi
}

run_guest() {
    local instance="$1"
    shift

    lxc exec "$instance" --mode=non-interactive -- "$@" </dev/null
}

sudo -v || exit 1

echo "===== COLLECTING BTRFS QUOTAS ====="

QUOTAS=$(sudo nsenter --mount="$MOUNT_NS" -- \
    "$BTRFS" qgroup show --raw -re "$POOL_PATH") || exit 1

INSTANCES=$(lxc list --format=csv -c n,s,t) || exit 1

while IFS=, read -r INSTANCE STATE TYPE <&3; do

    [[ "$INSTANCE" == lab-* ]] || continue

    if [[ "${TYPE,,}" != "container" ]]; then
        echo "SKIP: $INSTANCE is not a container"
        ((SKIPPED+=1))
        continue
    fi

    echo
    echo "=================================================="
    echo "$INSTANCE"
    echo "=================================================="

    if [[ "${STATE,,}" != "running" ]]; then
        check_result "Instance status" "RUNNING" "$STATE"
        continue
    fi

    ((TESTED+=1))

    # Read configured resource limits

    CPU=$(lxc config get "$INSTANCE" limits.cpu)
    RAM=$(lxc config get "$INSTANCE" limits.memory)
    PROCESSES=$(lxc config get "$INSTANCE" limits.processes)
    DISK=$(lxc config device get "$INSTANCE" root size)

    echo "Configured CPU:       $CPU"
    echo "Configured RAM:       $RAM"
    echo "Configured processes: $PROCESSES"
    echo "Configured disk:      $DISK"
    echo

    # Read actual kernel resource limits

    ACTUAL_CPU=$(run_guest "$INSTANCE" nproc)

    CPUSET=$(run_guest "$INSTANCE" \
        cat /sys/fs/cgroup/cpuset.cpus.effective)

    ACTUAL_RAM=$(run_guest "$INSTANCE" \
        cat /sys/fs/cgroup/memory.max)

    ACTUAL_PROCESSES=$(run_guest "$INSTANCE" \
        cat /sys/fs/cgroup/pids.max)

    PAGE_SIZE=$(run_guest "$INSTANCE" getconf PAGESIZE)

    # Test CPU allocation

    check_result "CPU allocation" "$CPU" "$ACTUAL_CPU"

    echo "Effective CPU set: $CPUSET"

    # Test memory allocation

    if RAM_BYTES=$(numfmt --from=si "${RAM%B}") &&
       [[ "$PAGE_SIZE" =~ ^[1-9][0-9]*$ ]]; then

        EXPECTED_RAM=$((RAM_BYTES / PAGE_SIZE * PAGE_SIZE))

        check_result "Memory (bytes)" \
            "$EXPECTED_RAM" "$ACTUAL_RAM"
    else
        check_result "Memory configuration" "valid" "invalid"
    fi

    # Test process limit

    check_result "Process limit" \
        "$PROCESSES" "$ACTUAL_PROCESSES"

    # Test Btrfs disk quota

    ACTUAL_DISK=$(printf '%s\n' "$QUOTAS" |
        awk -v path="containers/$INSTANCE" \
        '$NF == path {print $4}')

    if DISK_BYTES=$(numfmt --from=si "${DISK%B}"); then

        check_result "Disk quota (bytes)" \
            "$DISK_BYTES" "$ACTUAL_DISK"
    else
        check_result "Disk configuration" "valid" "invalid"
    fi

done 3<<< "$INSTANCES"

echo
echo "=================================================="
echo "                 TEST SUMMARY"
echo "=================================================="

printf "Containers tested:  %d\n" "$TESTED"
printf "Instances skipped:  %d\n" "$SKIPPED"
printf "Checks passed:      %d\n" "$PASSED"
printf "Checks failed:      %d\n" "$FAILED"
printf "Total checks:       %d\n" "$((PASSED + FAILED))"

echo "=================================================="

if ((FAILED == 0 && TESTED > 0)); then
    echo "ALL RESOURCE CHECKS PASSED"
    exit 0
else
    echo "RESOURCE VERIFICATION FAILED"
    exit 1
fi
