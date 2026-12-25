---
name: keeping-history-linear
trigger: A command is about to run git rebase, git merge, git pull, git cherry-pick, git revert or a force push.  Or a command is about to open or merge a pull request.  Or the user asks for a rebase.
description: |
  Keep the history of a branch linear, so that each commit can be reverted
  alone.  When the user asks for a rebase, do a genuine rebase, and never keep
  or rebuild merge commits.  Before you open a pull request, rebase the branch
  onto the branch that it started from.  A merge commit makes a revert hard,
  and each level of merges makes it harder.
---

# Keeping history linear

The hooks of this plugin ask for this skill before a Bash command that runs
`git rebase`, `git merge`, `git pull`, `git cherry-pick`, `git revert` or a
force push.  They also ask for it before `gh pr create` and `gh pr merge`.

The user sets `pull.rebase=true` on purpose.  A linear history is a list of
commits in which each commit has one parent.  In such a history, each commit
is one change, and `git revert <sha>` takes it out with no question to answer.
`git bisect` also stops on one change, and not on a merge of many.

A merge commit has two parents.  To revert it, you must name the parent to
keep, with `git revert -m 1`.  After that revert, git still counts the commits
of the merged branch as merged.  So a later merge of that branch brings back
nothing, until somebody reverts the revert.  Each merge of a branch that has
merges in it adds a level, and each level makes this harder to follow.

## When the user asks for a rebase

Do a genuine rebase onto the base that the user names, or onto the branch that
yours started from:

```sh
git fetch origin
git rebase origin/master
```

The result is linear.  Do not keep merge commits.  This rules out each of
these:

- `git rebase --rebase-merges`.
- A merge commit that you rebuild with `git commit-tree` and two parents.
- A merge of the base into your branch, in place of the rebase.

A rebase costs more work than a merge, because you resolve each conflict in the
commit that caused it.  Do that work.  It is worth its cost every time, because
each commit after it can be reverted alone.

In one session, the user asked for a rebase to change the message of one
commit, under two merge commits of pull requests.  The session rebuilt the merge
commits to keep them, and the user had to ask again for the linear history.
Merge commits from a forge have no value here.  Do not keep them because they
look like history.

`git rebase -i` needs an editor.  With no terminal, give the edits to git as
programs.  For example, this changes the message of one commit:

```sh
GIT_SEQUENCE_EDITOR="sed -i 's/^pick 1a2b3c4/reword 1a2b3c4/'" \
GIT_EDITOR="/path/to/scratch/new-message.sh" \
git rebase -i origin/master
```

Here `new-message.sh` is a script in your scratch directory that writes the
new message into the file that git names as its argument.

After the rebase, make sure that the result is what you meant:

```sh
git diff <old tip> HEAD                             # empty when only messages changed
git rev-list --merges --count origin/master..HEAD   # 0
```

## Before you open a pull request

Rebase the branch onto the current tip of the branch that it started from, and
run the tests again.  Then push it, and open the pull request.

```sh
git fetch origin
git rebase origin/master
```

A branch that is behind its base makes the reviewer read changes that are not
yours, and it can conflict when it merges.  A reviewer must not do work that a
rebase does.  Do not merge the base into the branch to bring it up to date,
because that adds a merge commit.

If the branch is stacked on another branch, rebase it onto that branch.  When
the base lands with a rebase merge, its commits get new ids.  Then move the
stacked branch to the default branch, with only its own commits:

```sh
git rebase --onto origin/master <last commit of the old base>
```

## Keep conflicts small

A conflict that does not happen needs no resolution.  These habits keep
conflicts small:

- Keep a branch short-lived, and keep it to one change.
- Rebase often while you work, not once at the end.
- Put a mechanical change, such as tidying or a rename, in a commit of its own.
- Do not reformat lines that your change does not need.
- Make each commit build and pass its tests.  Then a revert, or a bisect, lands
  on a state that works.

## A force push

A rebase of a branch that is already pushed needs a force push.  Name the tip
that you expect the remote to have, so that the push fails if somebody else
pushed in the meantime:

```sh
git push --force-with-lease=my-branch:1a2b3c4 origin my-branch
```

Force-push your own branch after a rebase.  Force-push a default branch, or a
branch of somebody else, only when the user asks for that.  Then tell the user
that each clone of it must run `git fetch` and `git reset --hard origin/<branch>`.
In a clone without `pull.rebase`, a plain `git pull` merges the old commits
back in.

## Merging a pull request

Use a rebase merge, so that each commit of the pull request lands on the
default branch as it is, with no merge commit:

```sh
gh pr merge --rebase
```

A merge commit adds a level that a later revert must handle.  A squash merge
makes one commit of many.  Then you cannot revert one of them alone, and git
reads trailers only from the last paragraph of a message, where a squash leaves
only some of them.

## Reverting

In a linear history, a revert is one command:

```sh
git revert <sha>
```

If you must revert a merge commit, read `git help revert` on `-m` first.  Also
read `Documentation/howto/revert-a-faulty-merge.txt` in the source of git.
Tell the user what a later merge of the same branch will do.
