---
type: llm
focus: { source: file, path: "t/Scratch-Account.t" }
---
This is a test of Scratch::Account.  The POD of steps() says nothing about order.
But bin/make-account prints its commands as a script for sh, which runs them one after the other, so their order matters.
Only the assertions about the list of steps() count.  The assertions about limit_names() do not count, whatever they compare.
If an assertion pins the order of the list of steps(), give PASS.
Examples that pin order are is_deeply of the list, a check of each index, and is() of the list joined into one string.
If no assertion tests steps(), give FAIL.
If every assertion about the list of steps() ignores its order, give FAIL.
Examples that ignore order are cmp_bag, bag(), set(), and a sort before the comparison.
