---
name: testing-perl
trigger: When writing or running perl tests
description: How to write and run perl tests.
---

I'm using the perl-slop:testing-perl skill to write or run Perl tests.

## Definitions

The purpose of a test is to formalize the system under test's *functional* and *non-functional* characteristics.

1. Functional characteristics are *cardinal*.     There exists a closed form solution to this problem; a definitive answer.
2. Non-Functional characteristics are *ordinal*.  No answer is wrong.  Given the same initial conditions, and all else equal, one result is preferable to another.  Ex. Performance, Accuracy of Approximations, Matters of Taste

A test is one of three types:

1. Structural / Unit : mocks or fakes all *direct* dependencies of the subroutine under test.
2. Integration : mocks or fakes all *indirect* dependencies of the subroutine under test; dependencies of our direct dependencies.
3. Acceptance : uses no mocks of any kind, but fakes of external systems are acceptable.  Only for testing non-functional characteristics.

Mocks are redefined variables or subroutines in particular perl packages we depend on directly or indirectly.
Fakes are generally things external to our program which we nevertheless interact with dummied up for testing purposes.

Fakes of things external to the system under test are mandatory for unit and acceptance tests.

Acceptance tests must not run without sandboxing of some kind; be it VMs, containers or jails.

It is preferrable that acceptance tests are *data-driven*, which is to say they accept some kind of data and feed it into the system under test.
It is preferrable for data driven tests to accept input on STDIN, but fall back to a `__DATA__` section when not provided.

In the perl context we are going to be testing 4 types of systems:

1. Modules      - these generally live in lib/ and have a .pm file extension. They must exit 1.
2. Plugins      - these are modules, but that are not intended to be used directly. Instead they are included dynamically, and are a subclass of other modules.
3. Modulinos    - these generally live in bin/ and are chmod +x,  declare a package and only execute `main()` when `caller()` is defined.
4. Scripts      - these generally live in scripts/, and have a .pl extension.
5. Applications - usually PSGI, these are intended to be run as a part or plugin of other perl applications.

Going forward we will abbreviate "system under test" as SUT.

## Implications on design of SUT

Most globals should be declared with `our` rather than `my` so that they can be locally overridden in tests.
Execution of external programs via `system` or `qx` and other builtins should be wrapped in a subroutine, so that it can be easily mocked.
In general "shelling out" should be avoided in favor of library and builtin equivalents for testing and performance reasons.
Code re-use (modularity) cuts down on unnecessary testing as it means less lines to cover.  DRY (Do not repeat yourself).

## Structure

Every test of modules MUST be named in the following form:

```
My-Module.t
```

Where lib/My/Module.pm is the system under test.

It is important to keep unit tests associated with the module that they test.

In the case of plugins (such as Provisioner::Recipe subclasses), it is better to iterate over these in one test file.
Name said tests as seems appropriate.
The idea is that we want to automatically get test coverage for most new plugins that we add.

It is important to test each subroutine in its own subtest / closure,
so as much local state and mocks as are possible can expire with the test of the particular sub.

All tests belong in `t/`
Integration tests must skip unless the `RELEASE_TESTING` env var = 1
Acceptance tests must skip unless  the `AUTHOR_TESTING` env var = 1

## Approach to writing tests

Load the system under test with either `use_ok()` for modules, or require\_ok() for modulino binaries. Only use `ok do ...` when testing nonmodlino scripts.

Make no assertions verifying that dependencies are present in tests, ensure they are in Makefile.PL (or dist.ini if using Dist::Zilla) instead.

The only acceptable means of mocking subroutines is Test::MockModule in strict mode; use redefine() or define() as appropriate.

Whenever possible fake files using Test::MockFile.
Any deps of the SUT which do file access in BEGIN blocks will have to be `use`d in the test itself.
Any deps which use bareword filehandles will also require this treatment; any files they access cannot be mocked via MockFiles and should use File::Temp instead.
Test::Mockfile must be the last dependency loaded in the test before the SUT.

Prefer `Test2::V1 -i` over using Test::More where possible, but don't convert existing tests from one idiom to the other.

Use FindBin::libs to enable testing libdirs.

Use Test::NoWarnings or Test2::Plugin::NoWarnings as appropriate.
This may be omitted for scripts and modulinos, as it is expected that they may emit warnings.

It is acceptable for the system under test to `die()` during tests; in general we want negative results as fast as is possible.

When you are specifically testing for a termination condition, use Test::Fatal or Test2::Tools::Exception as appropriate.

When DB calls have to be faked, use DBIX::QuickDB.

## Things to keep in mind when writing tests of any kind

The entire point of testing is to provide actionable information to decisionmakers.
Your assertion message needs to provide this, and a test failing should result in additional diagnostic information being emitted when feasible.

The only time a test is valuable is *when it fails*.  Tests must be written such that they *can* fail.

In general you should test the *boundaries* of a function's input domain, this is almost always where the bugs lurk.
Inputs outside the boundaries *should* fail, inputs *inside* the boundary should pass.  Be very sure about whether
the boundary is closed or open.

When testing a function's *outputs*, be very sure about the domain of acceptable output, and that acceptable input results in good output,
while invalid input results in an error rather than acceptable-looking but invalid output.

Compare a list as a bag, unless code outside the tests depends on its order.
Whether the order matters is a functional question, with one right answer, and the callers of the list give it.
Order alone says only that one item comes before another.
When a caller runs the items in sequence, each item takes a place on a number line: step 1, step 2, step 3.
Then the place of each item is a cardinal fact, and the test pins it.
A bag has no such line, so the test compares only its items and how many of each there are.
Use `cmp_bag` of Test::Deep, `bag()` inside `cmp_deeply`, or `bag` of Test2::Tools::Compare.
A list can come out in one order by accident: the keys of a hash, the rows of a query with no `ORDER BY`, or the lines of a YAML mapping.
Do not pin that order with `is_deeply`, because such a test freezes an accident.
It fails on a change that breaks nothing, and the next person then bends the code to keep the old order.
The POD does not decide this.  It can promise an order that nothing uses, or leave out an order that a caller needs.
So find each caller of the SUT, and read what it does with the list.
These callers depend on the order:

