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
        for f in (find "$HOME/.config/opencode/skills" -path '*/.git/*' -prune -o -type f -print 2>/dev/null)
            set -l rel (string replace -- "$HOME/" "" "$f")
            if contains -- "$rel" $managed_skills
                continue
            end
            set -l gout (python3 $guard --repo $repo --policy $policy --check-target "$f" --target-root "$HOME" 2>&1)
            or begin
                # Archives are never auto-captured; they stay local by design.
                if not string match -q -- '*target-binary*' $gout
                    set skipped_skills (math $skipped_skills + 1)
                end
                continue
            end
            chezmoi add "$f" 2>/dev/null
            or begin
                echo "dots: chezmoi add failed: $rel" >&2
                return 1
            end
            # chezmoi ignores some files (e.g. package.json); add succeeds
            # with only a warning, so verify before counting it as captured.
            if not chezmoi source-path "$f" >/dev/null 2>&1
                continue
            end
            set added_skills (math $added_skills + 1)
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
        for u in $untracked
            if string match -q -r '^\.\./' -- "$u"; or string match -q -r '^/' -- "$u"
                echo "dots: untracked files require explicit review; nothing was staged" >&2
                printf '  %s\n' $untracked >&2
                return 1
            end
            set -l tgt (chezmoi target-path -- "$repo/$u" 2>/dev/null)
            if test $status -ne 0; or not set -q tgt[1]
                echo "dots: $u is not a chezmoi target; explicit review required" >&2
                return 1
            end
            set -l home_rel (realpath --relative-to="$HOME" -- "$tgt[1]" 2>/dev/null)
            if test -z "$home_rel"; or string match -q -r '^\.\./' -- "$home_rel"
                echo "dots: $u maps outside home; explicit review required" >&2
                return 1
            end
            if not contains -- "$home_rel" $managed
                echo "dots: $u is not chezmoi-managed; explicit review required" >&2
                return 1
            end
            if not string match -q -- '.config/*' "$home_rel"
                echo "dots: $u outside auto-capture root; use dots-capture explicitly" >&2
                return 1
            end
            if test -L "$tgt[1]"; or not test -f "$tgt[1]"
                echo "dots: $u needs explicit review (not a regular file); use dots-capture" >&2
                return 1
            end
            set -l tout (python3 $guard --repo $repo --policy $policy --check-target "$tgt[1]" --target-root "$HOME" 2>&1)
            or begin
                if string match -q -- '*guard-error*' $tout
                    printf '%s\n' $tout >&2
                    return 1
                end
                printf '%s\n' $tout >&2
                echo "dots: $u needs explicit review; run: dots-capture ~/$home_rel" >&2
                return 1
            end
            set -l nout (python3 $guard --repo $repo --policy $policy --check-path "$repo/$u" 2>&1)
            or begin
                if string match -q -- '*guard-error*' $nout
                    printf '%s\n' $nout >&2
                    return 1
                end
                set -l want "unapproved-path: \"$u\""
                if test (count $nout) -eq 1; and test "$nout[1]" = "$want"
                    echo "dots: auto-allowing reviewed-clean new path: $u" >&2
                    python3 $guard --repo $repo --policy $policy --allow-path "$repo/$u" --accept-path
                    or begin
                        echo "dots: auto-allow failed; use dots-capture explicitly ~/$home_rel" >&2
                        return 1
                    end
                else
                    printf '%s\n' $nout >&2
                    echo "dots: $u needs explicit review; run: dots-capture ~/$home_rel" >&2
                    return 1
                end
            end
            set -a auto_new_sources "$repo/$u"
        end
    end

    set -l cstatus
    if type -q chezmoi
        set cstatus (chezmoi status 2>/dev/null)
        if test (count $cstatus) -gt 0
            set -l validated_targets
            set -l validated_sources
            set -l skipped_auto
            set -l managed (chezmoi managed 2>/dev/null)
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
                    # Deleted in home: propagate by forgetting the source.
                    # Removals cannot leak content, so no content scan applies;
                    # directories and unmanaged paths still need explicit review.
                    if test -e "$target"
                        set -a skipped_auto "$rel (status deleted but target exists)"
                        continue
                    end
                    if not contains -- "$rel" $managed
                        continue
                    end
                    set -l src (chezmoi source-path -- "$target" 2>/dev/null)
                    if not set -q src[1]
                        continue
                    end
                    set -l src_candidate $src[1]
                    if not string match -q -r '^/' -- "$src_candidate"
                        set src_candidate "$repo/$src_candidate"
                    end
                    set -l src_abs (realpath -- "$src_candidate" 2>/dev/null)
                    set -l src_rel (realpath --relative-to="$repo" -- "$src_abs" 2>/dev/null)
                    if test -z "$src_abs"; or test -z "$src_rel"; or string match -q -r '^\.\./' -- "$src_rel"
                        set -a skipped_auto "$rel (source outside repo)"
                        continue
                    end
                    if not test -f "$src_abs"
                        set -a skipped_auto "$rel (not a file source; explicit review required)"
                        continue
                    end
                    if string match -q -- '.githooks/*' "$src_rel"; or test "$src_rel" = .githooks
                        set -a skipped_auto "$rel (hooks need explicit review)"
                        continue
                    end
                    chezmoi forget --force -- "$target"
                    or return 1
                    echo "dots: auto-forgot deleted target: $rel" >&2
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
                set -l gout (python3 $guard --repo $repo --policy $policy --check-target "$target" --target-root "$HOME" 2>&1)
                or begin
                    if string match -q -- '*guard-error*' $gout
                        printf '%s\n' $gout >&2
                        return 1
                    end
                    set -a skipped_auto "$rel (needs explicit review)"
                    continue
                end
                set -l src (chezmoi source-path -- "$target" 2>/dev/null)
                if not set -q src[1]
                    set -a skipped_auto "$rel (unmanaged or ignored)"
                    continue
                end
                set -l src_candidate $src[1]
                if not string match -q -r '^/' -- "$src_candidate"
                    set src_candidate "$repo/$src_candidate"
                end
                set -l src_abs (realpath -- "$src_candidate" 2>/dev/null)
                set -l src_rel (realpath --relative-to="$repo" -- "$src_abs" 2>/dev/null)
                if test -z "$src_abs"; or test -z "$src_rel"; or string match -q -r '^\.\./' -- "$src_rel"
                    set -a skipped_auto "$rel (source outside repo)"
                    continue
                end
                if string match -q -- '.githooks/*' "$src_rel"; or test "$src_rel" = .githooks
                    set -a skipped_auto "$rel (hooks need explicit review)"
                    continue
                end
                set -l pout (python3 $guard --repo $repo --policy $policy --check-path "$repo/$src_rel" 2>&1)
                or begin
                    if string match -q -- '*guard-error*' $pout
                        printf '%s\n' $pout >&2
                        return 1
                    end
                    # Auto-allowlist iff the file is content-clean and the ONLY
                    # finding is unapproved-path. Anything else (denied, secret,
                    # binary, oversize) still needs explicit dots-capture.
                    # print_violations renders: unapproved-path: "<repo-rel>"
                    set -l want "unapproved-path: \"$src_rel\""
                    if test (count $pout) -eq 1; and test "$pout[1]" = "$want"
                        echo "dots: auto-allowing reviewed-clean new path: $src_rel" >&2
                        python3 $guard --repo $repo --policy $policy --allow-path "$repo/$src_rel" --accept-path
                        or begin
                            echo "dots: auto-allow failed; use dots-capture explicitly: $target" >&2
                            return 1
                        end
                    else
                        printf '%s\n' $pout >&2
                        set -a skipped_auto "$rel (needs allowlist review)"
                        continue
                    end
                end
                set -a validated_targets "$target"
                set -a validated_sources "$repo/$src_rel"
            end
            set -l idx 1
            for target in $validated_targets
                set -l src $validated_sources[$idx]
                set idx (math $idx + 1)
                # Never clobber direct source edits that differ from home.
                if not cmp -s -- "$target" "$src"
                    if not git -C $repo diff --quiet HEAD -- "$src" 2>/dev/null
                        echo "dots: $target has direct source edits differing from home; resolve manually" >&2
                        git -C $repo reset -q
                        return 1
                    end
                end
                chezmoi re-add -- "$target"
                or return 1
                set -l cout (python3 $guard --repo $repo --policy $policy --check-path "$src" 2>&1)
                or begin
                    printf '%s\n' $cout >&2
                    return 1
                end
                git -C $repo add -- "$src"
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
    for src in $auto_new_sources
        git -C $repo add -- "$src"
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

    python3 $guard --repo $repo --policy $policy --staged
    or return 1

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
    python3 $guard --repo $repo --policy $policy --repository
    or return 1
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
        # ties -> local). Re-scan the rewritten history, then retry once.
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
        python3 $guard --repo $repo --policy $policy --repository
        or return 1
        env -u GITHUB_TOKEN git -C $repo push
        or return 1
    end
end
