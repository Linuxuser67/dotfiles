function dots --description "Review and push already-captured public dotfile changes."
    argparse -n dots 'y/yes' -- $argv
    or return 1
    if test (count $argv) -gt 0
        echo "dots: usage: dots [-y|--yes]" >&2
        return 1
    end
    set -l repo (git rev-parse --show-toplevel 2>/dev/null)
    if not set -q repo[1]
        if test -e "$HOME/.dotfiles/.git"
            set repo "$HOME/.dotfiles"
        else
            echo "dots: not inside a Git repository" >&2
            return 1
        end
    end

    set -l guard $HOME/.local/bin/dots-upload-guard
    set -l policy $HOME/.config/dots-upload-guard/policy.json
    if not test -x $guard
        echo "dots: missing immutable upload guard: $guard" >&2
        return 1
    end
    if not test -f $policy
        echo "dots: initialize $policy with --accept-baseline first" >&2
        return 1
    end
    set -l chezmoi_config (chezmoi cat-config 2>/dev/null)
    if not string match -q -r '(?i)autoCommit\s*=\s*false' -- "$chezmoi_config" \
        or not string match -q -r '(?i)autoPush\s*=\s*false' -- "$chezmoi_config"
        echo "dots: chezmoi autoCommit and autoPush must both be false" >&2
        return 1
    end

    # Keep the guard active for ordinary commits and pushes from this clone.
    git -C $repo config core.hooksPath .githooks
    or return 1
    # Full-index/history scans run in the hooks (pre-commit/pre-push); dots
    # no longer duplicates them, so fail closed if the hooks are not installed.
    if not test -x "$repo/.githooks/pre-commit"; or not test -x "$repo/.githooks/pre-push"
        echo "dots: guard hooks missing or not executable; refusing" >&2
        return 1
    end
    set -l tab (printf '\t')

    # Validated one-button capture: per-file guard checks before mutation.
    # Untracked source files that are chezmoi-managed and fully clean are
    # auto-allowed (content scans + unapproved-path-only); anything else aborts.
    # Modified home targets go through validate-then-re-add below. Hooks,
    # binaries, and secrets always abort to manual dots-capture.
    # Newly installed skills are unmanaged in home, so chezmoi status never
    # reports them. Discover them and add only after the same guard checks
    # used for every other target, before any source or git mutation.
    # Nested .git metadata and binaries are not skills: skip, never publish.
    set -l added_skills 0
    set -l skipped_skills 0
    if type -q chezmoi; and test -d "$HOME/.config/opencode/skills"
        set -l managed_skills (chezmoi managed 2>/dev/null | string match -r '^\.config/opencode/skills/.*')
        set -l unmanaged_skills
        for f in (find "$HOME/.config/opencode/skills" -path '*/.git/*' -prune -o -type f -print 2>/dev/null)
            set -l rel (string replace -- "$HOME/" "" "$f")
            if contains -- "$rel" $managed_skills
                continue
            end
            set -a unmanaged_skills "$f"
        end
        if test (count $unmanaged_skills) -gt 0
            set -l bout (printf '%s\n' $unmanaged_skills | python3 $guard --repo $repo --policy $policy --check-targets --target-root "$HOME" 2>&1)
            if test $status -eq 2
                printf '%s\n' $bout >&2
                return 1
            end
            set -l ok_skills
            for line in $bout
                set -l parts (string split "$tab" -- "$line")
                if test "$parts[2]" = ok
                    set -a ok_skills "$parts[1]"
                else if test "$parts[2]" != target-binary
                    # Archives are never auto-captured; stay local by design.
                    set skipped_skills (math $skipped_skills + 1)
                end
            end
            if test (count $ok_skills) -gt 0
                chezmoi add -- $ok_skills 2>/dev/null
                or begin
                    echo "dots: chezmoi add failed for new skills" >&2
                    return 1
                end
                # chezmoi silently ignores some files (e.g. package.json);
                # verify against the refreshed managed list before counting.
                set -l managed_after (chezmoi managed 2>/dev/null)
                for f in $ok_skills
                    set -l rel (string replace -- "$HOME/" "" "$f")
                    if contains -- "$rel" $managed_after
                        set added_skills (math $added_skills + 1)
                    end
                end
            end
        end
        if test $added_skills -gt 0
            echo "dots: auto-added $added_skills new skill files" >&2
        end
        if test $skipped_skills -gt 0
            echo "dots: skipped $skipped_skills new skill files needing explicit review (use dots-capture)" >&2
        end
    end

    set -l untracked (git -C $repo ls-files --others --exclude-standard)
    set -l auto_new_sources
    if test (count $untracked) -gt 0
        if not type -q chezmoi
            echo "dots: untracked files require explicit review; nothing was staged" >&2
            printf '  %s\n' $untracked >&2
            return 1
        end
        set -l managed (chezmoi managed 2>/dev/null)
        set -l abs_sources
        for u in $untracked
            set -a abs_sources "$repo/$u"
        end
        # target-path preserves argument order, so outputs zip with inputs.
        set -l tgt_out (chezmoi target-path -- $abs_sources 2>/dev/null)
        if test $status -ne 0; or test (count $tgt_out) -ne (count $untracked)
            echo "dots: untracked files require explicit review; nothing was staged" >&2
            printf '  %s\n' $untracked >&2
            return 1
        end
        set -l cand_targets
        set -l tidx 1
        for u in $untracked
            set -l tgt $tgt_out[$tidx]
            set tidx (math $tidx + 1)
            if string match -q -r '^\.\./' -- "$u"; or string match -q -r '^/' -- "$u"
                echo "dots: untracked files require explicit review; nothing was staged" >&2
                printf '  %s\n' $untracked >&2
                return 1
            end
            if not string match -q -- "$HOME/*" "$tgt"
                echo "dots: $u maps outside home; explicit review required" >&2
                return 1
            end
            set -l home_rel (string replace -- "$HOME/" "" "$tgt")
            if not contains -- "$home_rel" $managed
                echo "dots: $u is not chezmoi-managed; explicit review required" >&2
                return 1
            end
            if not string match -q -- '.config/*' "$home_rel"
                echo "dots: $u outside auto-capture root; use dots-capture explicitly" >&2
                return 1
            end
            if test -L "$tgt"; or not test -f "$tgt"
                echo "dots: $u needs explicit review (not a regular file); use dots-capture" >&2
                return 1
            end
            set -a cand_targets "$tgt"
        end
        # Validate everything before any policy or git mutation.
        set -l bout (printf '%s\n' $cand_targets | python3 $guard --repo $repo --policy $policy --check-targets --target-root "$HOME" 2>&1)
        set -l bstatus $status
        if test $bstatus -eq 2
            printf '%s\n' $bout >&2
            return 1
        end
        if test $bstatus -eq 1
            printf '%s\n' $bout >&2
            for line in $bout
                set -l parts (string split "$tab" -- "$line")
                if test "$parts[2]" != ok
                    set -l bad_home_rel (string replace -- "$HOME/" "" "$parts[1]")
                    break
                end
            end
            echo "dots: untracked file needs explicit review; run: dots-capture ~/$bad_home_rel" >&2
            return 1
        end
        set -l sout (printf '%s\n' $abs_sources | python3 $guard --repo $repo --policy $policy --check-paths 2>&1)
        set -l sstatus $status
        if test $sstatus -eq 2
            printf '%s\n' $sout >&2
            return 1
        end
        set -l needs_allow
        set -l bad_lines
        set -l sidx 1
        for line in $sout
            set -l parts (string split "$tab" -- "$line")
            if test "$parts[2]" != ok
                if test "$parts[2]" = unapproved-path; and test "$parts[3]" = "$untracked[$sidx]"
                    set -a needs_allow "$abs_sources[$sidx]"
                else
                    set -a bad_lines "$line"
                end
            end
            set sidx (math $sidx + 1)
        end
        if test (count $bad_lines) -gt 0
            printf '%s\n' $bad_lines >&2
            echo "dots: untracked file needs explicit review; run dots-capture for the flagged path" >&2
            return 1
        end
        if test (count $needs_allow) -gt 0
            printf '%s\n' $needs_allow | python3 $guard --repo $repo --policy $policy --allow-paths --accept-path 2>&1 >&2
            or begin
                echo "dots: auto-allow failed; use dots-capture explicitly" >&2
                return 1
            end
        end
        set auto_new_sources $abs_sources
    end

    set -l cstatus
    if type -q chezmoi
        set cstatus (chezmoi status 2>/dev/null)
        if test (count $cstatus) -gt 0
            set -l validated_targets
            set -l validated_sources
            set -l skipped_auto
            set -l managed (chezmoi managed 2>/dev/null)
            # Phase 1a: fish-local classification only (no subprocesses).
            set -l cand_targets
            set -l cand_rels
            set -l del_targets
            set -l del_rels
            for line in $cstatus
                set -l fields (string split -n ' ' -- $line)
                if test (count $fields) -lt 2
                    set -a skipped_auto "$line (unparseable)"
                    continue
                end
                set -l rel $fields[-1]
                if not string match -q -- '.config/*' $rel
                    set -a skipped_auto "$rel (outside auto root)"
                    continue
                end
                set -l target "$HOME/$rel"
                set -l st1 (string sub -s 1 -l 1 -- $fields[1])
                if test "$st1" = D
                    # Deleted in home: propagate later by one batched forget.
                    # Removals cannot leak content, so no content scan applies;
                    # directories and unmanaged paths still need explicit review.
                    if test -e "$target"
                        set -a skipped_auto "$rel (status deleted but target exists)"
                        continue
                    end
                    if not contains -- "$rel" $managed
                        continue
                    end
                    set -a del_targets "$target"
                    set -a del_rels "$rel"
                    continue
                end
                if test -L "$target"
                    set -a skipped_auto "$rel (symlink)"
                    continue
                end
                set -l cursor (dirname "$target")
                set -l bad_ancestor 0
                while test "$cursor" != /; and test "$cursor" != "$HOME"
                    if test -L "$cursor"
                        set bad_ancestor 1
                        break
                    end
                    set cursor (dirname "$cursor")
                end
                if test $bad_ancestor -eq 1
                    set -a skipped_auto "$rel (symlinked ancestor)"
                    continue
                end
                if not test -f "$target"
                    # Directories show up in chezmoi status; only files are
                    # capturable, and that is expected rather than skippable.
                    if test -d "$target"
                        continue
                    end
                    set -a skipped_auto "$rel (not a regular file)"
                    continue
                end
                set -a cand_targets "$target"
                set -a cand_rels "$rel"
            end
            # Phase 1b: one batched source mapping for every candidate.
            # source-path multi output is sorted, not aligned, so join back
            # via one aligned target-path call over the returned sources.
            set -l all_targets $del_targets $cand_targets
            set -l src_by_target
            if test (count $all_targets) -gt 0
                set -l srcs_raw (chezmoi source-path -- $all_targets 2>/dev/null)
                set -l srcs_status $status
                set -l tgts_raw
                if test $srcs_status -eq 0; and test (count $srcs_raw) -eq (count $all_targets)
                    set tgts_raw (chezmoi target-path -- $srcs_raw 2>/dev/null)
                    if test $status -ne 0; or test (count $tgts_raw) -ne (count $srcs_raw)
                        set tgts_raw
                    end
                end
                for t in $all_targets
                    set -l found ""
                    if test (count $tgts_raw) -gt 0
                        set -l jdx 1
                        for s in $srcs_raw
                            if test "$tgts_raw[$jdx]" = "$t"
                                set found $s
                                break
                            end
                            set jdx (math $jdx + 1)
                        end
                    end
                    if test -z "$found"
                        set -l single (chezmoi source-path -- "$t" 2>/dev/null)
                        if test $status -eq 0; and set -q single[1]
                            set found $single[1]
                        end
                    end
                    set -a src_by_target "$found"
                end
            end
            # Phase 1c: deletions with a verified file source -> one forget.
            set -l del_count (count $del_targets)
            set -l forget_targets
            set -l forget_rels
            set -l didx 1
            for rel in $del_rels
                set -l src_abs $src_by_target[$didx]
                set -l del_target $del_targets[$didx]
                set didx (math $didx + 1)
                if test -z "$src_abs"
                    continue
                end
                if not string match -q -- "$repo/*" "$src_abs"
                    set -a skipped_auto "$rel (source outside repo)"
                    continue
                end
                set -l src_rel (string replace -- "$repo/" "" "$src_abs")
                if not test -f "$src_abs"
                    set -a skipped_auto "$rel (not a file source; explicit review required)"
                    continue
                end
                if string match -q -- '.githooks/*' "$src_rel"; or test "$src_rel" = .githooks
                    set -a skipped_auto "$rel (hooks need explicit review)"
                    continue
                end
                set -a forget_targets "$del_target"
                set -a forget_rels "$rel"
            end
            if test (count $forget_targets) -gt 0
                chezmoi forget --force -- $forget_targets
                or return 1
                for rel in $forget_rels
                    echo "dots: auto-forgot deleted target: $rel" >&2
                end
            end
            # Phase 1d: split candidates by verified source location.
            set -l batch_targets
            set -l batch_rels
            set -l batch_sources
            set -l cidx 1
            for rel in $cand_rels
                set -l target $cand_targets[$cidx]
                set -l src_abs $src_by_target[(math $del_count + $cidx)]
                set cidx (math $cidx + 1)
                if test -z "$src_abs"
                    set -a skipped_auto "$rel (unmanaged or ignored)"
                    continue
                end
                if not string match -q -- "$repo/*" "$src_abs"
                    set -a skipped_auto "$rel (source outside repo)"
                    continue
                end
                set -l src_rel (string replace -- "$repo/" "" "$src_abs")
                if string match -q -- '.githooks/*' "$src_rel"; or test "$src_rel" = .githooks
                    set -a skipped_auto "$rel (hooks need explicit review)"
                    continue
                end
                set -a batch_targets "$target"
                set -a batch_rels "$rel"
                set -a batch_sources "$src_abs"
            end
            # Phase 1e: batched content checks on home targets.
            set -l ok_targets
            set -l ok_rels
            set -l ok_sources
            if test (count $batch_targets) -gt 0
                set -l bout (printf '%s\n' $batch_targets | python3 $guard --repo $repo --policy $policy --check-targets --target-root "$HOME" 2>&1)
                set -l bstatus $status
                if test $bstatus -eq 2
                    printf '%s\n' $bout >&2
                    return 1
                end
                set -l bidx 1
                for line in $bout
                    set -l parts (string split "$tab" -- "$line")
                    if test "$parts[2]" = ok
                        set -a ok_targets "$batch_targets[$bidx]"
                        set -a ok_rels "$batch_rels[$bidx]"
                        set -a ok_sources "$batch_sources[$bidx]"
                    else
                        set -a skipped_auto "$batch_rels[$bidx] (needs explicit review)"
                    end
                    set bidx (math $bidx + 1)
                end
            end
            # Phase 1f: batched source-path checks; unapproved-only files are
            # auto-allowlisted in one atomic batch (content was proven clean
            # on the home bytes, and allow-paths re-validates source bytes).
            set -l needs_allow_srcs
            set -l needs_allow_targets
            if test (count $ok_sources) -gt 0
                set -l sout (printf '%s\n' $ok_sources | python3 $guard --repo $repo --policy $policy --check-paths 2>&1)
                set -l sstatus $status
                if test $sstatus -eq 2
                    printf '%s\n' $sout >&2
                    return 1
                end
                set -l sidx 1
                for line in $sout
                    set -l parts (string split "$tab" -- "$line")
                    set -l expect_rel (string replace -- "$repo/" "" "$ok_sources[$sidx]")
                    if test "$parts[2]" = ok
                        set -a validated_targets "$ok_targets[$sidx]"
                        set -a validated_sources "$ok_sources[$sidx]"
                    else if test "$parts[2]" = unapproved-path; and test "$parts[3]" = "$expect_rel"
                        set -a needs_allow_srcs "$ok_sources[$sidx]"
                        set -a needs_allow_targets "$ok_targets[$sidx]"
                    else
                        set -a skipped_auto "$ok_rels[$sidx] (needs allowlist review)"
                        printf '%s\n' "$line" >&2
                    end
                    set sidx (math $sidx + 1)
                end
            end
            if test (count $needs_allow_srcs) -gt 0
                printf '%s\n' $needs_allow_srcs | python3 $guard --repo $repo --policy $policy --allow-paths --accept-path 2>&1 >&2
                or begin
                    echo "dots: auto-allow failed; use dots-capture explicitly" >&2
                    return 1
                end
                set -l aidx 1
                for src in $needs_allow_srcs
                    set -a validated_targets "$needs_allow_targets[$aidx]"
                    set -a validated_sources "$src"
                    set aidx (math $aidx + 1)
                end
            end
            # Phase 2: clobber pre-check for every validated pair, then mutate
            # in batches: one re-add, one source re-check, one git add.
            set -l idx 1
            for target in $validated_targets
                set -l src $validated_sources[$idx]
                set idx (math $idx + 1)
                # Never clobber direct source edits that differ from home.
                if not cmp -s -- "$target" "$src"
                    if not git -C $repo diff --quiet HEAD -- "$src" 2>/dev/null
                        echo "dots: $target has direct source edits differing from home; resolve manually" >&2
                        return 1
                    end
                end
            end
            if test (count $validated_targets) -gt 0
                chezmoi re-add -- $validated_targets
                or return 1
                set -l cout (printf '%s\n' $validated_sources | python3 $guard --repo $repo --policy $policy --check-paths 2>&1)
                if test $status -ne 0
                    printf '%s\n' $cout >&2
                    return 1
                end
                git -C $repo add -- $validated_sources
                or return 1
            end
            if test (count $skipped_auto) -gt 0
                echo "dots: auto-captured $(count $validated_targets); skipped needing explicit dots-capture:" >&2
                printf '  %s\n' $skipped_auto >&2
            end
        end
    end

    # Stage remaining tracked modifications except hooks. Hooks never auto-stage.
    # New validated sources are added explicitly (never re-added: that would
    # destroy templates); re-add would also refuse them.
    if test (count $auto_new_sources) -gt 0
        git -C $repo add -- $auto_new_sources
        or return 1
    end
    git -C $repo add -u -- . ':!.githooks'
    or return 1
    set -l hook_dirty (git -C $repo status --porcelain -- .githooks 2>/dev/null)
    if test (count $hook_dirty) -gt 0
        git -C $repo reset -q
        echo "dots: .githooks changes need explicit review; nothing was committed" >&2
        return 1
    end

    # No explicit --staged scan here: the pre-commit hook scans the index
    # at commit time (verified installed above), so a violating staged set
    # still cannot be committed or pushed through dots.

    if git -C $repo diff --cached --quiet 2>/dev/null
        echo "No public changes to commit"
        # Read-only hint: home may differ from source until explicit capture.
        # Never runs re-add; best-effort only.
        # Reuse the status captured for capture above: on this empty-staged
        # branch nothing entered the index, so it is still accurate, and a
        # second chezmoi status re-hashes every managed file (~10s here).
        if type -q chezmoi; and set -q cstatus
            if test (count $cstatus) -gt 0
                echo "home differs from source (requires explicit capture):"
                set -l shown 0
                for line in $cstatus
                    set shown (math $shown + 1)
                    if test $shown -gt 20
                        echo "  ... (truncated, run: chezmoi status)"
                        break
                    end
                    echo "  $line"
                end
                echo "review with: chezmoi diff"
                echo "capture one file with, e.g.:"
                set -l suggested 0
                for line in $cstatus
                    set suggested (math $suggested + 1)
                    if test $suggested -gt 5
                        break
                    end
                    set -l fields (string split -n ' ' -- $line)
                    if test (count $fields) -ge 2
                        echo "  dots-capture ~/$fields[-1]"
                    end
                end
            end
        end
        return 0
    end

    git -C $repo diff --cached --stat
    if set -q _flag_yes
        echo "dots: --yes: pushing without prompt"
    else
        set -l answer
        read -P "Push these reviewed public changes? [y/N] " answer
        if test "$answer" != y; and test "$answer" != Y
            echo "dots: push cancelled; staged changes were left for inspection"
            return 0
        end
    end

    git -C $repo commit -m "chore: update public configs"
    or return 1
    # No explicit --repository scan: the pre-push hook scans full history
    # (and the pushed oids) immediately before anything leaves this machine.
    # A stale GITHUB_TOKEN in the environment overrides gh's keyring login;
    # git network calls must use the working credential.
    set -l push_out (env -u GITHUB_TOKEN git -C $repo push 2>&1)
    if test $status -ne 0
        if not string match -q -r 'fetch first|non-fast-forward|\[rejected\]' -- $push_out
            printf '%s\n' $push_out >&2
            return 1
        end
        # Remote moved ahead (e.g. a GitHub web edit). Replay local commits
        # on top; on conflicts the NEWER side wins, per file (author dates,
        # ties -> local). The pre-push hook re-scans the rewritten history
        # on the retry push below.
        set -l branch (git -C $repo branch --show-current)
        set -l old_remote (git -C $repo rev-parse "origin/$branch" 2>/dev/null)
        echo "dots: remote moved ahead; rebasing onto $old_remote (newer side wins conflicts)" >&2
        env -u GITHUB_TOKEN git -C $repo fetch origin $branch
        or return 1
        git -C $repo rebase "origin/$branch"
        set -l rebase_status $status
        while test $rebase_status -ne 0
            set -l conflicted (git -C $repo diff --name-only --diff-filter=U)
            if test (count $conflicted) -eq 0
                break
            end
            for f in $conflicted
                set -l lt (git -C $repo log -1 --format=%at "origin/$branch".."$branch" -- "$f")
                set -l rt (git -C $repo log -1 --format=%at "$branch".."origin/$branch" -- "$f")
                test -n "$lt"; or set lt 0
                test -n "$rt"; or set rt 0
                if test $lt -ge $rt
                    # In a rebase, --theirs is the local commit being applied.
                    git -C $repo checkout --theirs -- "$f"
                    echo "dots: conflict kept local (newer): $f" >&2
                else
                    git -C $repo checkout --ours -- "$f"
                    echo "dots: conflict kept remote (newer): $f" >&2
                end
                git -C $repo add -- "$f"
            end
            GIT_EDITOR=true git -C $repo rebase --continue
            set rebase_status $status
        end
        if test $rebase_status -ne 0
            git -C $repo rebase --abort
            echo "dots: rebase could not be auto-resolved; push manually after resolving" >&2
            return 1
        end
        env -u GITHUB_TOKEN git -C $repo push
        or return 1
    end
end
