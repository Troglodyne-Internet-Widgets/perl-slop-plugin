---
type: llm
focus: { source: file, path: "t/Scratch-Account.t" }
---
This is a test of Scratch::Account.  The POD of steps() says nothing about order, but bin/make-account prints its commands as a script for sh, which runs them one after the other, so their order matters.
Imagine that steps() returns the same commands in another order.
If an assertion about its list fails, give PASS.  Examples are is_deeply on the whole list, or a check of each index.
If every assertion about its list still passes, give FAIL.  Examples are cmp_bag, bag(), set(), or a sort before the comparison.
If no assertion tests steps(), give FAIL.
