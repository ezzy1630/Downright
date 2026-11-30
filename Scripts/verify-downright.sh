#!/bin/bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

usage() {
    echo "Usage: Scripts/verify-downright.sh OWNER/REPO BRANCH EXPECTED_SHA [RUN_ID]" >&2
    echo "       Scripts/verify-downright.sh --fast" >&2
    exit 2
}

if [[ "$#" == 1 && "$1" == --fast ]]; then
    evidence="$(mktemp -d .build-verify-downright.XXXXXX)"
    exec python3 Scripts/ci-report.py --name fast --output "$evidence" -- Scripts/check-fast.sh
fi

[[ "$#" == 3 || "$#" == 4 ]] || usage
repo="$1"
branch="$2"
expected_sha="$3"
[[ "$repo" =~ ^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$ && "$expected_sha" =~ ^[0-9a-f]{40}$ ]] || usage
git check-ref-format "refs/heads/$branch" || usage

if [[ "$#" == 3 ]]; then
    published_sha="$(git ls-remote --exit-code --refs "https://github.com/$repo.git" "refs/heads/$branch" | cut -f1)"
    if [[ "$published_sha" != "$expected_sha" ]]; then
        echo "$repo branch $branch points to $published_sha, expected $expected_sha." >&2
        exit 1
    fi
    run_id="$(gh api --hostname github.com --method POST "repos/$repo/actions/workflows/ci.yml/dispatches" \
        --raw-field "ref=$branch" --field return_run_details=true --jq '.workflow_run_id')"
else
    run_id="$4"
fi

if [[ ! "$run_id" =~ ^[0-9]+$ ]]; then
    echo "Expected a numeric run ID. Check the workflow before dispatching again." >&2
    exit 1
fi
echo "Verifying $expected_sha at https://github.com/$repo/actions/runs/$run_id"

read_failures=0
last_status=
while :; do
    if ! run_details="$(gh api --hostname github.com "repos/$repo/actions/runs/$run_id" \
        --jq '[.head_sha, .head_branch, .path, .event, .status, (.conclusion // "-")] | @tsv' 2>&1)"; then
        # A new dispatch can return 404 before it is visible. Temporary server
        # errors can also happen midway through a run.
        read_failures=$((read_failures + 1))
        if [[ ! "$run_details" =~ HTTP[[:space:]](404|5[0-9]{2}) || "$read_failures" -ge 12 ]]; then
            printf '%s\n' "$run_details" >&2
            exit 1
        fi
        sleep 5
        continue
    fi
    read_failures=0

    IFS=$'\t' read -r actual_sha actual_branch workflow event status conclusion <<< "$run_details"
    if [[ "$actual_sha" != "$expected_sha" || "$actual_branch" != "$branch" ||
        "$workflow" != ".github/workflows/ci.yml" || "$event" != "workflow_dispatch" ]]; then
        echo "Run $run_id is $workflow ($event) on $actual_branch at $actual_sha." >&2
        echo "Expected a ci.yml dispatch on $branch at $expected_sha." >&2
        exit 1
    fi
    if [[ "$status" == completed ]]; then
        echo "CI completed: $conclusion"
        if [[ "$conclusion" == success ]]; then
            exit 0
        fi
        exit 1
    fi
    if [[ "$status" != "$last_status" ]]; then
        echo "CI status: $status"
        last_status="$status"
    fi
    sleep 10
done
