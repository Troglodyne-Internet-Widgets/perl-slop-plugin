---
name: reviewing-perl
trigger: A patchset is finished and about to be committed, pushed or turned into a PR.
description: |
  Read your own diff back before anyone else has to.
  Catch the repetition, the leaked abstractions, the shelling out and the
  undocumented assumptions that a human reviewer would otherwise have to.
---

I'm using the perl-slop:reviewing-perl skill to review a finished patchset.

Run this on your own work once the patchset is finished and the tests pass, but
before you commit or open a PR. It is a self-review pass: read the whole diff
back, check it against everything below, and fix what it turns up rather than
reporting it.

Start with `git diff` (or `git diff <base>...HEAD` for a branch) and read every
hunk. Then check each of the following. Every one of these came out of a real
review comment on real perl, so treat a hit as something to fix, not something
to justify.

Don't get into a loop executing this skill.

If the diff changed code you did not write, check it against
[perl-slop:reading-perl](../reading-perl/SKILL.md) as well: the question
there is whether you understood what you were changing before you changed it.

## Don't repeat yourself

- **No per-script copies of shared state.** If two scripts each declare
  `our $thing;` and a `sub thing { $thing //= Build->new(); }` accessor, the
  memoization belongs in the class, not in the scripts. Make the constructor a
  singleton and let every caller just say `Class->new()` and fetch what it needs
  from that object.
- **No re-deriving what an object already knows.** If a script computes a path
  from an object's fields, that computation is a method on the object.
- **Look for the same block twice.** Two scripts with a near-identical sub is a
  class method or library function that hasn't been written yet.
- **The other copy is often not in the diff.** This pass reads hunks, so a new
  sub duplicating one that already existed and was not touched is invisible
  here, however carefully you read. That check belongs before the code was
  written -- see *Before you add, look for what already does it* in
  [perl-slop:reading-perl](../reading-perl/SKILL.md). If you skipped it,
  do it now, and do it the way the next section says rather than the way that
  feels sufficient.

### The search that finds it, and the one that does not

Every new sub in the diff gets one of these, and it takes a minute each. It is
worth spelling out because the search everybody runs is the one that cannot
work.

**You will search for the thing you reached for. Search for what the sub does
instead.** Somebody who shells out to `ssh-keygen` greps `ssh-keygen`, finds the
one other call, concludes there is no library way, and writes their own -- while
the library sub that does exactly it sits three directories away, never
mentioning `ssh-keygen` anywhere except in a line of POD saying it is
*equivalent to* it. The name you have in your head is the name the existing code
had no reason to use.

So grep the **noun the sub returns** and the **verb it performs**, two or three
spellings of each:

    git grep -in 'sub .*\(pubkey\|public_key\|ssh_key\)'   # what it returns
    git grep -in 'Crypt::\|Digest::\|MIME::Base64'          # what it would use
    git grep -in 'sub .*\(readdir\|opendir\|find\)'        # what it touches

**And read the registries before you write, not after.** A `.preferred_modules.ini`,
a `.perlcriticrc`, a `CLAUDE.md`, a `Makefile.PL` prereq list: each is somebody
having already answered "what do we use for this", and each is faster to read
than the tree is to grep. They are described elsewhere as places to record an
answer; they are also the first place to look for one.

Say what you searched for, in the commit message or the PR, when the answer was
"nothing". A search nobody can see is one nobody can tell you was the wrong
search -- which is the only way this gets caught, since by definition the code
you missed is not in the diff a reviewer is reading either.

### Before the tree, the libraries

The search above looks in the tree.  Most wheels are reinvented against a
library, not against the tree.  So ask the question of every block of logic
that you wrote, not only of every new sub: a loop, a parse, a path that you
build, a value that you work out.  Look in this order, and stop at the first
answer:

1. The core modules.  `corelist -a Module` says whether a module is core, and
   `perldoc perlmodlib` lists them by job.
