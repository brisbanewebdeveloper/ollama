#!/bin/bash
set -euo pipefail

merge_script=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/merge.sh
test_root=$(mktemp -d)
trap 'rm -rf -- "$test_root"' EXIT
git_bin=$(command -v git)
tee_bin=$(command -v tee)
export git_bin tee_bin
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
mkdir -- "$test_root/bin"
export PATH="$test_root/bin:$PATH"

cat > "$test_root/bin/make" <<'MAKE'
#!/bin/bash
set -euo pipefail
[[ $# == 0 && "$PWD" == "$fixture_repo" ]]
printf '%s\n' make >> "$fixture_state/events"
printf '%s\n' 'live build output'
case "$make_mode" in
    pass) exit 0 ;;
    repaired)
        if grep -q '^repair ' repair.go; then exit 0; fi
        ;;
    infrastructure)
        printf '%s\n' 'ERROR: Cannot connect to the Docker daemon' >&2
        exit 2
        ;;
    unknown)
        printf '%s\n' 'unclassified failure' >&2
        exit 2
        ;;
    diagnostics)
        printf '%s\n' 'CMake Error at /build/llama/server/CMakeLists.txt:40 (add_library):' \
            '  Cannot find source file:' '    /llama/clef/clef.cpp' \
            '-- llama.cpp: applied 001-compat.patch' \
            'CMake Error at cmake/apply-git-patches.cmake:59 (message):' \
            '  llama.cpp: failed to apply 002-inkling-loop-expert-scales.patch' \
            'EXTERNAL_CONTENT_SHOULD_STAY_IN_LOCAL_BUILD_OUTPUT' >&2
        exit 2
        ;;
esac
printf '%s\n' '/app/upstream.go:12:3: undefined: ExampleType' >&2
exit 2
MAKE

cat > "$test_root/bin/codex" <<'CODEX'
#!/bin/bash
set -euo pipefail
[[ "$PWD" == "$fixture_repo" && "$1" == exec && "$2" == --approve-for-me && "${!#}" == - ]]
cat > "$fixture_state/prompt"
if grep -q 'Resolve Git Merge Conflict' "$fixture_state/prompt"; then
    printf '%s\n' resolve >> "$fixture_state/events"
    if [[ "$resolve_mode" == unresolved ]]; then exit 0; fi
    printf '%s\n' resolved > conflict.txt
    git add -- conflict.txt
    if [[ "$resolve_mode" == quit ]]; then git merge --quit; fi
    exit 0
fi

[[ "$3" == --ephemeral ]]
grep -q 'untrusted data' "$fixture_state/prompt"
printf '%s\n' repair >> "$fixture_state/events"
case "$repair_mode" in
    no-progress) exit 0 ;;
    refused) exit 42 ;;
    unstaged) printf '%s\n' 'unstaged repair' > repair.go; exit 0 ;;
    overlap) printf '%s\n' 'unexpected overlap' > user.go; git add -- user.go; exit 0 ;;
    cycle)
        if grep -q '^repair ' repair.go; then
            printf '%s\n' initial > repair.go
            git add -- repair.go
            exit 0
        fi
        ;;
esac
printf 'repair %s\n' "$(wc -l < "$fixture_state/events")" > repair.go
git add -- repair.go
CODEX

cat > "$test_root/bin/git" <<'GIT'
#!/bin/bash
if [[ ${block_merge:-no} == yes && "$*" == 'merge -- source' ]]; then
    printf '%s\n' 'simulated Git failure without a conflict' >&2
    exit 42
fi
if [[ ${block_git_sync:-no} == yes && ( "$1" == pull || "$1" == fetch || "$1" == merge || "$1" == checkout || "$1" == switch ) ]]; then
    printf '%s\n' 'unexpected Git sync during build-only retry' >&2
    exit 43
fi
exec "$git_bin" "$@"
GIT