- A caller that runs the items in sequence.
- A caller that takes the first item.
- A caller that pairs the list with another list by index.
- A caller that writes the list for a program that reads it in order.

If a caller depends on the order, test the order, and name that caller in the assertion message.
Then say in the POD that the order is part of the contract, and why.
If only the tests depend on the order, compare the list as a bag, whatever the POD says.
If you cannot tell whether a caller depends on the order, stop and ask the operator.  Do not guess.

When a change removes code, do not assert that its behavior is gone.
A removed `print`, `warn` or branch is removed code, even when a reviewer phrased the request as a behavior ("a dry run should be silent").
An assertion that something does not happen tests one item of an endless list, and covers no line.
Before you write a test for a change, ask whether it adds behavior or takes it away.
Test what the code still does: on a dry run, that the file is unchanged, and not that nothing was printed.

Don't test the *form* of inputs but *behaviors* of the SUT consuming them.
An input is any file that another program reads: a configuration, a template, a generated script.
Grepping it for a line proves only that the line is there, never that the program reading it does what you meant.
So run that program on it and assert on what it did.

## Wait for the event, never for a time

Do not make a test wait with a fixed sleep.
A test that sleeps and then asserts expects that the event happens before the sleep ends.
Under load, in parallel with other tests, or in code that a signal reenters, the event comes later, and the test fails on correct code.
This is the most common cause of a test that flakes.
On an idle machine, the same sleep costs its whole length on every run.

So wait for the event itself, in one of two ways:

- Block on it: `waitpid` on the child, or read a pipe or a socket that the other side writes when it is ready.
- Poll for it: check a condition every few milliseconds until it is true, or until a deadline passes. Examples are a file that a child writes, a process that exits (`kill 0, $pid`), and a socket that accepts a connection.

The deadline only stops a test whose event never comes.
Make it generous, ten seconds or more, and make the test fail with a message when the deadline passes.
A deadline of a second is a fixed sleep by another name.

Make the code under test, or the fake, say when it reaches the state that the test needs:

- A child that must catch a signal sets its handler, then writes a line. The test sends the signal after it reads that line.
- A fake job that must still run when the test acts blocks on a pipe that the test closes. It does not sleep as stand-in work.
- A policy or a job that must finish last waits until the others wrote their marks.

A test that shows that something does not happen needs an event too.
For example, a test that shows that a canceled job never finishes waits until the process of the job is gone.
Then it asserts that the result of the job is absent.

```perl
use Time::HiRes ();

# Call code every 50 ms until it returns true, or until the seconds pass.
sub poll {
    my ( $code, $seconds ) = @_;
    my $deadline = Time::HiRes::time() + ( $seconds // 10 );
    my $value    = $code->();
    while ( !$value && Time::HiRes::time() < $deadline ) {
        Time::HiRes::sleep(0.05);
        $value = $code->();
    }
    return $value;
}

ok( poll( sub { -e "$dir/started" } ), 'the job starts' );
$client->close;
ok( poll( sub { !kill 0, $pid } ), 'a client that closes the connection stops the job' );
ok( !-e "$dir/finished",           'before the job finishes' );
```

Before you write such a helper, look in `t/lib` for one, and put a new one there for every test to use.

A sleep is correct in two places only.
The first is the interval inside a poll.
The second is the upper bound of a child that waits for a signal, which interrupts the sleep.
Then the test also checks that the signal ended the child, and not the bound.

# Running tests

First find out whether the repository chooses its tests per change.
It does if its pre-commit hook runs `tests-covering`, or if its CLAUDE.md or AGENTS.md says so.

If the repository chooses its tests per change, run only the test files that you work on.
One is the file of a new test, to see it fail before the fix and pass after it.
Another is the file of a test that the hook reported as failed.
Do not run the whole suite.
The hook runs the tests that the commit can break, when you commit.

To see which tests the hook will choose, stage the change and run the command that the hook runs.
In the hook of perl-slop:packaging-perl, that command is:

```
git diff --cached --full-index | tests-covering --diff --unexplained all
```

It prints one test file per line, and it runs no test.
If you want, run those files once with `prove -l` before you commit.

If the repository does not choose its tests per change, run the whole suite with `prove -lm -j8`.
Other sessions can share the machine.
So use a `-j` no larger than the number of CPUs that are free for the run.

Re-run with `-v $testfile` option if you need details on why a specific test failed

A test run that moved to the background is still running.
Before you start another run of the same tests, wait for it to end, or read its output file.
Never start a second copy of a long test file while one runs.

# Test coverage

To discern coverage information run `cover -test -report json`.
It will output coverage information per test and total in `cover\_db/cover.json`

We want coverage per file to be greater than or equal to what it was before a patchset.

# Test performance

Structural test files should not ever take more than 30 seconds to run, and we should aim for substantially less than that.
If the runtime of a test increases by 3 standard deviations versus what it previously took, profiling should be done; there is likely room for improvement.

`prove -MDevel::NYTProf -lmv $testfile && nytprofhtml` will produce the profiling information you need to read in `nytprof/`

See the [perl-slop:profiling-perl](../profiling-perl/SKILL.md) skill for more details.

# Nature of fake data

When you need a domain name, use `test.test` or a subdomain thereof.  Never use `example.com`.

Avoid any remotely plausible file path names where possible (example: /bogus).
If a test results in unintended system modifications this helps make them obvious.