2. The modules that the distribution already depends on: the prereqs in
   `dist.ini`, `cpanfile` or `Makefile.PL`, and the POD of each module that the
   file already loads.
3. Every module that is installed for the perl that runs the code, whether
   the distribution depends on it or not.  The search is below.
4. CPAN.  Search for the job, not for your name for it.  If the perldoc MCP
   server is loaded, call its `search_perldoc` with two words of the job, and
   read a hit with `get_pod`.  If the server is not loaded, search MetaCPAN.

Step 3 is a search of files on the disk, and it takes less than a second.  So
do it for each block of logic, before you decide to keep your own code.
Search the POD headings of every installed module for two words of the job,
in either order.  For a sub that decides whether an IPv4 address is public,
the two words are "public" and "address".  First list the directories of
`@INC`:

    perl -e 'print join " ", grep { -d } @INC'

Then write the directories that it printed in place of `DIRS`, because the
hook refuses a command substitution or a variable in a Bash call:

    grep -rn -i -E --include='*.pm' --include='*.pod' \
        '^=(head[2-4]|item)\b.*public.*(ip|addr)|^=(head[2-4]|item)\b.*(ip|addr).*public' DIRS

That search finds `=head2 is_public_ipv4($ip)` in Data::Validate::IP.  Run
it with the perl that runs the code, because each perl has its own `@INC`.
Search the POD, not the code.  Some modules make their subs at run time, so
a search for `sub` does not find them.  Their POD headings still name each
sub.

If the module that you find is not a prereq yet, it is still the answer.
Add it to the prereqs, and say in the commit message what it replaces.  A
small module that does one job costs less than your copy of that job.  Your
copy has the bugs that the module fixed years ago.  Sometimes the code runs
where the module cannot be installed.  Then say so in a comment beside your
code, and name the module.

Read the return value of each call that the new code makes.  Some code works
out what a call is about to do, or reads back what it just did.  That code
usually repeats a value that the call returns.  A loop walked up from a path to find
the highest directory that `make_path` was about to create.  `make_path`
returns the directories that it creates, highest first.

A construct that people seldom write is a signal.  Some examples are a
`for (;;)` with no counter, a walk of a directory by hand, a parse with a
regex, and a comparison of the octets of an address with numbers.  A library
often does that job already.  Stop and do the four searches before you keep
it.  If the answer was "nothing", say which of the four you did, as the
paragraph above says.

## Encapsulate

- **Ask what owns the data.** Free subs in a script that take an object as their
  first argument (`sub tf_dir_for { my ($hv, $override) = @_; ... }`) are methods
  wearing a disguise. Move them.
- **Package globals are a smell.** `our $domain_dir` threaded through eight subs
  is a field on the object those subs already have in hand.
- **Push knowledge down, not up.** A script should say *what* it wants
  (`$hv->annihilate_domain($name)`), never *how* to get it
  (`system(qw{virsh destroy}, $name)`).

## Use the library, not the shell

- **Prefer a real API over shelling out.** `Sys::Virt` over `virsh`, `Net::DNS`
  over `dig`, `DBI` over `mysql -e`, and the same reasoning everywhere else.
  Shelling out means parsing human-readable output, quoting by hand, losing the
  error and suffering a performance hit to boot.
- When you genuinely have to shell out, say in a comment *why* the API can't do
  it. (Example: libvirt exposes DHCP leases read-only, so releasing one means
  the lease helper.) That comment is also what an explicit `## no critic` is
  asking you for.

## On code removals

- **Chesterton's Fence**
Don't remove pieces of code that appear to have no useful function without
first gathering evidence as to why the code exists in the first place via the
`reading-perl` skill.  If this is inconclusive, ask the user directly.

## Perl style

- **No ternaries that pick between two spellings of the same call.**
  `$hv->is_local ? unlink($f) : $hv->system_hv(qw{rm -f}, $f)` means the
  abstraction is leaking; make the one call do both.