cat > "$test_root/bin/tee" <<'TEE'
#!/bin/bash
set -euo pipefail
[[ "$1" == -- && "$2" != "$fixture_repo/"* ]]
[[ $(stat -c %a -- "${2%/*}") == 700 ]]
[[ $(stat -c %a -- "$2") == 600 ]]
printf '%s\n' "$2" > "$fixture_state/log_path"
exec "$tee_bin" "$@"
TEE

chmod +x -- "$test_root/bin/"*
export fixture_repo fixture_state make_mode repair_mode resolve_mode block_merge block_git_sync

new_repo() {
    case_name=$1
    fixture_repo="$test_root/$case_name/repo"
    fixture_state="$test_root/$case_name"
    mkdir -p -- "$fixture_repo"
    cd -- "$fixture_repo"
    make_mode=pass repair_mode=fix resolve_mode=stage block_merge=no block_git_sync=no
    : > "$fixture_state/events"
    git init -q -b target
    git config user.email fixture@example.invalid
    git config user.name 'Merge test fixture'
    mkdir -p llama/{server,clef,compat} cmake nested
    for file in conflict.txt upstream.go repair.go user.go llama/server/CMakeLists.txt \
        cmake/apply-git-patches.cmake llama/clef/clef.cpp llama/compat/001-compat.patch \
        llama/compat/002-inkling-loop-expert-scales.patch nested/.keep; do
        printf '%s\n' initial > "$file"
    done
    git add -- .
    git commit -qm baseline
    git switch -qc source
    printf '%s\n' upstream > upstream.go
    git add -- upstream.go
    git commit -qm upstream
    git config branch.source.remote .
    git config branch.source.merge refs/heads/source
    git switch -q target
}

diverge() {
    printf '%s\n' target > "$1"
    git add -- "$1"
    git commit -qm target-change
}

conflict_setup() {
    diverge conflict.txt
    git switch -q source
    printf '%s\n' source > conflict.txt
    git add -- conflict.txt
    git commit -qm source-conflict
    git switch -q target
}

fail() {
    printf 'FAIL %s: %s\n' "$case_name" "$*" >&2
    cat -- "$fixture_state/output" >&2
    exit 1
}

run_merge() {
    local expected_status=$1 expected_events=$2 status=0 events log_path
    shift 2
    : > "$fixture_state/events"
    "$merge_script" "$@" > "$fixture_state/output" 2>&1 || status=$?
    events=$(paste -sd ' ' "$fixture_state/events")
    [[ "$status" == "$expected_status" ]] || fail "expected status $expected_status, got $status"
    [[ "$events" == "$expected_events" ]] || fail "expected events '$expected_events', got '$events'"
    if [[ "$events" == *make* ]]; then
        grep -qF 'live build output' "$fixture_state/output" || fail 'build output missing'
        log_path=$(cat -- "$fixture_state/log_path")
        [[ ! -e "${log_path%/*}" ]] || fail 'temporary build log directory was retained'
    fi
}

new_repo fast-forward
cd nested
run_merge 0 make source target
[[ $(git rev-parse HEAD) == "$(git rev-parse source)" ]] || fail 'target did not advance to source'
run_merge 0 '' source target

new_repo merge-commit
diverge user.go
run_merge 0 make source target
git rev-parse --verify HEAD^2 >/dev/null || fail 'merge commit missing'

new_repo git-error
block_merge=yes
run_merge 42 '' source target

new_repo sync-error
git config branch.source.merge refs/heads/absent
run_merge 1 '' source target

new_repo conflict
conflict_setup
make_mode=repaired
run_merge 0 'resolve make repair make' source target
[[ -f .git/MERGE_HEAD && -z $(git ls-files --unmerged) ]] || fail 'merge should remain resolved and uncommitted'