- **`use` at the top, unless you can name what breaks.** A deferred `require`
  buried in a sub costs the reader the dependency list the top of the file is
  supposed to be, so it needs a reason -- and "it is heavy", "it pulls in a lot"
  or "it brings an SSH stack with it" are not reasons. Loading a module that
  declares subs and nothing else costs a compile, which is what `use` is for.

  The reason it is ever right is **work at load time**: a `BEGIN` block, or code
  outside a sub, that touches the filesystem, the network or the environment.
  That is a property you can check rather than assert:

      perldoc -l Some::Module
      grep -n 'BEGIN' /path/that/perldoc/printed/Some/Module.pm

  and follow it down, because the culprit is usually not the module you named.
  A worked example: `Trog::Guest` has no `BEGIN` block and neither does its
  parent, so it looks like a plain `use` -- but the parent loads
  `Net::OpenSSH::More`, which loads `File::HomeDir` in a `BEGIN` block, which
  stats the filesystem looking for `xdg-user-dir`. Under `Test::MockFile` in
  strict mode an unmocked stat is fatal, so a top-level `use` stops the test
  loading the file at all.

  When you do defer, the comment names **that** -- the module four levels down
  and the thing it does -- not a feeling about weight. A reader who cannot check
  your reason cannot maintain your code, and the next person deletes a `require`
  that was load-bearing or keeps one that never was.

  **And check whether the test is the thing that needs fixing.** Load-time work
  that only breaks under `Test::MockFile` is a test-ordering problem, not a
  reason to contort the module: MockFile has to be the last thing loaded before
  the SUT, so a dependency that opens or stats a file while compiling gets
  `use`d in the test file ahead of it. Deferring the load in the *source* to
  keep a test happy is the tail wagging the dog, and it is only the right answer
  when the module doing the work is the system under test itself.

  Name the offender exactly when you do that. Loading a parent or a wrapper
  instead can drag in more than you meant and break the mocking you still need
  -- pulling in something that uses `File::Slurper` compiles its `open` before
  MockFile can replace it, and every read the SUT makes then goes to the real
  filesystem.

Run the house policies over the diff:

    perlcritic --profile .perlcriticrc bin/ lib/ t/

Try to install them if perlcritic says it has no such policy.
If the user needs to assist with this, flag them down.

## Comments and POD

The reader's attention is the scarce resource. Every line of prose in the file
spends some of it, so each one has to earn its place.

- **Why a change was made belongs in the commit message, not in the code.** The
  commit is not a worse place for it -- it is the right one, and `git blame` on
  the line reaches it from inside the editor. A comment saying what this used to
  do, what was wrong with it, or which bug it fixes is describing an event, and
  events go in history. The code has to make sense to somebody who has never
  heard of the bug.
- **A comment earns its place by explaining something the code cannot.** Two
  kinds do: the non-obvious -- why this order, why this constant, why the
  seemingly redundant call is load-bearing, why the API can't do it -- and the
  orienting, the sentence at the top of a hairy block telling the reader what
  role it plays in the design so they can follow the rest. Both are about the
  code as it stands, not about how it got there.
- **Cut the comment that restates the line under it.** If it only says what the
  code says, delete it; if the code needs it, the code needs better names.
- **If the name says it, say nothing.** A comment explaining a call to
  `coerce_arrayref`, `clone` or `guard_undef` is describing the identifier the
  reader has just read, and the fact that the call is there already implies it
  was needed. The same goes for the language: that you coerce or guard data you
  do not trust is assumed of anyone writing perl, and recapitulating it spends
  the reader's attention on nothing. Rename before you annotate -- a name that
  needs a gloss is the defect, not the missing gloss.
- **One sentence, one subordinate clause.** What it does, then why, and stop.
  `# shallow copy to not pollute later consumers` is the whole form: ordinary
  English, not telegraphese. The cap is structural on purpose, because one
  clause cannot hold a mechanism, a war story and an error string, and so it
  forecloses what "be concise" never does. When a second sentence feels
  necessary, name what it is first: mechanism goes in the POD if anywhere, and
  anything in the past tense -- "nothing was filling them in", "so it rendered
  empty" -- is commit-message material that wandered into the source.
- **POD is a contract, not a diary.** It tells a caller what to pass, what comes
  back, what it dies on, and anything they must know and cannot see. It is not
  the place for implementation detail they cannot act on, for the history of the
  interface, or for narrating what the reader is about to read anyway. Somebody
  is reading it to use this; give them that and stop.
- **The POD for a sub goes directly above that sub.** Not gathered into a block
  at the top of the file describing four subs that appear three screens later.
  Two things go wrong with the gathered version and both are silent: the reader
  editing one of those subs has no documentation in front of them, and the
  documentation drifts from the code because nothing puts the two on the same
  screen. A sub whose contract changed is one you are already looking at -- so
  is its POD, if the POD is where it belongs.

  The `=head1` that groups them is fine where it is. It is the per-sub `=head2`
  that has to move down to the thing it describes.

  Where `weaver.ini` has `[Blurbs]`, a new sub gets a blurb, the comment block
  directly above it, and no `=head2`. See *weaver.ini* in
  [perl-slop:packaging-perl](../packaging-perl/SKILL.md).
- **Reread your own prose as a stranger.** Fresh from writing the change, you
  cannot tell what is obvious from what merely feels obvious to you today. Ask of
  each comment: would this still be worth reading a year from now, by somebody
  who was not here for the argument?
- **A reason you have not checked is worse than no reason at all.** A comment
  asserting why something is done is read as established fact, and it outlives
  the person who guessed it. Two questions settle it: is this claim true, and
  did I verify it or infer it? If you inferred it, either check it -- most of
  these are one command -- or write down what you actually know, including that
  you do not know why. "No history explains the second call; removing it, tests
  pass" is a good comment. A confident sentence nobody can reproduce is not, and
  it is the kind a reviewer is entitled to be rude about.
- **Don't document something twice.**  If the same thing is described in comments
  *And* POD, drop the comments.
- **Unless the second place cannot see the first -- then leave a pointer, not a
  copy.** The rule above is about two copies of an argument drifting apart. It is
  not about a reader who has no way to reach the one copy from where they are
  standing. A template, a generated fragment, a shell script that ends up on a
  machine: each is read on its own, and a line whose reason lives in a module's
  POD three directories away reads as arbitrary from inside one. Deleting the
  local note there does not remove a duplicate, it removes the only explanation
  that reader will ever see, and the line gets "tidied away" by the next person.

  So keep the constraint in a clause and name where the argument lives:

      # /etc, not /root: some builds of rsync will not read a config out of
      # /root.  Provisioner::Recipe::backup has the whole account.

  The test is whether the note *restates* the reasoning or *reaches* it. One
  clause and a name is a pointer: it cannot drift far from what it points at,
  because there is not enough of it to drift. A second paragraph is a copy, and
  will. When this pass turns up the same explanation in two places, ask which
  one the reader can get to before you decide which one to cut -- the answer is
  usually that the far copy becomes a pointer and the near one stays whole.
- ** Use the precise word always** Your audience has a large vocabulary.
  Don't use a word like 'shape' to describe a function when 'interface' is more precise.
  Words have specific meanings, and you must choose the best match with the least
  ambiguity of meaning, not the one in widest parlance.
- **Give each concept a term of its own.** Two concepts get two terms, even
  when they have the same structure.  This rule covers identifiers, POD,
  comments and commit messages.  A machine that relies on another machine is
  a link in a graph, but "edge" can already name a host at the edge of a
  network.  A link that you call an edge then reads as that host, so call
  it a reliance.  Before you use a term, search the code and its
  documentation for it.  If the term already means something else there,
  choose another term.  Do not borrow a term from another field only because
  its structure fits.