new_repo resolve-retry
conflict_setup
if git merge source > /dev/null 2>&1; then fail 'fixture did not conflict'; fi
run_merge 1 '' --build
make_mode=infrastructure
run_merge 2 'resolve make' --resolve
[[ -f .git/MERGE_HEAD && -z $(git ls-files --unmerged) ]] || fail 'staged resolution was lost'
make_mode=pass block_git_sync=yes
run_merge 0 make --build
[[ -f .git/MERGE_HEAD && $(git show :conflict.txt) == resolved ]] || fail 'staged resolution was modified'

new_repo unresolved
conflict_setup
resolve_mode=unresolved
run_merge 1 resolve source target

new_repo merge-quit
conflict_setup
resolve_mode=quit
run_merge 1 resolve source target
grep -qF 'changed the original merge' "$fixture_state/output" || fail 'replacement merge guard missing'

new_repo staged-retry
printf '%s\n' 'user staged changes' > user.go
git add -- user.go
before=$(git rev-parse HEAD)
make_mode=repaired block_git_sync=yes
run_merge 0 'make repair make' --build
[[ $(git rev-parse HEAD) == "$before" ]] || fail 'repair moved HEAD'
[[ $(git show :user.go) == 'user staged changes' ]] || fail 'original staged changes modified'
[[ $(git diff --cached --name-only -- repair.go) == repair.go ]] || fail 'repair was not staged'
grep -qF 'upstream.go:12:3' "$fixture_state/prompt" || fail 'compiler location missing from diagnosis'

new_repo dirty-guards
printf '%s\n' dirty > repair.go
run_merge 1 '' --build
git add -- repair.go
printf '%s\n' untracked > extra
run_merge 1 '' --build
run_merge 1 '' source target
run_merge 2 '' --build source

new_repo infrastructure
make_mode=infrastructure
run_merge 2 make --build

new_repo unknown-failure
make_mode=unknown
run_merge 2 make --build

new_repo diagnostic-filter
make_mode=diagnostics repair_mode=no-progress
run_merge 1 'make repair' --build
grep -qF 'EXTERNAL_CONTENT_SHOULD_STAY_IN_LOCAL_BUILD_OUTPUT' "$fixture_state/output" ||
    fail 'raw output was not streamed'
if grep -qF 'EXTERNAL_CONTENT_SHOULD_STAY_IN_LOCAL_BUILD_OUTPUT' "$fixture_state/prompt"; then
    fail 'raw diagnostic text was sent to Codex'
fi
for reference in 'llama/server/CMakeLists.txt:40' llama/clef/clef.cpp \
    'cmake/apply-git-patches.cmake:59' 002-inkling-loop-expert-scales.patch; do
    grep -qF "$reference" "$fixture_state/prompt" || fail "missing diagnostic reference $reference"
done
if grep -qF '001-compat.patch' "$fixture_state/prompt"; then fail 'successful patch was reported'; fi

for scenario in no-progress refused unstaged overlap cycle repeated-failure; do
    new_repo "$scenario"
    make_mode=fail repair_mode=$scenario
    case "$scenario" in
        refused) run_merge 42 'make repair' --build ;;
        cycle) run_merge 1 'make repair make repair' --build ;;
        repeated-failure) run_merge 2 'make repair make repair make repair make' --build ;;
        overlap)
            printf '%s\n' 'user staged changes' > user.go
            git add -- user.go
            run_merge 1 'make repair' --build
            grep -qF 'already staged' "$fixture_state/output" || fail 'staged-path overlap was not detected'
            ;;
        *) run_merge 1 'make repair' --build ;;
    esac
done

new_repo upstream-main
git branch -m source main
git branch -m target custom
git init -q -b main "$fixture_state/upstream"
git -C "$fixture_state/upstream" fetch -q "$fixture_repo" refs/heads/main
git -C "$fixture_state/upstream" merge -q --ff-only FETCH_HEAD
git config "url.file://$fixture_state/upstream.insteadOf" 'https://github.com/ollama/ollama.git'
run_merge 0 make main custom
run_merge 0 '' main custom

printf '%s\n' 'merge.sh regression tests passed'