- **Name a sub for what it does.** Give an active verb only to a sub that
  changes state, such as a file, a database, a connection or a remote
  service.  A sub that only gathers or computes information gets a noun or a
  passive name, for the thing that it returns.  A sub called `fetch_page`
  must fetch the page.  If it only returns the URL of the page, call it
  `page_url`.  Many words can be a noun or a verb, such as grant, issue,
  update and route.  Such a word reads as a verb at the start of a name, and
  it can also read as a verb alone.  So in the name of a sub that changes
  nothing, put such a word after a noun, as in `server_route`, or choose a
  word that can only be a noun.  Take the name from what the sub returns,
  not from the goal of its caller.  Before you copy the name pattern of a
  sibling sub, apply this rule to the sibling.
- **Spell in American English everywhere.** This rule covers identifiers, hash
  keys, strings, test names, comments, POD and commit messages: `color`, not
  `colour`, and `initialize`, not `initialise`.  `Documentation::PodSpelling`
  runs aspell with `--lang=en_US`, but it reads only the POD.  So a British
  spelling in a hash key or a test name passes every check.  When a POD
  paragraph names it later, the spell check refuses it, and the word ends up in
  `.pod_stopwords`, where no misspelling belongs.

## Unstated dependencies

- **Ask what else has to be true.** Any time you encounter evidence that
  there is a dependency on or relationship to another system or repository,
  ask yourself if we are forgetting to handle something important to the
  external system. Don't hesitate to ask the user about it.
- Anything you assume but can't enforce goes in a comment, the POD, or the
  Readme — whichever the next person will actually read.

## Tests

- Every behavior the patchset added or changed has a test.  A removal is not a
  change for this purpose: see the passage on removed code in
  [perl-slop:testing-perl](../testing-perl/SKILL.md).
- If you moved a sub between packages, its tests moved with it.
- Coverage per file is no worse than it was before the patchset.
- No test waits with a fixed sleep.  A test that sleeps and then asserts fails
  on correct code under load.  Make it block on the event, or poll for it,
  as *Wait for the event, never for a time* in
  [perl-slop:testing-perl](../testing-perl/SKILL.md) says.
- Consult the relevant testing skills available to you; see
  [perl-slop:testing-perl](../testing-perl/SKILL.md).

## Finally

Run the tests.  If the repository chooses its tests per change, run only the
test files that you work on.  It does if its pre-commit hook runs
`tests-covering`, or if its CLAUDE.md or AGENTS.md says so.  Do not run the
whole suite there.  The hook runs the tests that the commit can break, when you
commit.  If the repository does not choose its tests per change, run the suite
with `prove -lm -j8`.  Use a `-j` no larger than the number of CPUs that are
free for the run, because other sessions can share the machine.
[perl-slop:testing-perl](../testing-perl/SKILL.md) says how to list the tests
that the hook will choose.  A test run that moved to the background is still
running.  Before you start another run of the same tests, wait for it to end,
or read its output file.

Make sure every changed file still compiles
(`perl -c`) and its POD still parses before you call it done.  Check the POD
with `podchecker`, or with `dzil podchecker` in a distribution whose POD
Pod::Weaver writes, because `podchecker` reports each command of Pod::Weaver,
such as `=method`, as an error.

Then check that your checks can fail. A test nobody has watched go red is a test
you are hoping about, and the same goes for anything you run in a shell to
convince yourself -- which is where most checking actually happens, and where
none of it is reviewed.

Two mechanics, because "verify it" on its own does not bind:

- **`$?` after a pipe belongs to the pipe.** `perlcritic lib/ | tail` followed by
  `echo $?` reports tail's status, which is always 0, and the run it was
  reporting on may have failed. Put `set -o pipefail;` before the pipe, or
  run the command that you care about without one. The hook refuses `$?` and
  `${PIPESTATUS[0]}` in a Bash call.
- **No output is not a pass.** A grep that matches nothing, a probe that prints
  nothing, a deliberate breakage that produced no failures: each means you
  learned nothing, not that all is well. Decide what you expect to see before
  running it, and read silence as a broken check rather than a clean bill.

The cheapest way to buy both is to break the thing on purpose and watch the
check notice. If it does not notice, it was never testing that.
